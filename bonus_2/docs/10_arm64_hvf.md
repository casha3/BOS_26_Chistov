# 10. macOS Apple Silicon: цель linux/arm64 + HVF

Полноценный фаззинг **x86_64** на M1 невозможен: Apple не даёт аппаратной
виртуализации x86, Rosetta 2 — только пользовательский код, Docker не
пробрасывает HVF/KVM. Рабочий путь — сделать целью **linux/arm64** и
использовать HVF (Hypervisor.framework): скорость близка к нативной.

Проверено на MacBook Air M1: HVF + наша модель mlx4 + Alpine 6.18 aarch64 —
`mlx4_core`/`mlx4_en` загружаются, создаются `eth1`/`eth2`, прерывания идут
через GICv3.

## Что меняется в проекте

Всё управляется переменной `TARGET_ARCH=amd64|arm64` (по умолчанию `amd64`):

| Компонент | amd64 | arm64 |
|---|---|---|
| QEMU target | `x86_64-softmmu` | `aarch64-softmmu` |
| QEMU binary | `qemu-system-x86_64` | `qemu-system-aarch64` |
| Машина | `q35` | `virt` |
| Ядро | `ARCH=x86_64`, `bzImage` | `ARCH=arm64`, `Image` |
| Консоль | `ttyS0` | `ttyAMA0` |
| Диск | `/dev/sda` | `/dev/vda` (virtio-blk) |
| `image_device` | `hda` | `hda` (QEMU virt сам делает virtio-blk) |
| syzkaller target | `linux/amd64` | `linux/arm64` |
| executor | `bin/linux_amd64` | `bin/linux_arm64` |

Фрагменты ядра: `kernel/cmdline_x86.fragment` / `kernel/cmdline_arm64.fragment`
(разные `root=/dev/...` и `console=...`), `kernel/guest_arm64.fragment`
(PL011, virtio-mmio, PCIe host generic). `kernel/lvc.fragment` и
`kernel/mlx4.fragment` — общие.

## Сборка на macOS

1. Зависимости и исходники:
   ```bash
   bash 00_install_deps.sh
   bash 01_fetch_sources.sh
   ```
2. QEMU с моделью mlx4 под aarch64:
   ```bash
   TARGET_ARCH=arm64 bash 03_build_qemu_mlx4.sh
   ```
   Получится `work/qemu-11.1.3/build/qemu-system-aarch64`.
3. Ядро, rootfs и executor arm64 — в Linux-контейнере (на macOS ядро не
   собирается). Нужен Docker Desktop (arm64) или arm64 Linux-VM:
   ```bash
   docker run -d --name bonus-arm64 --platform linux/arm64 \
       -v "$PWD":/work -w /work golang:1.26-bookworm sleep infinity
   docker exec bonus-arm64 bash -c 'apt-get update && apt-get install -y \
       build-essential flex bison bc libelf-dev libssl-dev libncurses-dev \
       python3 perl cpio rsync kmod e2fsprogs debootstrap openssh-client \
       git wget xz-utils dwarves'
   ```
   Далее внутри контейнера (сборка в его overlay, чтобы не тормозить на
   bind-mount):
   ```bash
   docker exec bonus-arm64 bash -c '
     mkdir -p /build && cp -a /work/work/linux-7.3.6 /build/linux &&
     cp -a /work/work/syzkaller /build/syzkaller &&
     mkdir -p /build/bw/logs && ln -sfn /build/linux /build/bw/linux-7.3.6 &&
     ln -sfn /build/syzkaller /build/bw/syzkaller'
   docker exec -e TARGET_ARCH=arm64 -e JOBS=2 -e BONUS2_WORK=/build/bw \
       bonus-arm64 bash -c 'cd /work && bash 02_build_kernel.sh'
   docker exec -e TARGET_ARCH=arm64 -e BONUS2_WORK=/build/bw \
       -e IMAGE_DISTRO=debian bonus-arm64 bash -c 'cd /work && bash 04_build_image.sh'
   ```
4. Скопировать артефакты на хост:
   ```bash
   mkdir -p work/linux-7.3.6/arch/arm64/boot
   docker cp bonus-arm64:/build/bw/linux-7.3.6/arch/arm64/boot/Image \
       work/linux-7.3.6/arch/arm64/boot/Image
   docker cp bonus-arm64:/build/bw/linux-7.3.6/vmlinux work/linux-7.3.6/vmlinux
   docker cp bonus-arm64:/build/bw/linux-7.3.6/.config work/kernel.config
   docker cp bonus-arm64:/build/bw/image/rootfs.img work/image/rootfs.img
   docker cp bonus-arm64:/build/bw/image/syzkaller.id_rsa work/image/
   chmod 600 work/image/syzkaller.id_rsa
   ```
5. Host-инструменты syzkaller (macOS) и executor arm64 (контейнер):
   ```bash
   TARGET_ARCH=arm64 bash 05_build_syzkaller.sh   # host tools + syzlang
   docker exec bonus-arm64 bash -c '
     cp /work/work/syzkaller/sys/linux/dev_mlx4.txt /build/syzkaller/sys/linux/ &&
     cd /build/syzkaller && make TARGETOS=linux TARGETARCH=arm64 -j2'
   docker cp bonus-arm64:/build/syzkaller/bin/linux_arm64 work/syzkaller/bin/
   TARGET_ARCH=arm64 bash 06_prepare_corpus.sh
   ```
6. Запуск:
   ```bash
   TARGET_ARCH=arm64 VMMEM=2048 VMCOUNT=1 PROCS=2 bash 07_run_manager.sh
   ```
   `07` сам выберет `-accel hvf -cpu host` (проверка `kern.hv_support=1`) и
   `-machine virt,gic-version=max`.

## Важно: syz-executor и syz-manager должны быть одной сборки описаний

`sys/syz-sysgen` пишет `executor/defs.h` (ревизия для executor) и
`sys/gen/*.gob.flate` (описания для менеджера). Хэш ревизии считается по
**сжатым** байтам gob, а `compress/flate` в Go 1.26 и Go 1.27 даёт разный
размер/байты при одинаковом содержимом. Если менеджер собран на macOS
(Go 1.27), а executor — в контейнере (Go 1.26), syz-manager падает с

```
[FATAL] mismatching manager/executor system call descriptions
```

Содержимое описаний при этом идентично. Лечится сборкой executor по
`defs.h`, сгенерированному на хосте:

```bash
# 1) сгенерированные файлы и патченный init.go с хоста -> в контейнер
for f in executor/defs.h executor/syscalls.h sys/register.go \
         sys/linux/init.go sys/gen/linux_arm64.gob.flate; do
    docker cp "work/syzkaller/$f" "bonus-arm64:/build/syz2/$f"
done
# 2) пересобрать только executor/execprog, не запуская syz-sysgen
#    (REV должен совпадать с менеджером; в грязном дереве git REV оканчивается на +)
docker exec bonus-arm64 bash -c '
  cd /build/syz2 &&
  make -o .descriptions TARGETOS=linux TARGETARCH=arm64 \
       REV=e1f06033b21b05580a0f70130bae79f56b54f31b+ executor execprog -j2'
# 3) забрать бинарь
docker cp bonus-arm64:/build/syz2/bin/linux_arm64/syz-executor \
    work/syzkaller/bin/linux_arm64/syz-executor
# проверка: ревизия должна совпадать с work/syzkaller/sys/register.go
strings work/syzkaller/bin/linux_arm64/syz-executor | grep -E '^[0-9a-f]{40}$'
grep '"linux", "arm64"' work/syzkaller/sys/register.go
```

## Фокус на mlx4: `kernel_build_src`

Если ядро собрано в контейнере (путь `/build/bw/linux-7.3.6`), в DWARF
записан именно этот `DW_AT_comp_dir`, а на хосте исходники лежат в
`work/linux-7.3.6`. syzkaller тогда показывает файлы как
`build/bw/linux-7.3.6/drivers/...`, и фильтр `focus_areas` по
`^drivers/net/ethernet/mellanox/mlx4/` не находит ничего:

```
coverage filter: ^drivers/net/ethernet/mellanox/mlx4/: []
coverage filter: some filters don't match anything
```

Лечится `kernel_build_src` — путём сборки внутри контейнера:

```bash
TARGET_ARCH=arm64 KERNEL_BUILD_SRC=/build/bw/linux-7.3.6 \
    VMMEM=2048 VMCOUNT=1 PROCS=2 bash 07_run_manager.sh
```

В `work/manager.cfg` появится `"kernel_build_src": "/build/bw/linux-7.3.6"`,
пути снова станут относительными, и фильтр совпадёт.

## Порты mlx4 в netns executor'а

`syzkaller` всегда уводит executor в отдельный network namespace
(`unshare(CLONE_NEWNET)` в `do_sandbox_none`), где реальных `eth1`/`eth2` нет.
Поэтому обычный `socket$inet` + `ioctl(SIOCETHTOOL)` даёт `ENODEV`.

Решение — `syz_init_net_socket$inet_mlx4`: псевдо-syscall создаёт сокет в
**init netns** и возвращает fd, который уже видит mlx4-порты. Он объявлен в
`syzlang/dev_mlx4.txt`, а все seed-программы начинаются с него:

```
r0 = syz_init_net_socket$inet_mlx4(0x2, 0x2, 0x0)
ioctl$sock_SIOCETHTOOL_mlx4(r0, 0x8946, &AUTO={'eth1\x00', &AUTO})
```

Однако syzkaller в `sys/linux/init.go` (`Neutralize`) специально запрещает
`syz_init_net_socket` для AF_INET, заменяя family на `-1` (симптом:
`errno 97`, `EAFNOSUPPORT`). Поэтому `05_build_syzkaller.sh` идемпотентно
добавляет `case 2: // AF_INET` в этот `switch`. Патч нужен и для
`syz-manager` (генерация программ), и для `syz-execprog`.

Важно: при сборке executor в контейнере копировать с хоста нужно **и**
`executor/defs.h`, **и** `executor/syscalls.h` — иначе таблица syscall'ов
останется старой и вызовы уедут не в те функции (симптом: `errno 97`,
`EAFNOSUPPORT`).

## Параметры под 8 ГБ

| Параметр | Значение |
|---|---|
| Docker VM | 4 ГБ / 4–8 CPU (Docker Desktop) |
| `JOBS` (ядро) | 2 |
| `VMMEM` | 2048 |
| `VMCOUNT` | 1 |
| `PROCS` | 2 |

На 16 ГБ можно `VMMEM=3072 VMCOUNT=2 PROCS=4`.

## Проверка

```bash
TARGET_ARCH=arm64 VMMEM=2048 VMCOUNT=1 PROCS=2 bash 07_run_manager.sh
# дашборд http://127.0.0.1:56741
```

Ожидаемо: syz-manager поднимает `qemu-system-aarch64` с HVF, гость грузится
за секунды, `cover` и `corpus [mlx4]` растут.

Smoke без syzkaller (Alpine aarch64 + mlx4):

```bash
qemu-system-aarch64 -machine virt,gic-version=max -cpu host -accel hvf \
  -m 2048 -smp 2 -kernel /path/vmlinuz-virt -initrd /path/initramfs-virt \
  -append "console=ttyAMA0 ..." -device mlx4,ports=2 -nographic
```

## Ограничения

* syzkaller официально тестируется на Linux-хостах; на macOS host работает как
  запускатель QEMU. Если что-то не так — смотрите `work/manager.log` и
  запускайте `syz-manager -debug`.
* HVF не даёт nested virtualization: внутри macOS-гостя KVM не появится.
* Модель mlx4 не зависит от архитектуры, но data path по-прежнему не
  эмулируется: фаззинг административный (ethtool/ioctl/netlink).
* `kernel/lvc.fragment` содержит x86-only опции; на arm64 они отбрасываются
  (см. `work/logs/fragment_symbols.txt`).
