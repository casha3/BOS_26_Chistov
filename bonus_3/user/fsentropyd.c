// SPDX-License-Identifier: GPL-2.0
/*
 * fsentropyd - пользовательская утилита мониторинга энтропии записей.
 *
 * Выбирает каталог (рекурсивно), задаёт пороги, запускает/останавливает
 * мониторинг, показывает события в реальном времени и пишет CSV-журнал.
 */

#define _GNU_SOURCE

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <fcntl.h>
#include <getopt.h>
#include <signal.h>
#include <poll.h>
#include <time.h>
#include <ftw.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/inotify.h>
#include <limits.h>
#include <locale.h>

#include "entropymon.h"

#define DEV_PATH "/dev/entropymon"

static volatile sig_atomic_t stop_flag;

static int dev_fd = -1;
static int ino_fd = -1;
static int log_all;
static int quiet;
static FILE *log_fp;
static unsigned long scanned_files;
static unsigned long scan_errors;
static unsigned long events_total;
static unsigned long alerts_total;
static uint64_t started_ms;

struct watch_entry {
	int wd;
	char path[PATH_MAX];
};

static struct watch_entry *watches;
static size_t watches_nr;
static size_t watches_cap;

static const char *watch_lookup(int wd)
{
	size_t i;

	for (i = 0; i < watches_nr; i++) {
		if (watches[i].wd == wd)
			return watches[i].path;
	}
	return NULL;
}

static void watch_remove(int wd)
{
	size_t i;

	for (i = 0; i < watches_nr; i++) {
		if (watches[i].wd == wd) {
			watches[i] = watches[--watches_nr];
			return;
		}
	}
}

static void on_signal(int sig)
{
	(void)sig;
	stop_flag = 1;
}

static uint64_t now_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static void die(const char *msg)
{
	fprintf(stderr, "fsentropyd: %s: %s\n", msg, strerror(errno));
	exit(1);
}

static void warnx(const char *msg)
{
	fprintf(stderr, "fsentropyd: %s: %s\n", msg, strerror(errno));
}

static int parse_hundredths(const char *s, unsigned int *out)
{
	char *end = NULL;
	double v;

	errno = 0;
	v = strtod(s, &end);
	if (errno || !end || *end != '\0' || v < 0.0 || v > 8.0)
		return -1;
	*out = (unsigned int)(v * 100.0 + 0.5);
	return 0;
}

static int add_baseline(const char *path)
{
	struct em_path p;

	if (strlen(path) >= sizeof(p.path)) {
		errno = ENAMETOOLONG;
		return -1;
	}
	memset(&p, 0, sizeof(p));
	strncpy(p.path, path, sizeof(p.path) - 1);
	return ioctl(dev_fd, EM_IOC_ADD_BASELINE, &p);
}

static int watch_dir(const char *path)
{
	int wd;
	size_t i;

	if (ino_fd < 0)
		return -1;
	wd = inotify_add_watch(ino_fd, path,
			       IN_CREATE | IN_MOVED_TO | IN_DELETE_SELF |
			       IN_MOVE_SELF | IN_ONLYDIR);
	if (wd < 0)
		return -1;

	for (i = 0; i < watches_nr; i++) {
		if (watches[i].wd == wd) {
			strncpy(watches[i].path, path, PATH_MAX - 1);
			watches[i].path[PATH_MAX - 1] = '\0';
			return wd;
		}
	}

	if (watches_nr == watches_cap) {
		size_t cap = watches_cap ? watches_cap * 2 : 64;
		struct watch_entry *p = realloc(watches, cap * sizeof(*p));

		if (!p)
			return wd;
		watches = p;
		watches_cap = cap;
	}
	watches[watches_nr].wd = wd;
	strncpy(watches[watches_nr].path, path, PATH_MAX - 1);
	watches[watches_nr].path[PATH_MAX - 1] = '\0';
	watches_nr++;
	return wd;
}

static int scan_cb(const char *path, const struct stat *st, int type,
		   struct FTW *ftw)
{
	(void)ftw;

	if (stop_flag)
		return 1;

	if (type == FTW_D || type == FTW_DP) {
		watch_dir(path);
	} else if (type == FTW_F && S_ISREG(st->st_mode)) {
		if (add_baseline(path) < 0) {
			if (errno != ENOENT && errno != EACCES)
				scan_errors++;
		} else {
			scanned_files++;
		}
	}
	return 0;
}

static void scan_tree(const char *dir)
{
	if (nftw(dir, scan_cb, 32, FTW_PHYS) < 0) {
		fprintf(stderr, "fsentropyd: обход %s: %s\n", dir,
			strerror(errno));
	}
}

static void csv_field(FILE *fp, const char *s)
{
	fputc('"', fp);
	for (; *s; s++) {
		if (*s == '"')
			fputc('"', fp);
		if (*s == '\n' || *s == '\r')
			continue;
		fputc(*s, fp);
	}
	fputc('"', fp);
}

static void format_ts(uint64_t ns, char *buf, size_t len)
{
	time_t sec = (time_t)(ns / 1000000000ULL);
	struct tm tm;

	localtime_r(&sec, &tm);
	strftime(buf, len, "%Y-%m-%d %H:%M:%S", &tm);
}

static void handle_event(const struct em_event *ev)
{
	char ts[64];
	char iso[40];
	int delta;
	const char *kind;

	format_ts(ev->ts_ns, ts, sizeof(ts));
	{
		time_t sec = (time_t)(ev->ts_ns / 1000000000ULL);
		struct tm tm;
		localtime_r(&sec, &tm);
		strftime(iso, sizeof(iso), "%Y-%m-%dT%H:%M:%S", &tm);
	}

	delta = (int)ev->h_after - (int)ev->h_before;
	kind = (ev->flags & EM_F_LOGGED) ? "LOG" : "ALERT";
	events_total++;
	if (!(ev->flags & EM_F_LOGGED))
		alerts_total++;

	if (!quiet) {
		printf("%s [%s] pid=%u tgid=%u uid=%u comm=%s "
		       "h=%.2f->%.2f d=%+.2f bytes=%llu file=%s%s\n",
		       ts, kind, ev->pid, ev->tgid, ev->uid, ev->comm,
		       ev->h_before / 100.0, ev->h_after / 100.0,
		       delta / 100.0, (unsigned long long)ev->bytes,
		       ev->path[0] ? ev->path : "<unknown>",
		       (ev->flags & EM_F_BASELINE_UNKNOWN) ? " [no-baseline]" : "");
		fflush(stdout);
	}

	if (log_fp) {
		fprintf(log_fp, "%llu,%s,%u,%u,%u,",
			(unsigned long long)ev->ts_ns, iso, ev->pid, ev->tgid,
			ev->uid);
		csv_field(log_fp, ev->comm);
		fputc(',', log_fp);
		csv_field(log_fp, ev->path);
		fprintf(log_fp, ",%.2f,%.2f,%.2f,%llu,%u\n",
			ev->h_before / 100.0, ev->h_after / 100.0,
			delta / 100.0, (unsigned long long)ev->bytes,
			ev->flags);
		fflush(log_fp);
	}
}

static void handle_inotify(void)
{
	char buf[8192] __attribute__((aligned(__alignof__(struct inotify_event))));
	ssize_t n;

	for (;;) {
		n = read(ino_fd, buf, sizeof(buf));
		if (n <= 0)
			break;

		for (char *p = buf; p < buf + n;) {
			struct inotify_event *iev = (struct inotify_event *)p;
			const char *dir;

			p += sizeof(*iev) + iev->len;

			if (iev->mask & IN_IGNORED) {
				watch_remove(iev->wd);
				continue;
			}
			if (!iev->len || !iev->name[0])
				continue;

			dir = watch_lookup(iev->wd);
			if (!dir)
				continue;

			char full[PATH_MAX];
			struct stat st;
			size_t dl = strlen(dir), nl = strlen(iev->name);

			if (dl + 1 + nl >= sizeof(full))
				continue;
			memcpy(full, dir, dl);
			full[dl] = '/';
			memcpy(full + dl + 1, iev->name, nl + 1);
			if (stat(full, &st) < 0)
				continue;

			if (S_ISDIR(st.st_mode)) {
				watch_dir(full);
				scan_tree(full);
			} else if (S_ISREG(st.st_mode)) {
				if (add_baseline(full) < 0 && errno != ENOENT &&
				    errno != EACCES) {
					fprintf(stderr,
						"fsentropyd: baseline %s: %s\n",
						full, strerror(errno));
				}
			}
		}
	}
}

static void set_u32(unsigned long cmd, unsigned int v, const char *what)
{
	if (ioctl(dev_fd, cmd, &v) < 0) {
		fprintf(stderr, "fsentropyd: %s=%u: %s\n", what, v,
			strerror(errno));
	}
}

static void usage(const char *prog)
{
	printf("Использование: %s --dir КАТАЛОГ [опции]\n\n", prog);
	printf("  --dir DIR          каталог для рекурсивного мониторинга (обязателен)\n");
	printf("  --threshold BITS   порог абсолютной энтропии, бит/байт (по умолчанию 7.50)\n");
	printf("  --delta BITS       минимальный рост энтропии, бит/байт (по умолчанию 1.50)\n");
	printf("  --block BYTES      размер анализируемого блока (по умолчанию 4096)\n");
	printf("  --log FILE         CSV-журнал событий\n");
	printf("  --duration SEC     остановиться через SEC секунд (0 = бесконечно)\n");
	printf("  --log-all          журналировать все проанализированные записи\n");
	printf("  --no-inotify       не отслеживать новые файлы\n");
	printf("  --clear            очистить таблицу inode перед запуском\n");
	printf("  --quiet            не печатать события в stdout\n");
	printf("  --stats            печатать статистику модуля при выходе (по умолчанию)\n");
	printf("  --version          версия\n");
	printf("  --help             эта справка\n");
	printf("\nОстановка: Ctrl-C или SIGTERM.\n");
}

int main(int argc, char **argv)
{
	const char *dir = NULL;
	const char *log_path = NULL;
	unsigned int threshold = 750, delta = 150, block = 4096;
	unsigned int duration = 0;
	int no_inotify = 0;
	int clear_state = 0;
	int opt;
	int long_index = 0;
	struct sigaction sa;

	static const struct option long_opts[] = {
		{ "dir", required_argument, NULL, 'd' },
		{ "threshold", required_argument, NULL, 't' },
		{ "delta", required_argument, NULL, 'D' },
		{ "block", required_argument, NULL, 'b' },
		{ "log", required_argument, NULL, 'l' },
		{ "duration", required_argument, NULL, 'T' },
		{ "log-all", no_argument, NULL, 'L' },
		{ "no-inotify", no_argument, NULL, 'I' },
		{ "clear", no_argument, NULL, 'C' },
		{ "quiet", no_argument, NULL, 'q' },
		{ "stats", no_argument, NULL, 's' },
		{ "version", no_argument, NULL, 'V' },
		{ "help", no_argument, NULL, 'h' },
		{ NULL, 0, NULL, 0 }
	};

	setlocale(LC_ALL, "C");

	while ((opt = getopt_long(argc, argv, "d:t:D:b:l:T:LICqsVh",
				  long_opts, &long_index)) != -1) {
		switch (opt) {
		case 'd':
			dir = optarg;
			break;
		case 't':
			if (parse_hundredths(optarg, &threshold) < 0) {
				fprintf(stderr, "fsentropyd: неверный --threshold\n");
				return 1;
			}
			break;
		case 'D':
			if (parse_hundredths(optarg, &delta) < 0) {
				fprintf(stderr, "fsentropyd: неверный --delta\n");
				return 1;
			}
			break;
		case 'b':
			block = (unsigned int)strtoul(optarg, NULL, 10);
			if (block < 64 || block > 32768) {
				fprintf(stderr, "fsentropyd: --block 64..32768\n");
				return 1;
			}
			break;
		case 'l':
			log_path = optarg;
			break;
		case 'T':
			duration = (unsigned int)strtoul(optarg, NULL, 10);
			break;
		case 'L':
			log_all = 1;
			break;
		case 'I':
			no_inotify = 1;
			break;
		case 'C':
			clear_state = 1;
			break;
		case 'q':
			quiet = 1;
			break;
		case 's':
			break;
		case 'V':
			printf("fsentropyd 1.0\n");
			return 0;
		case 'h':
			usage(argv[0]);
			return 0;
		default:
			usage(argv[0]);
			return 1;
		}
	}

	if (!dir) {
		fprintf(stderr, "fsentropyd: нужен --dir\n");
		usage(argv[0]);
		return 1;
	}

	dev_fd = open(DEV_PATH, O_RDWR | O_NONBLOCK);
	if (dev_fd < 0)
		die("открытие " DEV_PATH);

	if (clear_state && ioctl(dev_fd, EM_IOC_CLEAR, 0) < 0)
		warnx("EM_IOC_CLEAR");

	set_u32(EM_IOC_SET_THRESHOLD, threshold, "threshold");
	set_u32(EM_IOC_SET_DELTA, delta, "delta");
	set_u32(EM_IOC_SET_BLOCK, block, "block");
	set_u32(EM_IOC_SET_LOG_ALL, (unsigned int)log_all, "log_all");
	if (ioctl(dev_fd, EM_IOC_STOP, 0) < 0)
		warnx("EM_IOC_STOP");

	if (log_path) {
		log_fp = fopen(log_path, "w");
		if (!log_fp)
			die("открытие журнала");
		fprintf(log_fp,
			"ts_ns,time_iso,pid,tgid,uid,comm,path,h_before,h_after,delta,bytes,flags\n");
		fflush(log_fp);
	}

	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_signal;
	sigemptyset(&sa.sa_mask);
	sigaction(SIGINT, &sa, NULL);
	sigaction(SIGTERM, &sa, NULL);

	fprintf(stderr,
		"fsentropyd: каталог=%s threshold=%.2f delta=%.2f block=%u log_all=%d\n",
		dir, threshold / 100.0, delta / 100.0, block, log_all);

	if (!no_inotify) {
		ino_fd = inotify_init1(IN_NONBLOCK);
		if (ino_fd < 0)
			warnx("inotify_init1 (продолжаю без inotify)");
	}

	scan_tree(dir);
	fprintf(stderr, "fsentropyd: базовая линия: файлов=%lu ошибок=%lu\n",
		scanned_files, scan_errors);

	if (ioctl(dev_fd, EM_IOC_START, 0) < 0)
		die("EM_IOC_START");

	fprintf(stderr, "fsentropyd: мониторинг запущен\n");
	started_ms = now_ms();

	while (!stop_flag) {
		struct pollfd pfd[2];
		nfds_t nfds = 1;
		int timeout = -1;
		int r;

		if (duration) {
			uint64_t elapsed = now_ms() - started_ms;
			if (elapsed >= (uint64_t)duration * 1000ULL)
				break;
			timeout = (int)((uint64_t)duration * 1000ULL - elapsed);
			if (timeout > 1000)
				timeout = 1000;
		}

		pfd[0].fd = dev_fd;
		pfd[0].events = POLLIN;
		pfd[1].fd = ino_fd;
		pfd[1].events = POLLIN;
		if (ino_fd >= 0)
			nfds = 2;

		r = poll(pfd, nfds, timeout);
		if (r < 0) {
			if (errno == EINTR)
				continue;
			warnx("poll");
			break;
		}
		if (r == 0)
			continue;

		if (pfd[0].revents & POLLIN) {
			for (;;) {
				struct em_event ev;
				ssize_t n = read(dev_fd, &ev, sizeof(ev));

				if (n < 0) {
					if (errno == EAGAIN || errno == EINTR)
						break;
					warnx("read " DEV_PATH);
					stop_flag = 1;
					break;
				}
				if (n == 0)
					break;
				if ((size_t)n == sizeof(ev))
					handle_event(&ev);
			}
		}

		if (ino_fd >= 0 && (pfd[1].revents & POLLIN))
			handle_inotify();
	}

	if (ioctl(dev_fd, EM_IOC_STOP, 0) < 0)
		warnx("EM_IOC_STOP");

	{
		struct em_stats st;

		memset(&st, 0, sizeof(st));
		if (ioctl(dev_fd, EM_IOC_GET_STATS, &st) == 0) {
			fprintf(stderr,
				"fsentropyd: статистика: проанализировано=%llu событий=%llu потеряно=%llu inode=%llu наблюдаемых=%llu байт=%llu\n",
				(unsigned long long)st.analyzed,
				(unsigned long long)st.events,
				(unsigned long long)st.dropped,
				(unsigned long long)st.states,
				(unsigned long long)st.watched,
				(unsigned long long)st.bytes);
		}
	}

	fprintf(stderr,
		"fsentropyd: завершено, событий=%lu тревог=%lu\n",
		events_total, alerts_total);

	if (log_fp)
		fclose(log_fp);
	if (ino_fd >= 0)
		close(ino_fd);
	close(dev_fd);

	return 0;
}
