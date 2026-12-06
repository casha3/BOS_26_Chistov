#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Сценарии экспериментов из ТЗ. Запускается из run_astra.sh.
# Переменные: ROOT, RUN_DIR, PHASES, FILES, INTERVAL, SWEEP_SAMPLES, FAST.

set -u

: "${ROOT:?ROOT не задан}"
: "${RUN_DIR:?RUN_DIR не задан}"
: "${PHASES:=$RUN_DIR/phases.tsv}"

SC="$RUN_DIR/scenarios"
FSD="$ROOT/user/fsentropyd"
BENCH="$ROOT/tools/bench_write"
ENC="$ROOT/tools/encrypt_seq"
OVERHEAD_COUNT=${OVERHEAD_COUNT:-300000}
if [ "${FAST:-0}" = "1" ]; then
	OVERHEAD_COUNT=5000
fi

mkdir -p "$SC"

log() { printf '[scenarios] %s\n' "$*"; }

record() {
	printf 'scenario:%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >> "$PHASES"
}

mk_text() {
	local path="$1" size="$2"
	yes 'Строка текста для эксперимента. The quick brown fox jumps over the lazy dog. 0123456789.' \
		| head -c "$size" > "$path"
}

wait_ready() {
	local pid="$1" out="$2" i
	for i in $(seq 1 200); do
		if grep -q 'мониторинг запущен' "$out" 2>/dev/null; then
			return 0
		fi
		if ! kill -0 "$pid" 2>/dev/null; then
			return 1
		fi
		sleep 0.1
	done
	return 1
}

start_daemon() {
	local name="$1" dir="$2"
	shift 2
	local sd="$SC/$name"

	mkdir -p "$sd"
	"$FSD" --dir "$dir" --log "$sd/events.csv" --clear "$@" \
		>"$sd/daemon.out" 2>&1 &
	echo $! > "$sd/daemon.pid"
	if ! wait_ready "$(cat "$sd/daemon.pid")" "$sd/daemon.out"; then
		log "демон $name не запустился"
		sed -n '1,20p' "$sd/daemon.out" >&2 || true
		return 1
	fi
	return 0
}

stop_daemon() {
	local name="$1"
	local sd="$SC/$name"
	local pid i

	[ -f "$sd/daemon.pid" ] || return 0
	pid=$(cat "$sd/daemon.pid" 2>/dev/null)
	[ -n "$pid" ] || return 0
	kill -TERM "$pid" 2>/dev/null || true
	for i in $(seq 1 100); do
		kill -0 "$pid" 2>/dev/null || break
		sleep 0.05
	done
	kill -KILL "$pid" 2>/dev/null || true
	wait "$pid" 2>/dev/null || true
	rm -f "$sd/daemon.pid"
	return 0
}

sc_text() {
	local sd="$SC/text" w="$sd/watch" i f

	mkdir -p "$w"
	for i in $(seq 1 30); do
		mk_text "$w/text_$i.txt" 8192
	done

	start_daemon text "$w" --threshold 7.50 --delta 1.50 --block 4096 \
		--duration 300 || return 1

	for i in $(seq 1 120); do
		f=$((i % 30 + 1))
		printf 'правка номер %d: обычный текст, энтропия остаётся низкой\n' "$i" \
			>> "$w/text_$f.txt"
	done
	for i in $(seq 31 40); do
		printf 'новый текстовый файл %d\n' "$i" > "$w/new_$i.txt"
	done

	stop_daemon text
	printf 'kind=text\nfiles=40\n' > "$sd/info.env"
	return 0
}

sc_copy() {
	local sd="$SC/copy" w="$sd/watch" i

	mkdir -p "$w"
	for i in $(seq 1 40); do
		mk_text "$w/src_$i.txt" 8192
	done

	start_daemon copy "$w" --threshold 7.50 --delta 1.50 --block 4096 \
		--duration 300 || return 1

	for i in $(seq 1 40); do
		cat "$w/src_$i.txt" > "$w/copy_$i.txt" || true
	done

	stop_daemon copy
	printf 'kind=copy\nfiles=80\n' > "$sd/info.env"
	return 0
}

sc_archive() {
	local sd="$SC/archive" w="$sd/watch" i

	mkdir -p "$w"
	for i in $(seq 1 20); do
		mk_text "$w/text_$i.txt" 16384
	done

	start_daemon archive "$w" --threshold 7.50 --delta 1.50 --block 4096 \
		--duration 300 || return 1

	( cd "$w" && tar -czf archive.tar.gz text_*.txt ) || true
	gzip -c "$w/text_1.txt" > "$w/text_1.gz" || true
	( cd "$w" && tar -cf archive.tar text_*.txt ) || true

	sleep 0.5
	stop_daemon archive
	printf 'kind=archive\nfiles=22\n' > "$sd/info.env"
	return 0
}

sc_official() {
	local sd="$SC/official" w="$sd/watch"
	local dur

	mkdir -p "$w"
	"$ENC" --dir "$w" --files "$FILES" --size 65536 --prepare-only --quiet || return 1

	dur=$((FILES * INTERVAL + 120))
	start_daemon official "$w" --threshold 7.50 --delta 1.50 --block 4096 \
		--duration "$dur" || return 1

	"$ENC" --dir "$w" --files "$FILES" --interval "$INTERVAL" --size 65536 \
		--log "$sd/encrypt.csv" --quiet || true

	stop_daemon official
	printf 'kind=official\nfiles=%s\ninterval=%s\n' "$FILES" "$INTERVAL" \
		> "$sd/info.env"
	return 0
}

sc_parallel() {
	local sd="$SC/parallel" w="$sd/watch"
	local n=8

	mkdir -p "$w"
	"$ENC" --dir "$w" --files "$n" --size 65536 --prepare-only --quiet || return 1

	start_daemon parallel "$w" --threshold 7.50 --delta 1.50 --block 4096 \
		--duration 120 || return 1

	"$ENC" --dir "$w" --files "$n" --workers 4 --interval 2 --size 65536 \
		--log "$sd/encrypt.csv" --quiet || true

	stop_daemon parallel
	printf 'kind=parallel\nfiles=%s\nworkers=4\n' "$n" > "$sd/info.env"
	return 0
}

sc_sweep() {
	local block pattern i name sd w size
	local blocks="256 512 1024 2048 4096 8192 16384"

	for block in $blocks; do
		name="sweep_$block"
		sd="$SC/$name"
		w="$sd/watch"
		mkdir -p "$w"
		size=$((block * 4))
		[ "$size" -lt 8192 ] && size=8192
		[ "$size" -gt 131072 ] && size=131072

		for pattern in text random; do
			for i in $(seq 1 "$SWEEP_SAMPLES"); do
				mk_text "$w/blk${block}_${pattern}_${i}.bin" "$size"
			done
		done

		start_daemon "$name" "$w" --threshold 7.00 --delta 1.50 \
			--block "$block" --log-all --duration 120 || {
			stop_daemon "$name"
			continue
		}

		for pattern in text random; do
			for i in $(seq 1 "$SWEEP_SAMPLES"); do
				"$BENCH" --file "$w/blk${block}_${pattern}_${i}.bin" \
					--pattern "$pattern" --block "$block" \
					--count 1 --no-init >/dev/null 2>&1 || true
			done
		done

		stop_daemon "$name"
		printf 'block=%s\nsamples=%s\n' "$block" "$SWEEP_SAMPLES" \
			> "$sd/info.env"
	done
	return 0
}

sc_overhead() {
	local sd_none="$SC/overhead_none" sd_on="$SC/overhead_on"
	local w="$sd_on/watch"
	local f="$w/bench.bin"

	mkdir -p "$sd_none" "$w"

	# подготовка файла (вне замера)
	"$BENCH" --file "$f" --pattern text --block 4096 --count 10 \
		--log /dev/null >/dev/null 2>&1 || return 1

	# без активного мониторинга (модуль загружен, но STOP)
	"$BENCH" --file "$f" --pattern text --block 4096 --count "$OVERHEAD_COUNT" \
		--no-init --log "$sd_none/bench.csv" >/dev/null || return 1
	printf 'kind=overhead_none\ncount=%s\n' "$OVERHEAD_COUNT" \
		> "$sd_none/info.env"

	start_daemon overhead_on "$w" --threshold 7.50 --delta 1.50 \
		--block 4096 --duration 600 --quiet || return 1

	"$BENCH" --file "$f" --pattern text --block 4096 --count "$OVERHEAD_COUNT" \
		--no-init --log "$sd_on/bench.csv" >/dev/null || {
		stop_daemon overhead_on
		return 1
	}

	stop_daemon overhead_on
	printf 'kind=overhead_on\ncount=%s\n' "$OVERHEAD_COUNT" \
		> "$sd_on/info.env"
	return 0
}

run_one() {
	local name="$1" fn="$2" t0 t1 st
	t0=$(date +%s)
	if "$fn"; then st=OK; else st=FAIL; fi
	t1=$(date +%s)
	record "$name" "$st" "$((t1 - t0))" ""
	log "$name: $st ($((t1 - t0)) с)"
}

if [ ! -e /dev/entropymon ]; then
	log "/dev/entropymon отсутствует: сначала загрузите модуль"
	exit 1
fi

run_one text sc_text
run_one copy sc_copy
run_one archive sc_archive
run_one official sc_official
run_one parallel sc_parallel
run_one sweep sc_sweep
run_one overhead sc_overhead

log "сценарии завершены"
exit 0
