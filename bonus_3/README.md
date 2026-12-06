# Бонусное задание № 3 — мониторинг шифрования файлов по энтропии

Комплекс обнаруживает признаки шифрования файлов по энтропии Шеннона:
модуль ядра перехватывает записи, считает энтропию в пространстве ядра,
определяет процесс и отдаёт события демону; демон выбирает каталог,
настраивает порог, показывает события в реальном времени и ведёт журнал.

Проверено на Astra Linux Special Edition 1.7.5 (ядра 5.10 и 6.1), x86_64.

## Быстрый старт на Astra Linux

```bash
git clone git@github.com:casha3/BOS_26_Chistov.git
cd BOS_26_Chistov/bonus_3

sudo ./run_astra.sh all
```

Скрипт сам:

1. проверит окружение (ядро, заголовки, kprobes, gcc, диск);
2. установит при необходимости `linux-headers-$(uname -r)`, `build-essential`;
3. соберёт модуль `kernel/entropymon.ko` и утилиты;
4. загрузит модуль и выполнит самопроверку;
5. прогонит сценарии ТЗ и сетку «размер блока × порог»;
6. сформирует **`bonus_3/review.md`** ровно на 250 строк.

Быстрая проверка без длинного прогона (2 файла по 5 секунд вместо 10 по 60):

```bash
sudo FAST=1 ./run_astra.sh all
```

Если заголовков ядра нет и репозитории недоступны, установите вручную пакет
`linux-headers-$(uname -r)` (в Astra он называется так же или
`linux-headers-generic`) и повторите запуск.

## Что получится в результате

- `bonus_3/review.md` — отчёт на 250 строк: стенд, соответствие ТЗ,
  архитектура, методика, таблицы по сценариям, зависимость DR/FP от размера
  блока и порога, задержка обнаружения, накладные расходы, ограничения, вывод.
- `bonus_3/results/runs/<TS>/` — сырые данные: CSV событий, журналы
  шифрования, `metrics.json`, `metrics.md`, `phases.tsv`, `env.txt`.
- работающий модуль и утилиты: `kernel/entropymon.ko`, `user/fsentropyd`,
  `tools/encrypt_seq`, `tools/bench_write`.

## Состав

```
bonus_3/
  include/entropymon.h      общий интерфейс (события, ioctl)
  kernel/entropymon.c       модуль: kprobe vfs_write, энтропия Q16, /dev/entropymon
  user/fsentropyd.c         демон: обход каталога, пороги, live-вывод, CSV
  tools/encrypt_seq.c       тестовый шифровальщик ChaCha20, 1 файл/мин, restore
  tools/bench_write.c       генератор записей для сетки блок×порог и overhead
  experiments/scenarios.sh  сценарии ТЗ
  analyzer/analyze.py       расчёт DR, FP, задержек, накладных расходов
  analyzer/make_review.py   генерация review.md (ровно 250 строк)
  run_astra.sh              единая точка входа
```

## Как это работает

```
write()/pwrite()
      |
      v
 vfs_write()  <-- kprobe (атомарный контекст)
      |
      +-- access_ok + copy_from_user_nofault (до block_size байт)
      +-- энтропия Шеннона в Q16, без плавающей точки
      +-- состояние (dev, ino): H_before, базовая линия
      +-- H_after >= threshold и H_after - H_before >= delta ?
      |        |
      |        +-- да: get_file + workqueue -> d_path -> kfifo
      |
      v
 /dev/entropymon  --read()/poll()-->  fsentropyd  --> консоль + CSV
```

- **Порог** (`threshold`, по умолчанию 7.50 бит/байт) отсекает обычный
  текст (4.0–5.1).
- **Дельта** (`delta`, по умолчанию 1.50) требует существенного роста
  энтропии относительно базовой линии.
- **Базовая линия** считается модулем при добавлении файла через ioctl
  `ADD_BASELINE` (демон делает это при старте и для новых файлов).
- События содержат время, PID/TID, UID, имя процесса, путь, энтропию до и
  после, число байт и флаги.

## Ручное использование

```bash
sudo insmod kernel/entropymon.ko
ls -l /dev/entropymon

sudo ./user/fsentropyd --dir /tmp/test --threshold 7.5 --delta 1.5 \
     --block 4096 --log /tmp/events.csv

# в другом терминале
./tools/encrypt_seq --dir /tmp/test --files 3 --interval 60 --prepare --log /tmp/enc.csv

# остановка демона — Ctrl-C или SIGTERM
sudo rmmod entropymon
```

Параметры модуля доступны также через
`/sys/module/entropymon/parameters/{threshold,delta,block_size,log_all}`.

Восстановление исходных данных после теста:

```bash
./tools/encrypt_seq --dir /tmp/test --files 3 --restore
```

## Сценарии экспериментов

| Сценарий | Что делает | Ожидание |
|---|---|---|
| text | создание и правка текстовых файлов | тревог нет |
| copy | копирование файлов через `cat` | тревог нет |
| archive | `tar -czf`, `gzip -c` | ложные срабатывания (сжатие) |
| official | 10 файлов, по одному в минуту | DR близка к 100% |
| parallel | 4 процесса шифруют одновременно | все файлы обнаружены |
| sweep | блоки 256…16384 × пороги 6.50…7.90 | кривые DR/FP |
| overhead | запись с модулем и без | потеря пропускной способности |

## Ограничения метода

- Сжатие и шифрование неразличимы по энтропии — архивация даёт ложные
  срабатывания, это измеряется в отчёте.
- Уже сжатые файлы (JPEG, ZIP, MP4) не меняют энтропию при шифровании.
- Перехватывается `vfs_write` (`write`, `pwrite`); `mmap`, `io_uring`,
  `splice`, `writev` требуют отдельных механизмов.
- На блоках 256–512 байт оценка энтропии смещена вниз, порог нужно снижать
  или вводить поправку.
- Модуль фиксирует признак, но не доказывает шифрование и не восстанавливает
  данные; для восстановления используется резервная копия.

## Диагностика

| Проблема | Решение |
|---|---|
| `insmod: ... Unknown symbol` | не совпали ядро и заголовки; пересоберите на целевом ядре |
| `cc1: incompatible gcc/plugin versions` | ядро и gcc собраны разными сборками одного компилятора; сборка идёт через `kernel/cc-filter.sh`, который убирает `-fplugin=...`; не запускайте голый `kbuild` без этой обёртки |
| нет `/dev/entropymon` | `cat /sys/class/misc/entropymon/dev`, затем `mknod /dev/entropymon c <major> <minor>` |
| `rmmod: Module is in use` | завершите `fsentropyd` (SIGTERM), затем `rmmod` |
| `Module signature verification failed` | в прошивке включён Secure Boot; для Astra с SeaBIOS подпись не нужна, иначе подпишите модуль |
| `kprobe` не зарегистрировался | проверьте `CONFIG_KPROBES=y` в `/boot/config-$(uname -r)` и `dmesg` |
| apt печатает по-русски и скрипт не находит пакет | все вызовы apt идут с `LC_ALL=C`, locale не влияет |
| мало места | старые прогоны лежат в `results/runs/`; удалите ненужные |

## Требования

- Linux x86_64 (Astra Linux SE 1.7.5 или совместимый Debian-подобный дистрибутив).
- Ядро 5.10/6.1 с `CONFIG_KPROBES=y` и доступными заголовками.
- `gcc`, `make`, `python3` (для анализа), `tar`, `gzip`, `kmod`.
- Запуск от root (загрузка модуля, доступ к `/dev/entropymon`).
