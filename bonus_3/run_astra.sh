#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# run_astra.sh - единая точка входа для развёртывания и запуска
# комплекса entropymon на Astra Linux.
#
#   sudo ./run_astra.sh all        # проверка, сборка, тесты, эксперименты, review.md
#   sudo ./run_astra.sh check      # только диагностика окружения
#   sudo ./run_astra.sh deps       # установить заголовки ядра и базовые пакеты
#   sudo ./run_astra.sh build      # собрать модуль и утилиты
#   sudo ./run_astra.sh selftest   # загрузить модуль и проверить обнаружение
#   sudo ./run_astra.sh experiments
#   sudo ./run_astra.sh analyze
#   sudo ./run_astra.sh review
#   sudo ./run_astra.sh clean      # выгрузить модуль и удалить артефакты сборки
#
# Переменные окружения:
#   FAST=1          быстрый режим (2 файла по 5 с вместо 10 по 60 с)
#   FILES=10        число файлов в официальном прогоне
#   INTERVAL=60     интервал шифрования, секунд
#   SWEEP_SAMPLES=20  файлов на каждую комбинацию блок/шаблон
#   KEEP_MODULE=1   не выгружать модуль после завершения

set -u

ROOT=$(cd "$(dirname "$0")" && pwd)
RUNS_DIR="$ROOT/results/runs"
KEEP_MODULE=${KEEP_MODULE:-0}
MODULE_OWNED=0
FAST=${FAST:-0}
FILES=${FILES:-10}
INTERVAL=${INTERVAL:-60}
SWEEP_SAMPLES=${SWEEP_SAMPLES:-20}

if [ "$FAST" = "1" ]; then
	FILES=2
	INTERVAL=5
	SWEEP_SAMPLES=5
fi

if [ "$(id -u)" -ne 0 ]; then
	if [ -n "${RUN_DIR:-}" ]; then
		exec sudo -E env FAST="$FAST" FILES="$FILES" INTERVAL="$INTERVAL" \
			SWEEP_SAMPLES="$SWEEP_SAMPLES" KEEP_MODULE="$KEEP_MODULE" \
			RUN_DIR="$RUN_DIR" bash "$ROOT/run_astra.sh" "$@"
	fi
	exec sudo -E env FAST="$FAST" FILES="$FILES" INTERVAL="$INTERVAL" \
		SWEEP_SAMPLES="$SWEEP_SAMPLES" KEEP_MODULE="$KEEP_MODULE" \
		bash "$ROOT/run_astra.sh" "$@"
fi

log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '[%s] ПРЕДУПРЕЖДЕНИЕ: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { printf '[%s] ОШИБКА: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }

NEW_RUN=1
if [ -n "${RUN_DIR:-}" ] && [ -d "$RUN_DIR" ]; then
	NEW_RUN=0
else
	RUN_DIR="$RUNS_DIR/$(date +%Y%m%d-%H%M%S)"
fi
PHASES="$RUN_DIR/phases.tsv"
ENVFILE="$RUN_DIR/env.txt"

record_phase() {
	printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >> "$PHASES"
}

run_phase() {
	local name="$1"
	local t0 t1 st
	shift
	t0=$(date +%s)
	if "$@"; then st=OK; else st=FAIL; fi
	t1=$(date +%s)
	record_phase "$name" "$st" "$((t1 - t0))" ""
	[ "$st" = "OK" ]
}

prepare_run() {
	if [ "$NEW_RUN" = "1" ]; then
		mkdir -p "$RUN_DIR" || die "не удалось создать $RUN_DIR"
		: > "$PHASES"
	else
		touch "$PHASES"
	fi
	mkdir -p "$RUN_DIR/scenarios"
	{
		printf 'date=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
		printf 'os=%s\n' "$( (. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}") || echo unknown)"
		printf 'astra=%s\n' "$(cat /etc/astra_version 2>/dev/null || echo none)"
		printf 'kernel=%s\n' "$(uname -r)"
		printf 'arch=%s\n' "$(uname -m)"
		printf 'cpu=%s\n' "$(LC_ALL=C lscpu 2>/dev/null | awk -F: '/^Model name/{sub(/^ +/,"",$2); print $2; exit}')"
		printf 'vcpu=%s\n' "$(nproc 2>/dev/null || echo '?')"
		printf 'ram=%s\n' "$(LC_ALL=C free -h 2>/dev/null | awk '/^Mem:/{print $2; exit}')"
		printf 'disk_free=%s\n' "$(LC_ALL=C df -h / 2>/dev/null | awk 'NR==2{print $4}')"
		printf 'gcc=%s\n' "$(gcc --version 2>/dev/null | head -1)"
		printf 'python=%s\n' "$(python3 --version 2>/dev/null | head -1)"
		printf 'headers=%s\n' "$( [ -e "/lib/modules/$(uname -r)/build/Makefile" ] && echo yes || echo no )"
		printf 'kprobes=%s\n' "$(grep -q '^CONFIG_KPROBES=y' "/boot/config-$(uname -r)" 2>/dev/null && echo yes || echo no)"
		printf 'module_sig_force=%s\n' "$(grep -q '^CONFIG_MODULE_SIG_FORCE=y' "/boot/config-$(uname -r)" 2>/dev/null && echo yes || echo no)"
		printf 'lockdown=%s\n' "$(cat /sys/kernel/security/lockdown 2>/dev/null || echo none)"
		printf 'files=%s\n' "$FILES"
		printf 'interval=%s\n' "$INTERVAL"
		printf 'fast=%s\n' "$FAST"
	} > "$ENVFILE"
}

kernel_build_dir() {
	local kdir="/lib/modules/$(uname -r)/build"
	local d
	if [ -e "$kdir/Makefile" ]; then
		echo "$kdir"
		return 0
	fi
	for d in "/usr/src/linux-headers-$(uname -r)" /usr/src/linux-headers-*; do
		case "$d" in
			*-common|*-all) continue ;;
		esac
		if [ -e "$d/Makefile" ] && [ -d "$d/arch" ]; then
			echo "$d"
			return 0
		fi
	done
	return 1
}

ensure_device() {
	local dev major minor
	if [ -e /dev/entropymon ]; then
		return 0
	fi
	dev=$(cat /sys/class/misc/entropymon/dev 2>/dev/null || true)
	[ -n "$dev" ] || return 1
	major=${dev%:*}
	minor=${dev#*:}
	mknod /dev/entropymon c "$major" "$minor" 2>/dev/null || true
	chmod 600 /dev/entropymon 2>/dev/null || true
	[ -e /dev/entropymon ]
}

unload_module() {
	rmmod entropymon 2>/dev/null || true
}

check_env() {
	log "ОС: $( (. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME") || echo unknown )"
	log "Ядро: $(uname -r), архитектура: $(uname -m)"
	log "CPU: $(nproc) vCPU, RAM: $(free -h | awk '/^Mem:/{print $2}'), диск: $(df -h / | awk 'NR==2{print $4}') свободно"
	log "Компилятор: $(gcc --version 2>/dev/null | head -1)"
	if [ -e "/lib/modules/$(uname -r)/build/Makefile" ]; then
		log "Заголовки ядра: есть"
	else
		warn "Нет /lib/modules/$(uname -r)/build — установите linux-headers"
	fi
	if grep -q '^CONFIG_KPROBES=y' "/boot/config-$(uname -r)" 2>/dev/null; then
		log "CONFIG_KPROBES: да"
	else
		warn "CONFIG_KPROBES не найден в /boot/config-$(uname -r)"
	fi
	if grep -q '^CONFIG_MODULE_SIG_FORCE=y' "/boot/config-$(uname -r)" 2>/dev/null; then
		warn "CONFIG_MODULE_SIG_FORCE=y: модуль должен быть подписан"
	fi
	[ -r /sys/kernel/security/lockdown ] && log "Lockdown: $(cat /sys/kernel/security/lockdown)"
	if [ -r /proc/kallsyms ]; then
		vfs_count=$(grep -cw vfs_write /proc/kallsyms 2>/dev/null) || vfs_count="?"
		log "vfs_write в kallsyms: ${vfs_count:-?}"
	fi
	return 0
}

apt_install() {
	LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get install -y \
		--no-install-recommends "$@" >/tmp/entropymon-apt.log 2>&1
}

deps() {
	local missing=()
	local p
	for p in gcc make python3 gzip tar kmod; do
		command -v "$p" >/dev/null 2>&1 || missing+=("$p")
	done

	if ! kernel_build_dir >/dev/null; then
		log "Устанавливаю заголовки ядра..."
		LC_ALL=C apt-get update >/tmp/entropymon-apt-update.log 2>&1 || \
			warn "apt-get update завершился с ошибкой (см. /tmp/entropymon-apt-update.log)"
		apt_install "linux-headers-$(uname -r)" || \
			apt_install linux-headers-generic || \
			apt_install linux-headers-amd64 || {
				warn "не удалось установить заголовки ядра"
				tail -n 15 /tmp/entropymon-apt.log >&2 || true
			}
	fi

	if [ "${#missing[@]}" -gt 0 ]; then
		log "Устанавливаю пакеты: ${missing[*]}"
		LC_ALL=C apt-get update >/tmp/entropymon-apt-update.log 2>&1 || true
		apt_install build-essential python3 gzip tar kmod || \
			warn "не удалось установить некоторые пакеты"
	fi

	kernel_build_dir >/dev/null || {
		warn "заголовки ядра недоступны: установите linux-headers или соберите модуль вручную"
		return 1
	}
	command -v gcc >/dev/null || { warn "нет gcc"; return 1; }
	command -v make >/dev/null || { warn "нет make"; return 1; }
	log "Зависимости готовы"
}

build() {
	local kdir
	kdir=$(kernel_build_dir) || { warn "не найдены заголовки ядра"; return 1; }
	log "Сборка модуля с KDIR=$kdir"
	[ -e "$ROOT/kernel/Makefile" ] || { warn "нет kernel/Makefile"; return 1; }
	make -C "$ROOT" KDIR="$kdir" clean >/dev/null 2>&1 || true
	if ! make -C "$ROOT" KDIR="$kdir"; then
		warn "сборка не удалась"
		return 1
	fi
	[ -e "$ROOT/kernel/entropymon.ko" ] || { warn "нет entropymon.ko"; return 1; }
	[ -x "$ROOT/user/fsentropyd" ] || { warn "нет fsentropyd"; return 1; }
	[ -x "$ROOT/tools/encrypt_seq" ] || { warn "нет encrypt_seq"; return 1; }
	log "Сборка готова"
}

selftest() {
	local d="$RUN_DIR/selftest"
	local dp i ok=0

	unload_module
	MODULE_OWNED=1
	if ! insmod "$ROOT/kernel/entropymon.ko"; then
		dmesg | tail -n 20 >&2 || true
		warn "insmod не удался"
		return 1
	fi
	ensure_device || { warn "нет /dev/entropymon"; return 1; }

	rm -rf "$d"
	mkdir -p "$d"
	yes 'Тестовый текст для проверки энтропии. The quick brown fox.' | head -c 16384 > "$d/a.txt"

	"$ROOT/user/fsentropyd" --dir "$d" --threshold 7.0 --delta 1.0 \
		--log "$d/events.csv" --duration 8 --quiet >"$d/daemon.out" 2>&1 &
	dp=$!
	for i in $(seq 1 100); do
		grep -q 'мониторинг запущен' "$d/daemon.out" 2>/dev/null && break
		sleep 0.1
	done
	"$ROOT/tools/bench_write" --file "$d/a.txt" --pattern random \
		--block 4096 --count 1 --size 16384 >/dev/null 2>&1
	wait "$dp" 2>/dev/null || true

	if [ -s "$d/events.csv" ] && [ "$(wc -l < "$d/events.csv")" -gt 1 ]; then
		ok=1
	fi
	if [ "$ok" = "1" ]; then
		log "Самопроверка: событие обнаружено"
		return 0
	fi
	warn "Самопроверка: событие не обнаружено, см. $d"
	cat "$d/daemon.out" >&2 || true
	return 1
}

experiments() {
	log "Эксперименты: $RUN_DIR"
	ROOT="$ROOT" RUN_DIR="$RUN_DIR" PHASES="$PHASES" \
	FILES="$FILES" INTERVAL="$INTERVAL" SWEEP_SAMPLES="$SWEEP_SAMPLES" \
	FAST="$FAST" \
		bash "$ROOT/experiments/scenarios.sh"
}

analyze() {
	python3 "$ROOT/analyzer/analyze.py" --run "$RUN_DIR" || warn "анализатор вернул ошибку"
	[ -s "$RUN_DIR/metrics.json" ] || warn "нет metrics.json"
	return 0
}

review() {
	python3 "$ROOT/analyzer/make_review.py" --run "$RUN_DIR" \
		--out "$ROOT/review.md" || warn "генератор review.md вернул ошибку"
	[ -s "$ROOT/review.md" ] || die "review.md не создан"
	log "Результаты: $ROOT/review.md ($(wc -l < "$ROOT/review.md") строк)"
}

cleanup() {
	local pidfile pid i
	for pidfile in "$RUN_DIR"/scenarios/*/daemon.pid; do
		[ -f "$pidfile" ] || continue
		pid=$(cat "$pidfile" 2>/dev/null)
		[ -n "$pid" ] || continue
		kill -TERM "$pid" 2>/dev/null || true
		for i in $(seq 1 40); do
			kill -0 "$pid" 2>/dev/null || break
			sleep 0.05
		done
		kill -KILL "$pid" 2>/dev/null || true
	done
	if [ "$KEEP_MODULE" != "1" ] && [ "$MODULE_OWNED" = "1" ]; then
		unload_module
	fi
}

clean_all() {
	cleanup
	make -C "$ROOT" clean >/dev/null 2>&1 || true
	rm -f /dev/entropymon 2>/dev/null || true
	log "Очистка завершена"
}

usage() {
	sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
}

trap cleanup EXIT

CMD=${1:-all}

case "$CMD" in
	check)
		prepare_run
		check_env
		;;
	deps)
		prepare_run
		run_phase deps deps || exit 1
		;;
	build)
		prepare_run
		run_phase build build || exit 1
		;;
	selftest)
		prepare_run
		run_phase selftest selftest || exit 1
		;;
	experiments)
		prepare_run
		run_phase experiments experiments || true
		;;
	analyze)
		prepare_run
		analyze
		;;
	review)
		prepare_run
		review
		;;
	clean)
		prepare_run
		clean_all
		;;
	all)
		prepare_run
		check_env
		run_phase deps deps || true
		if ! run_phase build build; then
			analyze
			review
			exit 1
		fi
		run_phase selftest selftest || warn "самопроверка не прошла"
		run_phase experiments experiments || warn "часть экспериментов не прошла"
		analyze
		review
		log "Готово. Итоговый файл: $ROOT/review.md"
		;;
	*)
		usage
		exit 1
		;;
esac
