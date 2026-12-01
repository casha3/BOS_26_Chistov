# Astra Linux 1.7: нативная сборка, запуск и отчёт

Скрипт `run_astra_linux.sh` выполняет весь цикл **на самой Astra Linux**, без
chroot, Docker и внешней Linux-машины:

```bash
git clone <репозиторий> BOS_26_Chistov
cd BOS_26_Chistov/bonus_2

sudo ./run_astra_linux.sh all
```

Результат:

- `work/` — исходники, собранное ядро, QEMU, образ, syzkaller, корпус;
- `results/runs/<run-id>/` — данные прогона (CSV/JSON/Markdown);
- `results_raboty.md` — отчёт **ровно на 250 строк** со статистикой.

## 1. Почему на Astra используется QEMU 8.1.5

Astra Linux Special Edition 1.7.5 построена на Debian 10 (buster). В ней:

| Компонент | Astra 1.7.5 | QEMU 11.1.3 требует | QEMU 8.1.5 требует |
|---|---|---|---|
| Python | 3.7 | >= 3.9 | >= 3.7 |
| glib | 2.58 | >= 2.66 | >= 2.56 |
| meson | 0.49 (ставим 1.0.1) | >= 1.5 | >= 0.63 |

QEMU 11.1.3 нативно на Astra 1.7 не собирается. Поэтому `tools/versions.env`
автоматически выбирает **QEMU 8.1.5**, если обнаружена Astra. Модель
`qemu/hw/net/mlx4.c` совместима с 8.1.5: используются те же
`include/hw/pci/pci_device.h`, `pci_dma_read() -> MemTxResult`, `msix_init()`,
`pci_irq_assert()`.

Остальные платформы (macOS, Rocky, Void) продолжают использовать QEMU 11.1.3.

## 2. Что ставит `deps`

Скрипт сам:

1. ставит apt-пакеты, отфильтровывая отсутствующие в Astra;
2. скачивает **Go 1.27.4** в `work/toolchain/go` (системный `golang-go` слишком старый
   для syzkaller: `go.mod` требует `go 1.26.0`);
3. ставит **meson 1.0.1** в `work/toolchain/venv` (системный 0.49 слишком старый);
4. собирает **libslirp 4.7.0** в `work/deps`, если в Astra нет `libslirp-dev`;
5. распаковывает **debootstrap 1.0.128** для Debian 12 в `work/toolchain/debootstrap`
   (старый buster-debootstrap не знает `bookworm`);
6. создаёт swap-файл 4 ГБ в `work/astra/swapfile`, если RAM < 6 ГБ.

Системные пакеты ставятся через `apt-get`, поэтому скрипт перезапускает себя
через `sudo`. В конце `work/` и `results/` остаются доступными root; отчёт и
`results/` возвращаются пользователю `sudo`.

## 3. Команды

```bash
sudo ./run_astra_linux.sh all        # полный цикл + 60 минут фаззинга
sudo ./run_astra_linux.sh deps       # только зависимости
sudo ./run_astra_linux.sh fetch      # linux-7.3.6, qemu-8.1.5, syzkaller
sudo ./run_astra_linux.sh kernel     # ядро: KASAN/KCOV/lockdep + mlx4
sudo ./run_astra_linux.sh qemu       # QEMU + модель ConnectX-3
sudo ./run_astra_linux.sh image      # Debian 12 rootfs + SSH-ключ
sudo ./run_astra_linux.sh syzkaller  # syzkaller + syzlang
sudo ./run_astra_linux.sh corpus     # seeds -> corpus.db
sudo ./run_astra_linux.sh run        # запустить менеджер (detached)
./run_astra_linux.sh status          # pid, счётчики, покрытие, падения
sudo ./run_astra_linux.sh stop       # остановить менеджер
sudo ./run_astra_linux.sh report     # снимок /cover + анализ + отчёт
./run_astra_linux.sh results         # только results_raboty.md
./run_astra_linux.sh params          # параметры без запуска
sudo ./run_astra_linux.sh cleanup    # stop + swapoff + удалить swap
```

`all` можно прервать `Ctrl+C`: обработчик остановит `syz-manager`. Если оборвался
SSH — запускайте в `tmux`/`screen`, иначе оркестратор умрёт (сам менеджер
останется жив, его можно остановить командой `stop`).

## 4. Параметры

| Переменная | По умолчанию | Смысл |
|---|---|---|
| `JOBS` | `min(nproc, max(2, RAM/2), 32)` | параллелизм сборки; на 4 ГБ — 2 |
| `FUZZ_MINUTES` | `60` | длительность фаззинга |
| `SWAP_GB` | `4` при RAM < 6 ГБ | swap для сборки ядра |
| `VMMEM` | `2048` (KVM) / `1536` (TCG) | RAM гостя |
| `VMCPU` | `2` | vCPU гостя |
| `VMCOUNT` | `1` | число VM |
| `PROCS` | `2` (KVM) / `1` (TCG) | процессов syz-executor |
| `EVIL` | `0` | «злое» устройство (некорректные ответы) |
| `MSIX` | `0` | включить MSI-X вместо INTx |
| `GO_VERSION` | `1.27.4` | версия Go |
| `MESON_VERSION` | `1.0.1` | версия meson |
| `QEMU_VERSION` | `8.1.5` на Astra | версия QEMU |
| `DASHBOARD_TIMEOUT` | `900` | ожидание дашборда, секунд |
| `FORCE_DISK` | `0` | игнорировать проверку места |
| `FORCE_DEPS`, `FORCE_GO`, `FORCE_LIBSLIRP` | `0` | переустановить компонент |

Примеры:

```bash
FUZZ_MINUTES=30 sudo ./run_astra_linux.sh all
EVIL=1 FUZZ_MINUTES=120 sudo ./run_astra_linux.sh all
JOBS=3 SWAP_GB=6 sudo ./run_astra_linux.sh kernel
```

## 5. Порядок `all`

```text
preflight: Astra, x86_64, диск >= 35 ГБ, RAM, /dev/kvm, curl
  -> deps: apt + Go + meson + libslirp + debootstrap + swap
  -> 01_fetch_sources.sh
  -> 02_build_kernel.sh
  -> 03_build_qemu_mlx4.sh
  -> 04_build_image.sh
  -> 05_build_syzkaller.sh
  -> 06_prepare_corpus.sh
  -> 07_run_manager.sh (detached)
  -> ожидание http://127.0.0.1:56741
  -> фаззинг FUZZ_MINUTES
  -> 08_collect_report.sh (пока менеджер жив: /cover, /stats, /metrics)
  -> stop
  -> 08 + 09 (финальные тайминги)
  -> tools/make_results_raboty.py -> results_raboty.md (250 строк)
```

Статусы и время этапов: `work/astra/phases.tsv`. Журналы:
`work/logs/astra/<этап>.log`.

Если этап упал, `all` прекращает тяжёлые шаги, но **всё равно** формирует
`results_raboty.md` по имеющимся данным. Повторный запуск продолжит с места
остановки: `02`/`03`/`04`/`05` сами пропускают уже собранное.

## 6. Отчёт `results_raboty.md`

Генератор: `tools/make_results_raboty.py` (Python 3.7+, только stdlib). Он
читает `results/latest` и пишет ровно 250 строк:

1. титул и источник данных;
2. исходные данные и цель;
3. состав работ по ТЗ;
4. стенд;
5. параметры сборки;
6. этапы (статус, время, код возврата);
7. параметры прогона;
8. динамика счётчиков (19 точек из `timeseries.csv`);
9. итоги покрытия mlx4;
10. топ-12 файлов;
11. топ-14 функций;
12. падения и репро;
13. выводы;
14. артефакты;
15. команды воспроизведения;
16. приложение.

Количество строк проверяется в генераторе: при расхождении он завершится с
ошибкой, а не запишет файл неправильной длины.

Пересобрать отчёт без запуска:

```bash
./run_astra_linux.sh results
```

## 7. Время и ресурсы

| Этап | Ориентир |
|---|---|
| deps + Go + meson + libslirp + debootstrap | 10–25 мин |
| ядро 7.3.6 (KASAN + lockdep), `-j2` на 4 ГБ | 2,5–5 ч |
| QEMU 8.1.5 | 15–40 мин |
| rootfs + syzkaller + корпус | 20–40 мин |
| фаззинг 60 мин | 60 мин |
| **итого** | **4–7 ч** |

Диск: ядро ~20–25 ГБ, QEMU ~5 ГБ, образ 3 ГБ, исходники ~1 ГБ. Нужно
свободных ~35 ГБ (желательно 45+).

Без `/dev/kvm` QEMU работает через TCG: медленно, но покрытие и падения
собираются. Проверить KVM:

```bash
ls -l /dev/kvm
sudo usermod -aG kvm "$USER"   # затем перелогиниться
```

## 8. Troubleshooting

| Симптом | Решение |
|---|---|
| `apt-get update` не работает | проверить `/etc/apt/sources.list` и сеть |
| `pip install meson` падает | `sudo apt-get install python3-venv python3-pip python3-distutils` |
| `libslirp` не собирается | `sudo apt-get install libglib2.0-dev pkg-config`; журнал `work/logs/astra/libslirp-configure.log` |
| `debootstrap` не знает `bookworm` | скрипт уже скачивает 1.0.128; проверить `work/toolchain/debootstrap` |
| `mkfs.ext4: invalid option -- d` | обновить `e2fsprogs` |
| `linux/wireguard.h: No such file` | старый `linux-libc-dev` в Astra 1.7; `05_build_syzkaller.sh` копирует недостающие UAPI-заголовки из `work/linux-7.3.6/include/uapi` |
| `invalid conversion from 'void*' to 'vring_desc*'` | старый `linux/virtio_ring.h`; `05` принудительно копирует `virtio_ring.h`/`virtio_types.h` из ядра 7.3.6 |
| `unrecognized command line option '-Wno-unused-command-line-argument'` | флаг Clang в syzkaller; `05` удаляет его для GCC |
| `'no_stack_protector' attribute directive ignored` | GCC < 11; `05` отключает атрибут в `common_kvm_syzos.h` и добавляет `-Wno-attributes` |
| `syz-manager: unknown target` | повторить `./run_astra_linux.sh corpus` |
| VM не поднимается / SSH timeout | проверить `work/manager.log`, `work/image/rootfs.img`, ключ `chmod 600` |
| нет `/dev/kvm` | это нормально: `ALLOW_TCG` не нужен, скрипт сам выбирает TCG |
| мало места | `FORCE_DISK=1` только после очистки; `rm -rf work/qemu-*/build` и т.п. |
| прервался SSH | запускать в `tmux`; после — `./run_astra_linux.sh status` |

## 9. Где смотреть результаты

```bash
./run_astra_linux.sh status
ls results/runs/
cat results/latest/summary.md
column -s, -t < results/latest/coverage_by_file.csv | head
less results_raboty.md
xdg-open http://127.0.0.1:56741   # локально; с другой машины — SSH-туннель
```

SSH-туннель к дашборду:

```bash
ssh -L 56741:127.0.0.1:56741 administrator@<astra-vm>
```
