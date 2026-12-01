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

# --- локальный патч: разрешить init-net AF_INET сокеты -------------------
# syzkaller по умолчанию запрещает syz_init_net_socket для AF_INET
# ("Don't let it mess with arbitrary sockets in init namespace"), заменяя
# family на -1. Нам это нужно, чтобы ioctl-ы на реальных mlx4-портах
# (eth1/eth2 в init netns) не получали ENODEV.
if grep -q "case arch.AF_NETLINK:" sys/linux/init.go &&
   ! grep -q "case 2: // AF_INET" sys/linux/init.go; then
    python3 - <<'PY'
p = "sys/linux/init.go"
s = open(p).read()
old = "\tcase arch.AF_NETLINK:"
new = ("\tcase 2: // AF_INET\n"
       "\t\t// mlx4 ports live in the init netns; allow the mlx4 variant.\n"
       "\tcase arch.AF_NETLINK:")
assert old in s
open(p, "w").write(s.replace(old, new, 1))
PY
    log "патч init.go: syz_init_net_socket разрешён для AF_INET"
fi

HOST_ARCH_MAPPED=$HOST_ARCH
case "$HOST_ARCH" in
    x86_64) HOST_ARCH_MAPPED=amd64 ;;
    aarch64|arm64) HOST_ARCH_MAPPED=arm64 ;;
esac

# syz-executor включает сравнительно новые UAPI-заголовки
# (linux/wireguard.h, linux/time_types.h и т.п.). В Astra Linux 1.7
# стоит старый linux-libc-dev, поэтому недостающие заголовки берём из
# исходников собираемого ядра. executor собирается с -Iexecutor/_include,
# так что туда достаточно положить отсутствующие файлы.
prepare_executor_uapi_headers() {
    local inc="$SYZ_SRC/executor/_include"
    local src="$LINUX_SRC/include/uapi"
    mkdir -p "$inc/linux" "$inc/asm-generic"
    # В Astra 1.7 linux-libc-dev древний (4.19), а syzkaller master
    # использует новые UAPI-константы (devlink, ethtool, if_link, ...),
    # новые time_types.h/wireguard.h и C++-совместимый virtio_ring.h.
    # Поэтому берём весь userspace-слой UAPI из собираемого ядра 7.3.6.
    if [ -d "$src/linux" ]; then
        cp -R "$src/linux/." "$inc/linux/"
        # vhost_types.h из дерева ядра включает linux/compiler.h, которого
        # нет в userspace Astra; системные vhost.h/vhost_types.h работают.
        rm -f "$inc/linux/vhost.h" "$inc/linux/vhost_types.h"
        log "UAPI: скопированы linux/* из $LINUX_SRC"
    else
        warn "UAPI: нет каталога $src/linux"
    fi
    if [ -f "$src/asm-generic/posix_types.h" ]; then
        cp "$src/asm-generic/posix_types.h" "$inc/asm-generic/posix_types.h"
        log "UAPI: обновлён asm-generic/posix_types.h"
    fi
    # linux/futex.h и linux/kvm.h из 7.3.6 включают linux/compiler.h,
    # которого нет в linux-libc-dev Astra. Для userspace достаточно
    # пустых аннотаций __user/__force/__bitwise.
    cat > "$inc/linux/compiler.h" <<'EOF'
#ifndef _LINUX_COMPILER_H
#define _LINUX_COMPILER_H

#ifndef __user
#define __user
#endif
#ifndef __force
#define __force
#endif
#ifndef __iomem
#define __iomem
#endif
#ifndef __must_check
#define __must_check
#endif
#ifndef __always_inline
#define __always_inline inline __attribute__((always_inline))
#endif
#ifndef __attribute_const__
#define __attribute_const__ __attribute__((__const__))
#endif
#ifndef __printf
#define __printf(a, b) __attribute__((format(printf, a, b)))
#endif
#ifndef __scanf
#define __scanf(a, b) __attribute__((format(scanf, a, b)))
#endif
#ifndef __acquires
#define __acquires(x)
#endif
#ifndef __releases
#define __releases(x)
#endif
#ifndef __cond_acquires
#define __cond_acquires(x, y)
#endif
#ifndef __must_hold
#define __must_hold(x)
#endif

#endif /* _LINUX_COMPILER_H */
EOF
    log "UAPI: добавлен userspace-шим linux/compiler.h"
    if [ ! -f "$inc/linux/wireguard.h" ]; then
        warn "UAPI: нет $inc/linux/wireguard.h"
    fi
}

# GCC не понимает кланговый -Wno-unused-command-line-argument. В syzkaller
# он попадает в commonCFlags, а из-за -Werror любая диагностика превращает
# его в фатальную ошибку. Для GCC убираем его из syz-make.
prepare_executor_compiler_flags() {
    local targets="$SYZ_SRC/sys/targets/targets.go"
    [ -f "$targets" ] || return 0
    if "${CXX:-g++}" --version 2>/dev/null | head -n 1 | grep -qiE 'gcc|g\+\+'; then
        if grep -q '"-Wno-unused-command-line-argument"' "$targets"; then
            sed -i '/"-Wno-unused-command-line-argument",/d' "$targets"
            log "syz-make: удалён кланговый флаг -Wno-unused-command-line-argument для GCC"
        fi
    fi
}

# GCC < 11 не знает __attribute__((no_stack_protector)) и сыплет
# -Wattributes на каждый guest_handle_* в common_kvm_syzos.h.
# Определяем атрибут пустым для старого GCC.
prepare_executor_gcc_compat() {
    local hdr="$SYZ_SRC/executor/common_kvm_syzos.h"
    [ -f "$hdr" ] || return 0
    if ! "${CXX:-g++}" --version 2>/dev/null | head -n 1 | grep -qiE 'gcc|g\+\+'; then
        return 0
    fi
    if grep -q '^#define __no_stack_protector __attribute__((no_stack_protector))' "$hdr"; then
        python3 - "$hdr" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
old = "#define __no_stack_protector __attribute__((no_stack_protector))"
new = """#if defined(__GNUC__) && !defined(__clang__) && __GNUC__ < 11
#define __no_stack_protector
#else
#define __no_stack_protector __attribute__((no_stack_protector))
#endif"""
if old in text:
    open(path, "w", encoding="utf-8").write(text.replace(old, new, 1))
PY
        log "GCC<11: __no_stack_protector отключён в common_kvm_syzos.h"
    fi
}

if [ "$HOST_OS" = "Linux" ]; then
    prepare_executor_uapi_headers
    prepare_executor_compiler_flags
    prepare_executor_gcc_compat
    if [ "$TARGET_ARCH" != "$HOST_ARCH_MAPPED" ] && [ -z "${CROSS_COMPILE:-}" ]; then
        die "executor для linux/$TARGET_ARCH на хосте $HOST_ARCH требует CROSS_COMPILE.
Соберите на хосте той же архитектуры (arm64: Docker --platform linux/arm64).
Или задайте CROSS_COMPILE=<префикс>-."
    fi
    log "make TARGETOS=linux TARGETARCH=$TARGET_ARCH -j$JOBS (host + executor)"
    if ! run_logged "$LOGS/syzkaller_build.log" \
            make TARGETOS=linux TARGETARCH="$TARGET_ARCH" -j"$JOBS" \
            ${CROSS_COMPILE:+CROSS_COMPILE=$CROSS_COMPILE} \
            CXXFLAGS="${CXXFLAGS:-} -D__EXPORTED_HEADERS__ -Wno-error -Wno-attributes"; then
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
