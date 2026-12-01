# Ход работы над проектом BOS_26 / bonus_2

## 1. Цель

Развернуть проект `bonus_2` на виртуальной машине Astra Linux, собрать все
компоненты нативно, запустить syzkaller с моделью Mellanox ConnectX-3 в QEMU
и получить отчёт о результатах работы.

Итоговая задача свелась к трём частям:

1. перенести пайплайн `bonus_2` на Astra Linux 1.7;
2. обойти несовместимости Astra (Debian 10, старые GCC/glib/Python/UAPI);
3. получить воспроизводимый прогон и отчёт.

## 2. Исходное состояние

До начала работы в репозитории уже был проект `bonus_2`:

- syzkaller + собственная модель Mellanox ConnectX-3 (`qemu/hw/net/mlx4.c`);
- сборка ядра Linux 7.3.6 с KASAN/KCOV/lockdep и рекомендациями ИСП РАН;
- фрагменты конфигурации ядра и syzlang-описания;
- пайплайн фаз `00`–`09`;
- отчёты и документация в `*.md`.

Базовые коммиты проекта:

| Коммит | Что сделано |
|---|---|
| `e813f4e` | добавлен `bonus_2`: syzkaller, QEMU mlx4, Void-пайплайн, анализ |
| `0d8460d` | конфиг ядра выровнен под 7.3.6, добавлены `BASE_CONFIG` и проверка фрагментов |
| `448ac10` | добавлена цель linux/arm64 + HVF и фокус на покрытии mlx4 |
| `62dc547` | фаззинг реальных портов mlx4 через init-net socket |
| `08dfae4` | исправлен сбор покрытия на macOS |

## 3. Ограничения Astra Linux

Astra Linux Special Edition 1.7.5 — это Debian 10:

- Python 3.7;
- glib 2.58;
- meson 0.49;
- GCC 8.3;
- старый `linux-libc-dev` (UAPI уровня 4.19);
- нет доступа к `/dev/kvm`;
- VM: 4 vCPU, 3 ГиБ RAM, около 28–36 ГиБ свободного диска.

Из-за этого QEMU 11.1.3, на который был рассчитан проект, нативно не
собирался: ему нужны Python ≥ 3.9, glib ≥ 2.66 и meson ≥ 1.5.

Решение: на Astra автоматически выбирается **QEMU 8.1.5**. Модель mlx4
совместима с ним: те же `pci_device.h`, `pci_dma_read() -> MemTxResult`,
`msix_init()` и `pci_irq_assert()`.

## 4. Хронология коммитов

| Коммит | Дата | Описание |
|---|---|---|
| `297b1e4` | 2026-11-30 | добавлен `run_astra_linux.sh`, генератор `results_raboty.md`, правки `versions.env`, README, Makefile |
| `505196e` | 2026-12-01 | исправлена проверка apt-пакетов при русской локали |
| `5c26ef9` | 2026-12-01 | модель mlx4 адаптирована под QEMU 8.1.5 |
| `9d43317` | 2026-12-01 | копирование отсутствующих UAPI-заголовков для executor |
| `a5c88a5` | 2026-12-01 | исправлена сборка syzkaller на GCC 8: virtio_ring и Clang-флаг |
| `a49f747` | 2026-12-01 | убраны kernel-заголовки vhost.h/vhost_types.h из executor |
| `b5675db` | 2026-12-01 | GCC 8: отключён `__no_stack_protector`, добавлен `-Wno-attributes` |
| `455cdbd` | 2026-12-01 | добавлен `tiny_script.sh` для диагностики сборки |
| `8ad7370` | 2026-12-01 | полный набор UAPI-заголовков из ядра 7.3.6 |
| `5fdda78` | 2026-12-01 | userspace-шим `linux/compiler.h` |
| `bb45a58` | 2026-12-01 | промежуточный отчёт `results_astra_linux.md` |
| финальный | 2026-12-01 | добавлен `khod_raboty.md`; из GitHub убраны лишние `*.md`/`*.pdf` |

## 5. Этапы работы

### 5.1. Скрипт для Astra

Добавлен `bonus_2/run_astra_linux.sh`:

- проверка Astra, диска, RAM, KVM и сети;
- установка зависимостей через `apt`;
- установка Go 1.27.4 в `work/toolchain/go`;
- установка meson 1.0.1 в отдельный venv;
- сборка libslirp 4.7.0, если в системе нет `libslirp-dev`;
- распаковка debootstrap 1.0.128 для Debian 12;
- создание swap-файла при нехватке RAM;
- последовательный запуск фаз `01`–`09`;
- запуск `syz-manager`, ожидание дашборда, фаззинг;
- остановка, сбор данных, генерация отчёта.

Команды:

```bash
cd bonus_2
sudo ./run_astra_linux.sh all
sudo ./run_astra_linux.sh deps
sudo ./run_astra_linux.sh syzkaller
sudo ./run_astra_linux.sh status
sudo ./run_astra_linux.sh report
./run_astra_linux.sh results
```

### 5.2. Автоматический отчёт

Добавлен `tools/make_results_raboty.py`:

- читает `results/latest`;
- формирует `results_raboty.md` ровно на 250 строк;
- при отсутствии данных ставит `н/д`, но сохраняет длину 250 строк.

### 5.3. QEMU 8.1.5

В `qemu/hw/net/mlx4.c` добавлена совместимость с QEMU 8.x:

- заголовок `hw/qdev-properties.h` вместо `hw/core/...` для QEMU < 9;
- сигнатура `mlx4_class_init` с `void *` вместо `const void *`;
- константность `interfaces` зависит от версии QEMU.

Проверено: QEMU 11.1.3 на macOS собирается, QEMU 8.1.5 компилирует модель
и регистрирует устройство `mlx4`.

### 5.4. Сборка syzkaller на GCC 8

Постепенно устранены ошибки:

1. `linux/wireguard.h` отсутствовал — скопирован из ядра 7.3.6.
2. `linux/time_types.h` отсутствовал — скопирован из ядра 7.3.6.
3. `virtio_ring.h` не компилировался как C++ — взят новый заголовок с
   поддержкой `VIRTIO_RING_NO_LEGACY`.
4. GCC не понимал `-Wno-unused-command-line-argument` — флаг удалён из
   `syz-make` для GCC.
5. `vhost_types.h` из ядра тянул `linux/compiler.h` — kernel-копии
   `vhost.h`/`vhost_types.h` больше не используются.
6. `no_stack_protector` не поддерживается GCC 8 — атрибут отключён для
   GCC < 11.
7. `DEVLINK_ATTR_NETNS_FD` и `__kernel_old_time_t` отсутствовали — взят
   полный UAPI из ядра 7.3.6 и `asm-generic/posix_types.h`.
8. `linux/compiler.h` отсутствовал — добавлен минимальный userspace-шим.

Для диагностики добавлен `bonus_2/tiny_script.sh`, который показывает
`error:`/`fatal error`/`undefined reference` и последние 120 строк журнала.

## 6. Проблемы и решения

| Симптом | Причина | Решение |
|---|---|---|
| все apt-пакеты «недоступны» | русская локаль apt: `Кандидат:` вместо `Candidate:` | `LC_ALL=C`, `apt-cache show`, диагностика |
| `hw/core/qdev-properties.h` не найден | QEMU 8.1.5 держит заголовок в `hw/` | условный include по `QEMU_VERSION_MAJOR` |
| `class_init` несовместим | в QEMU 8.1.5 `void *`, в 11 — `const void *` | условная сигнатура |
| `linux/wireguard.h` не найден | старый UAPI Astra | копирование из ядра 7.3.6 |
| `vring_desc` из `void*` | старый `virtio_ring.h` без guard | новый `virtio_ring.h` |
| `-Wno-unused-command-line-argument` | флаг Clang в syzkaller | удаление флага для GCC |
| `linux/compiler.h` не найден | kernel-заголовки в `vhost_types.h` | не копировать vhost-заголовки |
| `no_stack_protector` ignored | атрибут появился в GCC 11 | отключение для GCC < 11 |
| `DEVLINK_ATTR_NETNS_FD` | старый `devlink.h` | полный UAPI из 7.3.6 |
| `__kernel_old_time_t` | старый `asm-generic/posix_types.h` | копирование нового |
| мало места | 28–36 ГиБ свободно | `FORCE_DISK=1`, удаление swap/кэшей |

## 7. Результаты финального прогона

Прогон: `20261201-094655`.

- старт: `2026-12-01T09:46:55Z`;
- конец: `2026-12-01T10:47:06Z`;
- длительность: 1 ч 0 мин (3 611 с);
- VMMEM: 1024 МиБ;
- VMCPU: 2;
- VMCOUNT: 1;
- PROCS: 1;
- REPRODUCE: false;
- EVIL: 0;
- MSIX: 0;
- акселератор: TCG (KVM недоступен).

Этапы:

| Этап | Результат |
|---|---|
| зависимости Astra | OK |
| исходники | OK |
| ядро Linux | OK |
| QEMU + mlx4 | OK |
| rootfs | OK |
| syzkaller | OK |
| корпус | OK |
| запуск менеджера | OK |
| фаззинг | OK, 60 минут |
| снимок статистики | OK |
| остановка | OK |
| анализ | OK |

Итоговые счётчики:

- исполнено программ: **1 556**;
- корпус: **68**;
- уникальных падений: **1**;
- падение: `possible deadlock in blk_probe_dev`;
- верхний кадр: `blk_probe_dev+0x25/0x1a0`;
- репро: отсутствует (`REPRODUCE=false`);
- падений в драйвере mlx4 в этом прогоне не обнаружено.

Падение относится к блочному слою, а не к Mellanox. Для подтверждения нужен
отдельный прогон с `REPRODUCE=true` и большим временем фаззинга.

## 8. Что убрано из GitHub

По требованию к финальной сдаче из репозитория удалены:

- все `*.md` и `*.pdf` в `bonus_2/`, кроме `bonus_2/README.md`;
- промежуточный `results_astra_linux.md`;
- документация `bonus_2/docs/*.md`;
- `bonus_2/tz.md` и `bonus_2/qemu/README.md`;
- каталоги `bonus_2/based/` и `bonus_2/report/` не публикуются.

Локальные копии этих файлов остались на диске и добавлены в `.gitignore`,
поэтому они не попадут в следующие коммиты.

В репозитории остаются:

- код и скрипты проекта;
- `bonus_2/README.md`;
- `khod_raboty.md` (этот файл);
- исходники, конфиги, syzlang и тесты.

## 9. Как воспроизвести

```bash
git clone https://github.com/casha3/BOS_26_Chistov.git
cd BOS_26_Chistov/bonus_2

sudo env FORCE_DISK=1 ./run_astra_linux.sh deps
sudo env FORCE_DISK=1 ./run_astra_linux.sh all
```

Для ограниченной RAM:

```bash
sudo env FORCE_DISK=1 \
    SWAP_GB=0 \
    VMMEM=1024 VMCPU=2 VMCOUNT=1 PROCS=1 \
    JOBS=2 GOMEMLIMIT=1500MiB \
    FUZZ_MINUTES=60 \
    ./run_astra_linux.sh all
```

Диагностика сборки syzkaller:

```bash
./tiny_script.sh
```

## 10. Вывод

Проект `bonus_2` развёрнут на Astra Linux нативно, без chroot и внешней
Linux-машины. Собраны ядро, QEMU 8.1.5 с моделью ConnectX-3, syzkaller и
корпус. Выполнен часовой прогон, получены метрики исполнения и одно
побочное падение в блочном слое. Основные ограничения — отсутствие KVM,
3 ГиБ RAM и старый набор библиотек Astra, которые потребовали отдельных
патчей совместимости.
