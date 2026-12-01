#!/usr/bin/env bash
# Быстрая диагностика сборки syzkaller на Astra Linux.
#
# Использование:
#   ./tiny_script.sh                 # work/logs/syzkaller_build.log
#   ./tiny_script.sh /path/to/log    # произвольный журнал
#
# Показывает строки error/fatal error/undefined reference/Killed/collect2
# и последние 120 строк журнала.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
LOG="${1:-$ROOT/work/logs/syzkaller_build.log}"

if [ ! -f "$LOG" ]; then
    echo "ОШИБКА: нет файла журнала: $LOG" >&2
    echo "Сначала запустите сборку:" >&2
    echo "  sudo env FORCE_DISK=1 ./run_astra_linux.sh syzkaller" >&2
    exit 1
fi

echo "Журнал: $LOG"
echo
echo "=== error / fatal error / undefined reference / Killed / collect2 (последние 30) ==="
if ! grep -nE "error:|fatal error|undefined reference|Killed|collect2" "$LOG" | tail -30; then
    echo "(совпадений нет)"
fi
echo
echo "=== последние 120 строк ==="
tail -120 "$LOG"
