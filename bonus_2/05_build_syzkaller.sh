#!/usr/bin/env bash
# Фаза 5: сборка syzkaller и подключение собственных syzlang-описаний.
#
# На Linux собирается всё (syz-manager + syz-executor для linux/amd64).
# На macOS собираются host-инструменты (syz-manager, syz-db, syz-prog2c):
# это позволяет проверить описания и корпус, но полноценный прогон — на Linux.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
. "$ROOT/tools/lib_common.sh"

phase 5 "Сборка syzkaller"

need git
need_file "$SYZ_SRC/Makefile" "bash 01_fetch_sources.sh"

if ! have go; then
    die "нет Go. Установите: macOS — brew install go; Rocky — sudo dnf install golang"
fi

# --- syzlang: добавляем свой файл описаний ----------------------------
cp "$ROOT/syzlang/dev_mlx4.txt" "$SYZ_SRC/sys/linux/dev_mlx4.txt"
log "описания установлены: sys/linux/dev_mlx4.txt"

cd "$SYZ_SRC"

HOST_ARCH_MAPPED=$HOST_ARCH
case "$HOST_ARCH" in
    x86_64) HOST_ARCH_MAPPED=amd64 ;;
    aarch64|arm64) HOST_ARCH_MAPPED=arm64 ;;
esac

if [ "$HOST_OS" = "Linux" ]; then
    if [ "$TARGET_ARCH" != "$HOST_ARCH_MAPPED" ] && [ -z "${CROSS_COMPILE:-}" ]; then
        die "executor для linux/$TARGET_ARCH на хосте $HOST_ARCH требует CROSS_COMPILE.
Соберите на хосте той же архитектуры (arm64: Docker --platform linux/arm64).
Или задайте CROSS_COMPILE=<префикс>-."
    fi
    log "make TARGETOS=linux TARGETARCH=$TARGET_ARCH -j$JOBS (host + executor)"
    if ! run_logged "$LOGS/syzkaller_build.log" \
            make TARGETOS=linux TARGETARCH="$TARGET_ARCH" -j"$JOBS" \
            ${CROSS_COMPILE:+CROSS_COMPILE=$CROSS_COMPILE}; then
        die "сборка syzkaller (журнал: $LOGS/syzkaller_build.log)"
    fi
    need_file "$SYZ_SRC/bin/syz-manager" "make syzkaller"
    need_file "$SYZ_SRC/bin/${TARGET_OS}_${TARGET_ARCH}/syz-executor" "make syzkaller"
    need_file "$SYZ_SRC/bin/${TARGET_OS}_${TARGET_ARCH}/syz-execprog" "make syzkaller"
    log "bin/syz-manager, bin/${TARGET_OS}_${TARGET_ARCH}/syz-executor — готовы"
else
    log "macOS: собираю host-инструменты (make host) для target linux/$TARGET_ARCH"
    if ! run_logged "$LOGS/syzkaller_build.log" \
            make host TARGETOS=linux TARGETARCH="$TARGET_ARCH" -j"$JOBS"; then
        die "сборка host-инструментов syzkaller (журнал: $LOGS/syzkaller_build.log)"
    fi
    need_file "$SYZ_SRC/bin/syz-manager" "make host"
    warn "syz-executor для linux/$TARGET_ARCH на macOS не собирается (нужен ELF-кросс-компилятор)."
    warn "Полный прогон фаззера выполняйте на Rocky — там фаза 5 собирает всё."
fi

# syz-db нужен для упаковки корпуса; на всякий случай собираем отдельно.
if [ ! -x "$SYZ_SRC/bin/syz-db" ]; then
    log "собираю bin/syz-db"
    ( cd "$SYZ_SRC" && go build -o bin/syz-db ./tools/syz-db ) \
        >"$LOGS/syzkaller_syzdb.log" 2>&1 \
        || die "не удалось собрать syz-db (журнал: $LOGS/syzkaller_syzdb.log)"
fi

SYZ_COMMIT=$(git -C "$SYZ_SRC" rev-parse --short HEAD 2>/dev/null || echo unknown)
log "syzkaller: $SYZ_COMMIT"

success "syzkaller готов"
next_step "bash 06_prepare_corpus.sh"
