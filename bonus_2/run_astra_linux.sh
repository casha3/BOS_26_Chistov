#!/usr/bin/env bash
# Нативная сборка, запуск и отчёт проекта bonus_2 на Astra Linux.
#
#   sudo ./run_astra_linux.sh all        # deps -> fetch -> kernel -> qemu ->
#                                        # image -> syzkaller -> corpus ->
#                                        # run -> 60 мин фаззинга -> report
#   ./run_astra_linux.sh deps|fetch|kernel|qemu|image|syzkaller|corpus
#   ./run_astra_linux.sh run             # запустить syz-manager (detached)
#   ./run_astra_linux.sh status          # состояние, счётчики, покрытие
#   ./run_astra_linux.sh stop            # корректно остановить менеджер
#   ./run_astra_linux.sh report          # собрать данные и results_raboty.md
#   ./run_astra_linux.sh results         # только пересобрать results_raboty.md
#   ./run_astra_linux.sh params          # показать вычисленные параметры
#   ./run_astra_linux.sh cleanup         # остановить менеджер и убрать swap
#
# Почему QEMU 8.1.5, а не 11.1.3:
#   Astra Linux SE 1.7 — это Debian 10: Python 3.7, glib 2.58, meson 0.49.
#   QEMU 11.1.3 требует Python >= 3.9, glib >= 2.66, meson >= 1.5 и нативно
#   не собирается. QEMU 8.1.5 требует Python >= 3.7, glib >= 2.56,
#   meson >= 0.63; API устройства mlx4 (pci_device.h, pci_dma_read/MemTxResult,
#   msix_init, pci_irq_assert) в нём тот же. Версия выбирается автоматически
#   в tools/versions.env и фиксируется в отчёте.
#
# Параметры (переопределяются переменными):
#   JOBS FUZZ_MINUTES VMMEM VMCPU VMCOUNT PROCS EVIL MSIX SWAP_GB
#   GO_VERSION MESON_VERSION QEMU_VERSION FORCE_DEPS=1 FORCE_GO=1
#   FORCE_LIBSLIRP=1 FORCE_DISK=1 DASHBOARD_TIMEOUT=900
#
# Запускать можно и от обычного пользователя: скрипт сам перезапустится
# через sudo (нужны apt, mkswap/swapon, mkfs.ext4 и запись в work/).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)

. "$ROOT/tools/lib_common.sh"

CMD="${1:-all}"
[ $# -gt 0 ] && shift || true

usage() {
    cat <<'EOF'
run_astra_linux.sh — сборка/запуск/отчёт bonus_2 на Astra Linux

  all        полный цикл: deps -> fetch -> kernel -> qemu -> image ->
             syzkaller -> corpus -> run -> фаззинг -> report
  deps       apt-пакеты, Go, meson, libslirp, debootstrap, swap
  fetch      linux-7.3.6, qemu-8.1.5, syzkaller
  kernel     ядро с KASAN/KCOV/lockdep и mlx4
  qemu       QEMU с моделью Mellanox ConnectX-3
  image      Debian 12 rootfs + SSH-ключ
  syzkaller  syzkaller + syzlang
  corpus     seeds -> corpus.db
  run        запустить syz-manager (detached)
  stop       остановить syz-manager
  status     pid, счётчики, покрытие, падения, отчёт
  report     снимок /cover, анализ и results_raboty.md
  results    только пересобрать results_raboty.md
  params     показать вычисленные параметры
  cleanup    остановить менеджер, выключить и удалить swap

Переменные: JOBS FUZZ_MINUTES VMMEM VMCPU VMCOUNT PROCS EVIL MSIX SWAP_GB
  GO_VERSION MESON_VERSION QEMU_VERSION FORCE_DEPS FORCE_GO FORCE_LIBSLIRP
  FORCE_DISK DASHBOARD_TIMEOUT

Примеры:
  sudo ./run_astra_linux.sh all
  FUZZ_MINUTES=30 sudo ./run_astra_linux.sh all
  EVIL=1 FUZZ_MINUTES=120 sudo ./run_astra_linux.sh all
  ./run_astra_linux.sh status && ./run_astra_linux.sh results
EOF
}

case "$CMD" in
    -h|--help|help) usage; exit 0 ;;
    all|deps|fetch|kernel|qemu|image|syzkaller|corpus|run|stop|status|report|results|params|cleanup) ;;
    *) usage >&2; die "неизвестная команда: $CMD" ;;
esac

# --- root / sudo ------------------------------------------------------
if [ "$(id -u)" != 0 ]; then
    if command -v sudo >/dev/null 2>&1; then
        TARGET_USER="${USER:-$(id -un)}"
        exec sudo -E env TARGET_USER="$TARGET_USER" bash "$ROOT/run_astra_linux.sh" "$CMD" "$@"
    fi
    die "нужен root или sudo (apt, swapon, mkfs.ext4)"
fi
TARGET_USER="${TARGET_USER:-${SUDO_USER:-root}}"

# --- каталоги и параметры --------------------------------------------
ASTRA_DIR="$WORK/astra"
TOOL_DIR="$WORK/toolchain"
GOROOT_DIR="$TOOL_DIR/go"
VENV_DIR="$TOOL_DIR/venv"
TOOL_BIN="$TOOL_DIR/bin"
DEPS_DIR="$WORK/deps"
DEBOOTSTRAP_ROOT="$TOOL_DIR/debootstrap"
PHASE_LOG_DIR="$LOGS/astra"
PHASES="$ASTRA_DIR/phases.tsv"
HOSTENV="$ASTRA_DIR/host.env"
SWAPFILE="$ASTRA_DIR/swapfile"

GO_VERSION="${GO_VERSION:-1.27.4}"
MESON_VERSION="${MESON_VERSION:-1.0.1}"
LIBSLIRP_VERSION="${LIBSLIRP_VERSION:-4.7.0}"
FUZZ_MINUTES="${FUZZ_MINUTES:-60}"
DASHBOARD_TIMEOUT="${DASHBOARD_TIMEOUT:-900}"
MIN_DISK_GB="${MIN_DISK_GB:-35}"
DEBOOTSTRAP_DEB_URL="${DEBOOTSTRAP_DEB_URL:-https://deb.debian.org/debian/pool/main/d/debootstrap/debootstrap_1.0.128+nmu2+deb12u2_all.deb}"
LIBSLIRP_URL="${LIBSLIRP_URL:-https://gitlab.freedesktop.org/slirp/libslirp/-/archive/v${LIBSLIRP_VERSION}/libslirp-v${LIBSLIRP_VERSION}.tar.gz}"

mkdirs
mkdir -p "$ASTRA_DIR" "$TOOL_DIR" "$TOOL_BIN" "$DEPS_DIR" "$PHASE_LOG_DIR"

if [ -z "${SWAP_GB:-}" ]; then
    if [ "${MEM_GB:-0}" -gt 0 ] && [ "${MEM_GB:-0}" -lt 6 ]; then
        SWAP_GB=4
    else
        SWAP_GB=0
    fi
fi

KVM_OK=0
if [ "$HOST_OS" = "Linux" ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    KVM_OK=1
fi
KVM_STATE="нет доступа"
[ "$KVM_OK" = "1" ] && KVM_STATE="ok"

VMCPU="${VMCPU:-2}"
if [ "$KVM_OK" = "1" ]; then
    VMMEM="${VMMEM:-2048}"
    VMCOUNT="${VMCOUNT:-1}"
    PROCS="${PROCS:-2}"
    REPRODUCE="${REPRODUCE:-true}"
else
    VMMEM="${VMMEM:-1536}"
    VMCOUNT=1
    PROCS="${PROCS:-1}"
    REPRODUCE="${REPRODUCE:-false}"
fi
EVIL="${EVIL:-0}"
MSIX="${MSIX:-0}"
GOMEMLIMIT="${GOMEMLIMIT:-2GiB}"

case "$FUZZ_MINUTES" in
    ''|*[!0-9]*) die "FUZZ_MINUTES должно быть целым числом (сейчас: '$FUZZ_MINUTES')" ;;
esac
case "$SWAP_GB" in
    ''|*[!0-9]*) die "SWAP_GB должно быть целым числом (сейчас: '$SWAP_GB')" ;;
esac
case "$JOBS" in
    ''|*[!0-9]*) die "JOBS должно быть целым числом (сейчас: '$JOBS')" ;;
esac

DISK_FREE_GB=$(df -Pk "$ROOT" 2>/dev/null | awk 'NR==2{printf "%d", $4/1024/1024}' || true)
[ -n "$DISK_FREE_GB" ] || DISK_FREE_GB=0

pick_cc() {
    local c
    for c in gcc-12 gcc-11 gcc-10 gcc-9 gcc; do
        if command -v "$c" >/dev/null 2>&1; then
            echo "$c"
            return 0
        fi
    done
    echo gcc
}
CC_BIN=$(pick_cc)
CXX_BIN="g++"
case "$CC_BIN" in
    gcc-*) CXX_BIN="g++-${CC_BIN#gcc-}" ;;
esac
command -v "$CXX_BIN" >/dev/null 2>&1 || CXX_BIN="c++"

is_astra() {
    [ -r /etc/astra_version ] && return 0
    grep -qi 'astra' /etc/os-release 2>/dev/null
}

# --- окружение --------------------------------------------------------
prepare_env() {
    export PATH="$GOROOT_DIR/bin:$VENV_DIR/bin:$TOOL_BIN:$PATH"
    export GOROOT="$GOROOT_DIR"
    export GOPATH="$ASTRA_DIR/gopath"
    export GOCACHE="$ASTRA_DIR/gocache"
    export GOMODCACHE="$ASTRA_DIR/gomodcache"
    export PKG_CONFIG_PATH="$DEPS_DIR/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
    export LD_LIBRARY_PATH="$DEPS_DIR/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    export CC="$CC_BIN"
    export CXX="$CXX_BIN"
    export HOSTCC="$CC_BIN"
    export QEMU_VERSION
    export JOBS
    export GOMEMLIMIT
    if [ -d "$DEBOOTSTRAP_ROOT/usr/share/debootstrap" ]; then
        export DEBOOTSTRAP_DIR="$DEBOOTSTRAP_ROOT/usr/share/debootstrap"
    fi
}

write_host_env() {
    local os_name cpu_model
    os_name=$( ( . /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-unknown}" ) ) || os_name=unknown
    cpu_model=$(awk -F: '/model name/{gsub(/^ +/, "", $2); print $2; exit}' /proc/cpuinfo 2>/dev/null || echo unknown)
    {
        printf 'OS_NAME=%s\n' "$os_name"
        printf 'OS_ID=%s\n' "${OS_ID:-unknown}"
        printf 'ASTRA=%s\n' "$(is_astra && echo yes || echo no)"
        printf 'KERNEL=%s\n' "$(uname -r)"
        printf 'ARCH=%s\n' "$HOST_ARCH"
        printf 'CPU_MODEL=%s\n' "$cpu_model"
        printf 'NCPU=%s\n' "$NCPU"
        printf 'MEM_GB=%s\n' "$MEM_GB"
        printf 'DISK_FREE_GB=%s\n' "$DISK_FREE_GB"
        printf 'KVM=%s\n' "$KVM_STATE"
        printf 'CC=%s\n' "$CC_BIN"
        printf 'GO_VERSION=%s\n' "$GO_VERSION"
        printf 'MESON_VERSION=%s\n' "$MESON_VERSION"
        printf 'QEMU_VERSION=%s\n' "$QEMU_VERSION"
        printf 'IMAGE_SIZE=%s\n' "$IMAGE_SIZE"
        printf 'JOBS=%s\n' "$JOBS"
        printf 'SWAP_GB=%s\n' "$SWAP_GB"
        printf 'FUZZ_MINUTES=%s\n' "$FUZZ_MINUTES"
        printf 'VMMEM=%s\n' "$VMMEM"
        printf 'VMCPU=%s\n' "$VMCPU"
        printf 'VMCOUNT=%s\n' "$VMCOUNT"
        printf 'PROCS=%s\n' "$PROCS"
        printf 'REPRODUCE=%s\n' "$REPRODUCE"
        printf 'EVIL=%s\n' "$EVIL"
        printf 'MSIX=%s\n' "$MSIX"
        printf 'GENERATED_AT=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    } > "$HOSTENV"
}

# --- проверки ---------------------------------------------------------
preflight_soft() {
    if [ "$HOST_OS" != "Linux" ]; then
        die "скрипт для Linux (обнаружено $HOST_OS)"
    fi
    case "$HOST_ARCH" in
        x86_64) ;;
        *) die "поддерживается x86_64 (обнаружено $HOST_ARCH)" ;;
    esac
    if ! is_astra; then
        warn "это не Astra Linux (ID=${OS_ID:-unknown}); продолжаю как Debian-совместимый стенд"
    fi
    if ! command -v apt-get >/dev/null 2>&1; then
        die "нужен apt-get (Astra/Debian)"
    fi
}

preflight_hard() {
    preflight_soft
    if is_astra && [ "$QEMU_VERSION" = "11.1.3" ]; then
        warn "QEMU_VERSION=11.1.3 на Astra 1.7 нативно не собирается (Python 3.7/glib 2.58)."
        warn "Ожидается QEMU 8.1.5 из tools/versions.env; проверьте QEMU_VERSION."
    fi
    if [ "$DISK_FREE_GB" -lt "$MIN_DISK_GB" ] && [ "${FORCE_DISK:-0}" != "1" ]; then
        die "мало места: ${DISK_FREE_GB} ГиБ свободно, нужно >= ${MIN_DISK_GB} ГиБ
(ядро ~20-25, QEMU ~5, образ 3-4). FORCE_DISK=1 — продолжить."
    fi
    if [ "$DISK_FREE_GB" -lt 45 ]; then
        warn "свободно ${DISK_FREE_GB} ГиБ: для ядра с KASAN рекомендуется >= 45 ГиБ"
    fi
    if [ "$MEM_GB" -lt 4 ] 2>/dev/null; then
        warn "RAM ${MEM_GB} ГиБ: сборка ядра будет медленной; включится swap"
    fi
    if [ "$KVM_OK" != "1" ]; then
        warn "нет доступа к /dev/kvm: QEMU пойдёт через TCG (медленно, но работает)"
    fi
    command -v curl >/dev/null 2>&1 || die "нужен curl (apt-get install curl)"
    command -v python3 >/dev/null 2>&1 || die "нужен python3"
    command -v tar >/dev/null 2>&1 || die "нужен tar"
}

# --- apt --------------------------------------------------------------
apt_install_available() {
    local pkgs="$1" p available="" missing_required=""
    # Astra переводит вывод apt на русский ("Кандидат:"), поэтому все
    # проверки и журналы apt ведём в C-локали.
    export LC_ALL=C LANG=C
    local required="build-essential libglib2.0-dev libpixman-1-dev zlib1g-dev \
ninja-build python3 python3-venv python3-pip flex bison bc libelf-dev libssl-dev \
libncurses-dev e2fsprogs openssh-client curl git wget xz-utils perl cpio rsync kmod"

    log "apt-get update"
    apt-get -o Acquire::Retries=3 update >"$PHASE_LOG_DIR/apt-update.log" 2>&1 \
        || { tail -n 30 "$PHASE_LOG_DIR/apt-update.log" >&2; die "apt-get update (журнал: $PHASE_LOG_DIR/apt-update.log)"; }

    for p in $pkgs; do
        # apt-cache show не зависит от локали; policy с LC_ALL=C — запасной вариант.
        if apt-cache show "$p" >/dev/null 2>&1 || \
           LC_ALL=C apt-cache policy "$p" 2>/dev/null | grep -qE 'Candidate: [^(]'; then
            available="$available $p"
        else
            warn "пакет $p недоступен в Astra — пропускаю"
        fi
    done

    for p in $required; do
        case " $available " in
            *" $p "*) ;;
            *) missing_required="$missing_required $p" ;;
        esac
    done
    if [ -n "$missing_required" ]; then
        warn "критичные пакеты недоступны:$missing_required"
        warn "диагностика apt (локаль C):"
        LC_ALL=C apt-cache policy python3 2>&1 | head -n 20 >&2 || true
        warn "хвост apt-update.log:"
        tail -n 30 "$PHASE_LOG_DIR/apt-update.log" >&2 || true
        die "проверьте /etc/apt/sources.list и доступность репозиториев Astra"
    fi

    [ -n "$available" ] || die "не удалось найти ни одного пакета из списка"
    log "apt-get install:$available"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $available \
        >"$PHASE_LOG_DIR/apt-install.log" 2>&1 \
        || { tail -n 40 "$PHASE_LOG_DIR/apt-install.log" >&2; die "apt-get install (журнал: $PHASE_LOG_DIR/apt-install.log)"; }
}

# --- Go ---------------------------------------------------------------
ensure_go() {
    local current=""
    if [ -x "$GOROOT_DIR/bin/go" ]; then
        current=$("$GOROOT_DIR/bin/go" version 2>/dev/null | awk '{print $3}' | sed 's/^go//')
    fi
    if [ "$current" = "$GO_VERSION" ] && [ "${FORCE_GO:-0}" != "1" ]; then
        log "Go уже установлен: $current"
        return 0
    fi
    log "скачиваю Go $GO_VERSION"
    curl -fL --retry 3 -o "$ASTRA_DIR/go.tar.gz" \
        "https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz" \
        || die "не удалось скачать Go $GO_VERSION"
    rm -rf "$GOROOT_DIR"
    tar -C "$TOOL_DIR" -xzf "$ASTRA_DIR/go.tar.gz" \
        || die "не удалось распаковать Go"
    [ -x "$GOROOT_DIR/bin/go" ] || die "нет $GOROOT_DIR/bin/go"
    log "Go: $("$GOROOT_DIR/bin/go" version)"
}

# --- meson/ninja ------------------------------------------------------
ensure_meson() {
    if [ ! -x "$VENV_DIR/bin/python" ]; then
        log "создаю venv: $VENV_DIR"
        python3 -m venv "$VENV_DIR" \
            || die "python3 -m venv не работает (apt-get install python3-venv python3-pip)"
    fi
    if ! "$VENV_DIR/bin/meson" --version 2>/dev/null | grep -qx "$MESON_VERSION" || \
       [ "${FORCE_DEPS:-0}" = "1" ]; then
        log "устанавливаю meson $MESON_VERSION в venv"
        "$VENV_DIR/bin/pip" install --upgrade "pip<24.1" "setuptools<70" wheel \
            >"$PHASE_LOG_DIR/pip-base.log" 2>&1 || true
        local pip_pkgs="meson==$MESON_VERSION"
        if ! command -v ninja >/dev/null 2>&1; then
            pip_pkgs="$pip_pkgs ninja==1.11.1.1"
        fi
        "$VENV_DIR/bin/pip" install $pip_pkgs \
            >"$PHASE_LOG_DIR/pip-meson.log" 2>&1 \
            || { tail -n 30 "$PHASE_LOG_DIR/pip-meson.log" >&2; die "pip install meson (журнал: $PHASE_LOG_DIR/pip-meson.log)"; }
    fi
    log "meson: $("$VENV_DIR/bin/meson" --version 2>/dev/null || echo н/д)"
    if ! command -v ninja >/dev/null 2>&1; then
        [ -x "$VENV_DIR/bin/ninja" ] || die "нет ninja (apt-get install ninja-build или pip install ninja)"
    fi
}

# --- libslirp ---------------------------------------------------------
ensure_libslirp() {
    local v=""
    if pkg-config --exists slirp 2>/dev/null; then
        v=$(pkg-config --modversion slirp 2>/dev/null || echo "?")
        log "libslirp уже доступен: $v"
        return 0
    fi
    if LC_ALL=C apt-cache show libslirp-dev >/dev/null 2>&1 || \
       LC_ALL=C apt-cache policy libslirp-dev 2>/dev/null | grep -qE 'Candidate: [^(]'; then
        log "пробую системный libslirp-dev"
        if DEBIAN_FRONTEND=noninteractive LC_ALL=C apt-get install -y --no-install-recommends libslirp-dev \
                >"$PHASE_LOG_DIR/apt-libslirp.log" 2>&1 && pkg-config --exists slirp 2>/dev/null; then
            log "libslirp: $(pkg-config --modversion slirp)"
            return 0
        fi
        warn "системный libslirp-dev не подошёл — собираю из исходников"
    fi
    log "собираю libslirp $LIBSLIRP_VERSION в $DEPS_DIR"
    curl -fL --retry 3 -o "$ASTRA_DIR/libslirp.tar.gz" "$LIBSLIRP_URL" \
        || die "не удалось скачать libslirp $LIBSLIRP_VERSION"
    rm -rf "$ASTRA_DIR/libslirp-src"
    mkdir -p "$ASTRA_DIR/libslirp-src"
    tar -xzf "$ASTRA_DIR/libslirp.tar.gz" -C "$ASTRA_DIR/libslirp-src" --strip-components=1 \
        || die "не удалось распаковать libslirp"
    (
        cd "$ASTRA_DIR/libslirp-src"
        "$VENV_DIR/bin/meson" setup build --prefix="$DEPS_DIR" --libdir=lib --buildtype=release \
            >"$PHASE_LOG_DIR/libslirp-configure.log" 2>&1 \
            || { tail -n 30 "$PHASE_LOG_DIR/libslirp-configure.log" >&2; exit 1; }
        ninja -C build install >"$PHASE_LOG_DIR/libslirp-build.log" 2>&1 \
            || { tail -n 30 "$PHASE_LOG_DIR/libslirp-build.log" >&2; exit 1; }
    ) || die "сборка libslirp не удалась (журналы: $PHASE_LOG_DIR/libslirp-*.log)"
    export PKG_CONFIG_PATH="$DEPS_DIR/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
    pkg-config --exists slirp || die "libslirp установлен, но pkg-config его не видит"
    log "libslirp: $(pkg-config --modversion slirp)"
}

# --- debootstrap ------------------------------------------------------
ensure_debootstrap() {
    local real="$DEBOOTSTRAP_ROOT/usr/sbin/debootstrap" wrapper="$TOOL_BIN/debootstrap"
    if [ -x "$wrapper" ] && [ -x "$real" ] && [ "${FORCE_DEPS:-0}" != "1" ]; then
        log "debootstrap уже распакован: $real"
        return 0
    fi
    command -v ar >/dev/null 2>&1 || die "нужен ar (binutils)"
    command -v wget >/dev/null 2>&1 || die "нужен wget"
    log "скачиваю debootstrap для Debian 12 (bookworm)"
    curl -fL --retry 3 -o "$ASTRA_DIR/debootstrap.deb" "$DEBOOTSTRAP_DEB_URL" \
        || die "не удалось скачать debootstrap"
    rm -rf "$DEBOOTSTRAP_ROOT"
    mkdir -p "$DEBOOTSTRAP_ROOT"
    ar p "$ASTRA_DIR/debootstrap.deb" data.tar.gz | tar -xzf - -C "$DEBOOTSTRAP_ROOT" \
        || die "не удалось распаковать debootstrap .deb"
    chmod +x "$real" 2>/dev/null || true
    mkdir -p "$TOOL_BIN"
    cat > "$wrapper" <<EOF
#!/bin/sh
DEBOOTSTRAP_DIR="$DEBOOTSTRAP_ROOT/usr/share/debootstrap"
export DEBOOTSTRAP_DIR
exec "$real" --no-check-gpg "\$@"
EOF
    chmod +x "$wrapper"
    "$wrapper" --version >/dev/null 2>&1 || log "debootstrap: версия не определена, продолжаю"
    success "debootstrap (bookworm) готов"
}

# --- swap -------------------------------------------------------------
swap_active() {
    [ -f "$SWAPFILE" ] || return 1
    if command -v swapon >/dev/null 2>&1; then
        swapon --show=NAME --noheadings 2>/dev/null | grep -Fqx "$SWAPFILE" && return 0
        swapon -s 2>/dev/null | awk 'NR>1{print $1}' | grep -Fqx "$SWAPFILE" && return 0
    fi
    return 1
}

setup_swap() {
    local gb="${SWAP_GB:-0}"
    [ "$gb" -gt 0 ] 2>/dev/null || return 0
    if swap_active; then
        log "swap уже включён: $SWAPFILE"
        return 0
    fi
    if [ "$DISK_FREE_GB" -lt $((gb + 8)) ] && [ "${FORCE_DISK:-0}" != "1" ]; then
        warn "мало места для swap ${gb} ГиБ — пропускаю swap"
        SWAP_GB=0
        return 0
    fi
    log "создаю swap ${gb} ГиБ: $SWAPFILE"
    rm -f "$SWAPFILE"
    if ! fallocate -l "${gb}G" "$SWAPFILE" 2>/dev/null; then
        dd if=/dev/zero of="$SWAPFILE" bs=1M count=$((gb * 1024)) status=none || {
            warn "не удалось создать swap-файл"; rm -f "$SWAPFILE"; SWAP_GB=0; return 0;
        }
    fi
    chmod 600 "$SWAPFILE"
    mkswap "$SWAPFILE" >/dev/null 2>&1 || { warn "mkswap не удался"; rm -f "$SWAPFILE"; SWAP_GB=0; return 0; }
    swapon "$SWAPFILE" 2>/dev/null || { warn "swapon не удался"; rm -f "$SWAPFILE"; SWAP_GB=0; return 0; }
    log "swap включён: $(swapon --show=NAME,SIZE --noheadings 2>/dev/null | tr '\n' ' ')"
}

# --- deps -------------------------------------------------------------
astra_deps() {
    preflight_hard
    export DEBIAN_FRONTEND=noninteractive
    local pkgs="build-essential pkg-config git wget curl ca-certificates xz-utils tar \
flex bison bc binutils libelf-dev libssl-dev libncurses-dev libglib2.0-dev \
libglib2.0-dev-bin libpixman-1-dev zlib1g-dev ninja-build python3 python3-venv \
python3-pip python3-setuptools python3-wheel python3-distutils python3-dev \
python3-distlib python3-packaging perl cpio rsync e2fsprogs openssh-client \
iproute2 sudo kmod gettext"
    apt_install_available "$pkgs"
    prepare_env
    ensure_go
    ensure_meson
    ensure_libslirp
    ensure_debootstrap
    setup_swap
    write_host_env
    success "зависимости Astra готовы"
}

# --- фазы пайплайна ---------------------------------------------------
phase_fetch() {
    prepare_env
    bash "$ROOT/01_fetch_sources.sh"
}

phase_kernel() {
    prepare_env
    bash "$ROOT/02_build_kernel.sh"
}

phase_qemu() {
    prepare_env
    bash "$ROOT/03_build_qemu_mlx4.sh"
}

phase_image() {
    prepare_env
    bash "$ROOT/04_build_image.sh"
}

phase_syzkaller() {
    prepare_env
    bash "$ROOT/05_build_syzkaller.sh"
}

phase_corpus() {
    prepare_env
    bash "$ROOT/06_prepare_corpus.sh"
}

manager_alive() {
    [ -f "$WORK/manager.pid" ] || return 1
    local pid
    pid=$(cat "$WORK/manager.pid" 2>/dev/null || true)
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

wait_dashboard() {
    local i
    command -v curl >/dev/null 2>&1 || return 0
    log "ожидаю дашборд http://127.0.0.1:56741 (до ${DASHBOARD_TIMEOUT} с)"
    for i in $(seq 1 "$DASHBOARD_TIMEOUT"); do
        if curl -sf --max-time 2 "http://127.0.0.1:56741/stats" >/dev/null 2>&1; then
            success "дашборд отвечает"
            return 0
        fi
        if ! manager_alive; then
            warn "syz-manager завершился до старта дашборда"
            return 1
        fi
        sleep 1
    done
    warn "дашборд не ответил за ${DASHBOARD_TIMEOUT} с — смотрите $MANAGER_LOG"
    return 1
}

phase_start_manager() {
    prepare_env
    if manager_alive; then
        log "syz-manager уже работает (pid $(cat "$WORK/manager.pid"))"
        wait_dashboard || true
        return 0
    fi
    rm -f "$WORK/manager.pid"
    export VMMEM VMCPU VMCOUNT PROCS REPRODUCE EVIL MSIX
    DETACH=1 bash "$ROOT/07_run_manager.sh"
    wait_dashboard || true
}

fuzz_wait() {
    local minutes="${FUZZ_MINUTES:-0}" end now left
    if [ "$minutes" -le 0 ] 2>/dev/null; then
        log "FUZZ_MINUTES=0: фаззинг не запускается"
        return 0
    fi
    log "фаззинг ${minutes} мин (Ctrl+C остановит менеджер и выйдет)"
    end=$(( $(date +%s) + minutes * 60 ))
    while :; do
        now=$(date +%s)
        [ "$now" -ge "$end" ] && break
        left=$(( (end - now) / 60 ))
        log "осталось ~${left} мин"
        sleep 60
        if ! manager_alive; then
            warn "syz-manager завершился во время фаззинга"
            return 0
        fi
    done
    success "фаззинг завершён"
}

collect_snapshot() {
    prepare_env
    if manager_alive; then
        COVER_TIMEOUT="${COVER_TIMEOUT:-300}" bash "$ROOT/08_collect_report.sh"
    else
        warn "менеджер не работает — снимок /cover пропущен"
        bash "$ROOT/08_collect_report.sh" || true
    fi
}

finalize_run_env() {
    [ -f "$WORK/run.env" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0
    python3 - "$WORK/run.env" <<'PY' || true
import sys
from datetime import datetime, timezone
path = sys.argv[1]
finished = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
lines, start, seen_f, seen_d = [], None, False, False
for line in open(path, encoding="utf-8"):
    line = line.rstrip("\n")
    if line.startswith("START_EPOCH="):
        try:
            start = int(line.split("=", 1)[1])
        except ValueError:
            start = None
    if line.startswith("FINISHED_AT="):
        line = "FINISHED_AT=" + finished
        seen_f = True
    elif line.startswith("DURATION_SEC="):
        if start:
            line = "DURATION_SEC=%d" % (int(datetime.now(timezone.utc).timestamp()) - start)
        seen_d = True
    lines.append(line)
if not seen_f:
    lines.append("FINISHED_AT=" + finished)
if not seen_d and start:
    lines.append("DURATION_SEC=%d" % (int(datetime.now(timezone.utc).timestamp()) - start))
open(path, "w", encoding="utf-8").write("\n".join(lines) + "\n")
PY
}

stop_manager() {
    local pid i
    if [ -f "$WORK/manager.pid" ]; then
        pid=$(cat "$WORK/manager.pid" 2>/dev/null || true)
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            log "останавливаю syz-manager (pid $pid, SIGINT)"
            kill -INT "$pid" 2>/dev/null || true
            for i in $(seq 1 120); do
                kill -0 "$pid" 2>/dev/null || break
                sleep 1
            done
            if kill -0 "$pid" 2>/dev/null; then
                warn "не завершился за 120 с, SIGTERM"
                kill -TERM "$pid" 2>/dev/null || true
                sleep 5
                kill -KILL "$pid" 2>/dev/null || true
            fi
        else
            log "процесс $pid уже не работает"
        fi
        rm -f "$WORK/manager.pid"
    else
        log "pid-файла нет: менеджер не запущен этим скриптом"
    fi
    finalize_run_env
    success "менеджер остановлен"
}

collect_final() {
    prepare_env
    COVER_TIMEOUT="${COVER_TIMEOUT:-10}" bash "$ROOT/08_collect_report.sh" || warn "08 завершился с ошибкой"
    local run_id=""
    [ -f "$WORK/run.env" ] && run_id=$(sed -n 's/^RUN_ID=//p' "$WORK/run.env" | head -n 1)
    bash "$ROOT/09_analyze.sh" ${run_id:+"$run_id"} || warn "09 завершился с ошибкой"
}

chown_results() {
    [ "$TARGET_USER" = "root" ] && return 0
    chown "$TARGET_USER" "$ROOT/results_raboty.md" 2>/dev/null || true
    chown -R "$TARGET_USER" "$RESULTS" 2>/dev/null || true
    chown -R "$TARGET_USER" "$ASTRA_DIR" 2>/dev/null || true
    chown "$TARGET_USER" "$WORK/run.env" 2>/dev/null || true
}

generate_report() {
    prepare_env
    python3 "$ROOT/tools/make_results_raboty.py" \
        --results-dir "$RESULTS" \
        --out "$ROOT/results_raboty.md" \
        --host-env "$HOSTENV" \
        --phases "$PHASES" \
        || die "не удалось сформировать results_raboty.md"
    local lines
    lines=$(wc -l < "$ROOT/results_raboty.md" | tr -d ' ')
    success "отчёт: $ROOT/results_raboty.md ($lines строк)"
    chown_results
}

# --- запуск фаз с журналом -------------------------------------------
run_phase() {
    local name="$1"; shift
    local log="$PHASE_LOG_DIR/$name.log" t0 t1 rc status
    mkdir -p "$PHASE_LOG_DIR"
    t0=$(date +%s)
    printf '\n\033[1;36m==== [%s] %s\033[0m\n' "$name" "$*"
    set +e
    ( prepare_env; "$@" ) 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    set -e
    t1=$(date +%s)
    if [ "$rc" -eq 0 ]; then status=OK; else status=FAIL; fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$status" "$((t1 - t0))" "$rc" "$log" >> "$PHASES"
    [ "$rc" -eq 0 ] || warn "этап '$name' завершился с кодом $rc (журнал: $log)"
    return "$rc"
}

# --- статус -----------------------------------------------------------
phase_status() {
    local pid="" state="остановлен" uptime="" crashes=0
    if [ -f "$WORK/manager.pid" ]; then
        pid=$(cat "$WORK/manager.pid" 2>/dev/null || true)
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            state="работает (pid $pid)"
            uptime=$(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ' || true)
        else
            rm -f "$WORK/manager.pid"
        fi
    fi
    printf '\n  Менеджер: %s' "$state"
    [ -n "$uptime" ] && printf '  uptime: %s' "$uptime"
    printf '\n'
    if [ -f "$WORK/run.env" ]; then
        printf '  run id: %s (старт %s)\n' \
            "$(sed -n 's/^RUN_ID=//p' "$WORK/run.env" | head -n 1)" \
            "$(sed -n 's/^STARTED_AT=//p' "$WORK/run.env" | head -n 1)"
    fi
    if [ -f "$MANAGER_LOG" ]; then
        local last
        last=$(grep -E "executed [0-9]+, cover [0-9]+" "$MANAGER_LOG" | tail -n 1 || true)
        [ -n "$last" ] && printf '  счётчики: %s\n' "$last"
    fi
    if [ -f "$MANAGER_WORKDIR/corpus.db" ]; then
        printf '  корпус: %s (%s)\n' "$MANAGER_WORKDIR/corpus.db" "$(du -h "$MANAGER_WORKDIR/corpus.db" | cut -f1)"
    fi
    if [ -d "$MANAGER_WORKDIR/crashes" ]; then
        crashes=$(find "$MANAGER_WORKDIR/crashes" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')
    fi
    printf '  падений: %s\n' "$crashes"
    if command -v curl >/dev/null 2>&1 && curl -sf --max-time 2 "http://127.0.0.1:56741/stats" >/dev/null 2>&1; then
        printf '  дашборд: http://127.0.0.1:56741 (отвечает)\n'
    else
        printf '  дашборд: http://127.0.0.1:56741 (не отвечает)\n'
    fi
    printf '  журнал:  %s\n' "$MANAGER_LOG"
    if [ -f "$ROOT/results_raboty.md" ]; then
        printf '  отчёт:   %s (%s строк)\n' "$ROOT/results_raboty.md" "$(wc -l < "$ROOT/results_raboty.md" | tr -d ' ')"
    fi
    if [ -f "$PHASES" ]; then
        printf '\n  Этапы:\n'
        while IFS=$'\t' read -r name status sec rc log; do
            [ -n "${name:-}" ] || continue
            printf '    %-12s %-4s %6s с  rc=%s\n' "$name" "$status" "$sec" "$rc"
        done < "$PHASES"
    fi
}

show_params() {
    printf '\n  Astra Linux: %s (%s)\n' "$( ( . /etc/os-release; echo "${PRETTY_NAME:-unknown}" ) )" "$(uname -r)"
    printf '  Платформа: %s/%s, RAM %s ГиБ, CPU %s, диск %s ГиБ свободно\n' \
        "$HOST_OS" "$HOST_ARCH" "$MEM_GB" "$NCPU" "$DISK_FREE_GB"
    printf '  KVM: %s\n' "$KVM_STATE"
    printf '  Сборка: JOBS=%s, CC=%s, swap=%s ГиБ\n' "$JOBS" "$CC_BIN" "$SWAP_GB"
    printf '  Версии: Linux %s, QEMU %s, Go %s, meson %s\n' \
        "$LINUX_VERSION" "$QEMU_VERSION" "$GO_VERSION" "$MESON_VERSION"
    printf '  Фаззинг: VMCOUNT=%s VMCPU=%s VMMEM=%sМиБ PROCS=%s REPRODUCE=%s\n' \
        "$VMCOUNT" "$VMCPU" "$VMMEM" "$PROCS" "$REPRODUCE"
    printf '  FUZZ_MINUTES=%s, EVIL=%s, MSIX=%s, GOMEMLIMIT=%s\n' \
        "$FUZZ_MINUTES" "$EVIL" "$MSIX" "$GOMEMLIMIT"
    printf '  Отчёт: %s/results_raboty.md (250 строк)\n' "$ROOT"
}

# --- команды ----------------------------------------------------------
cmd_all() {
    preflight_hard
    : > "$PHASES"
    write_host_env
    local failed=0
    run_phase deps astra_deps || failed=1
    if [ "$failed" -eq 0 ]; then run_phase fetch phase_fetch || failed=1; fi
    if [ "$failed" -eq 0 ]; then run_phase kernel phase_kernel || failed=1; fi
    if [ "$failed" -eq 0 ]; then run_phase qemu phase_qemu || failed=1; fi
    if [ "$failed" -eq 0 ]; then run_phase image phase_image || failed=1; fi
    if [ "$failed" -eq 0 ]; then run_phase syzkaller phase_syzkaller || failed=1; fi
    if [ "$failed" -eq 0 ]; then run_phase corpus phase_corpus || failed=1; fi
    if [ "$failed" -eq 0 ]; then run_phase run phase_start_manager || failed=1; fi
    if [ "$failed" -eq 0 ]; then
        run_phase fuzz fuzz_wait || true
        run_phase snapshot collect_snapshot || true
        run_phase stop stop_manager || true
        run_phase collect collect_final || true
        run_phase report generate_report || failed=1
    else
        warn "сборка/запуск не завершены — формирую отчёт по имеющимся данным"
        run_phase stop stop_manager || true
        run_phase report generate_report || failed=1
    fi
    phase_status
    if [ "$failed" -ne 0 ]; then
        die "полный цикл завершён с ошибками (см. $PHASES)"
    fi
    success "полный цикл завершён"
}

cmd_report() {
    prepare_env
    mkdir -p "$PHASE_LOG_DIR"
    if manager_alive; then
        run_phase snapshot collect_snapshot || true
    fi
    run_phase collect collect_final || true
    run_phase report generate_report || true
    phase_status
}

cmd_results() {
    generate_report
}

cmd_status() {
    phase_status
}

cmd_params() {
    preflight_soft
    write_host_env
    show_params
}

cmd_cleanup() {
    stop_manager || true
    if swap_active; then
        log "выключаю swap: $SWAPFILE"
        swapoff "$SWAPFILE" 2>/dev/null || warn "swapoff не удался"
    fi
    rm -f "$SWAPFILE"
    success "cleanup завершён"
}

on_interrupt() {
    warn "прервано пользователем"
    stop_manager || true
    exit 130
}

case "$CMD" in
    all)       trap on_interrupt INT TERM; cmd_all ;;
    deps)      preflight_hard; write_host_env; run_phase deps astra_deps ;;
    fetch)     preflight_hard; run_phase fetch phase_fetch ;;
    kernel)    preflight_hard; run_phase kernel phase_kernel ;;
    qemu)      preflight_hard; run_phase qemu phase_qemu ;;
    image)     preflight_hard; run_phase image phase_image ;;
    syzkaller) preflight_hard; run_phase syzkaller phase_syzkaller ;;
    corpus)    preflight_hard; run_phase corpus phase_corpus ;;
    run)       preflight_hard; run_phase run phase_start_manager; phase_status ;;
    stop)      stop_manager; phase_status ;;
    status)    cmd_status ;;
    report)    preflight_soft; cmd_report ;;
    results)   cmd_results ;;
    params)    cmd_params ;;
    cleanup)   cmd_cleanup ;;
esac
