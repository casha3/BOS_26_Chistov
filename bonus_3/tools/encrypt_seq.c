// SPDX-License-Identifier: GPL-2.0
/*
 * encrypt_seq - тестовый "шифровальщик" для проверки детектора.
 *
 * Готовит копии текстовых файлов, последовательно шифрует их
 * (по умолчанию один файл в минуту) алгоритмом ChaCha20 и умеет
 * восстанавливать исходные данные из резервной копии.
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
#include <time.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <sys/random.h>
#include <limits.h>

#define DEFAULT_DIR "."
#define DEFAULT_FILES 10
#define DEFAULT_SIZE 65536
#define DEFAULT_INTERVAL 60

static volatile sig_atomic_t stop_flag;

static uint64_t now_ns(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_REALTIME, &ts);
	return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static uint64_t mono_ns(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static void on_signal(int sig)
{
	(void)sig;
	stop_flag = 1;
}

/* ----------------------------- ChaCha20 ------------------------------ */

#define ROTL32(a, b) (((a) << (b)) | ((a) >> (32 - (b))))
#define QR(a, b, c, d)					\
	do {						\
		a += b; d ^= a; d = ROTL32(d, 16);	\
		c += d; b ^= c; b = ROTL32(b, 12);	\
		a += b; d ^= a; d = ROTL32(d, 8);	\
		c += d; b ^= c; b = ROTL32(b, 7);	\
	} while (0)

static void chacha20_block(uint32_t out[16], const uint32_t in[16])
{
	uint32_t x[16];
	int i;

	for (i = 0; i < 16; i++)
		x[i] = in[i];

	for (i = 0; i < 10; i++) {
		QR(x[0], x[4], x[8], x[12]);
		QR(x[1], x[5], x[9], x[13]);
		QR(x[2], x[6], x[10], x[14]);
		QR(x[3], x[7], x[11], x[15]);
		QR(x[0], x[5], x[10], x[15]);
		QR(x[1], x[6], x[11], x[12]);
		QR(x[2], x[7], x[8], x[13]);
		QR(x[3], x[4], x[9], x[14]);
	}

	for (i = 0; i < 16; i++)
		out[i] = x[i] + in[i];
}

static uint32_t load32_le(const uint8_t *p)
{
	return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
	       ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void chacha20_init(uint32_t st[16], const uint8_t key[32],
			  const uint8_t nonce[12], uint32_t counter)
{
	int i;

	st[0] = 0x61707865;
	st[1] = 0x3320646e;
	st[2] = 0x79622d32;
	st[3] = 0x6b206574;
	for (i = 0; i < 8; i++)
		st[4 + i] = load32_le(key + i * 4);
	st[12] = counter;
	st[13] = load32_le(nonce);
	st[14] = load32_le(nonce + 4);
	st[15] = load32_le(nonce + 8);
}

static void chacha20_xor(uint8_t *data, size_t len, const uint8_t key[32],
			 const uint8_t nonce[12], uint32_t counter)
{
	uint32_t st[16], ks[16];
	uint8_t *kb = (uint8_t *)ks;
	size_t off = 0;

	while (off < len) {
		size_t n = len - off;
		size_t i;

		if (n > 64)
			n = 64;
		chacha20_init(st, key, nonce, counter++);
		chacha20_block(ks, st);
		for (i = 0; i < n; i++)
			data[off + i] ^= kb[i];
		off += n;
	}
}

static int selftest(void)
{
	static const uint8_t key[32] = {
		0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
		0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f,
		0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
		0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f
	};
	static const uint8_t nonce[12] = {
		0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x4a,
		0x00, 0x00, 0x00, 0x00
	};
	static const char plain[] =
		"Ladies and Gentlemen of the class of '99: If I could offer "
		"you only one tip for the future, sunscreen would be it.";
	static const uint8_t expect[] = {
		0x6e, 0x2e, 0x35, 0x9a, 0x25, 0x68, 0xf9, 0x80,
		0x41, 0xba, 0x07, 0x28, 0xdd, 0x0d, 0x69, 0x81,
		0xe9, 0x7e, 0x7a, 0xec, 0x1d, 0x43, 0x60, 0xc2,
		0x0a, 0x27, 0xaf, 0xcc, 0xfd, 0x9f, 0xae, 0x0b,
		0xf9, 0x1b, 0x65, 0xc5, 0x52, 0x47, 0x33, 0xab,
		0x8f, 0x59, 0x3d, 0xab, 0xcd, 0x62, 0xb3, 0x57,
		0x16, 0x39, 0xd6, 0x24, 0xe6, 0x51, 0x52, 0xab,
		0x8f, 0x53, 0x0c, 0x35, 0x9f, 0x08, 0x61, 0xd8
	};
	uint8_t buf[sizeof(plain) - 1];

	memcpy(buf, plain, sizeof(buf));
	chacha20_xor(buf, sizeof(buf), key, nonce, 1);
	if (memcmp(buf, expect, sizeof(expect)) != 0) {
		fprintf(stderr, "encrypt_seq: ChaCha20 selftest FAILED\n");
		return 1;
	}
	printf("encrypt_seq: ChaCha20 selftest OK\n");
	return 0;
}

/* ----------------------------- подготовка ---------------------------- */

static const char *text_block =
	"Система мониторинга файловых операций вычисляет энтропию Шеннона "
	"для каждого записываемого блока данных. Обычный текст имеет "
	"энтропию около четырёх с половиной бит на байт, а шифротекст — "
	"почти восемь бит на байт. The quick brown fox jumps over the lazy dog. "
	"0123456789 abcdefghijklmnopqrstuvwxyz.\n";

static void path_join(char *dst, size_t dstlen, const char *dir,
		      const char *name)
{
	snprintf(dst, dstlen, "%s/%s", dir, name);
}

static int mkdir_p(const char *path)
{
	char tmp[PATH_MAX];
	size_t len;
	char *p;

	snprintf(tmp, sizeof(tmp), "%s", path);
	len = strlen(tmp);
	if (len && tmp[len - 1] == '/')
		tmp[len - 1] = '\0';

	for (p = tmp + 1; *p; p++) {
		if (*p == '/') {
			*p = '\0';
			if (mkdir(tmp, 0755) < 0 && errno != EEXIST)
				return -1;
			*p = '/';
		}
	}
	if (mkdir(tmp, 0755) < 0 && errno != EEXIST)
		return -1;
	return 0;
}

static int write_full(int fd, const void *buf, size_t len)
{
	const uint8_t *p = buf;

	while (len) {
		ssize_t n = write(fd, p, len);

		if (n < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (n == 0)
			return -1;
		p += n;
		len -= (size_t)n;
	}
	return 0;
}

static int copy_file(const char *src, const char *dst)
{
	int in, out;
	char buf[65536];
	ssize_t n;
	int rc = 0;

	in = open(src, O_RDONLY);
	if (in < 0)
		return -1;
	out = open(dst, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (out < 0) {
		close(in);
		return -1;
	}
	while ((n = read(in, buf, sizeof(buf))) > 0) {
		if (write_full(out, buf, (size_t)n) < 0) {
			rc = -1;
			break;
		}
	}
	if (n < 0)
		rc = -1;
	close(in);
	close(out);
	return rc;
}

static void make_name(char *dst, size_t len, int idx)
{
	snprintf(dst, len, "doc_%03d.txt", idx);
}

static int prepare_file(const char *dir, int idx, size_t size)
{
	char name[64], path[PATH_MAX], backup[PATH_MAX];
	uint8_t *buf;
	size_t off = 0;
	int fd;

	make_name(name, sizeof(name), idx);
	path_join(path, sizeof(path), dir, name);
	snprintf(backup, sizeof(backup), "%s/.backup/%s", dir, name);

	buf = malloc(size);
	if (!buf)
		return -1;
	while (off < size) {
		size_t n = strlen(text_block);

		if (n > size - off)
			n = size - off;
		memcpy(buf + off, text_block, n);
		off += n;
	}
	/* немного разнообразия, чтобы текст не был строго периодичным */
	for (off = 0; off + 16 < size; off += 97) {
		char tmp[32];
		int m = snprintf(tmp, sizeof(tmp), "[line %zu] ", off);

		if (m > 0 && off + (size_t)m < size)
			memcpy(buf + off, tmp, (size_t)m);
	}

	fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0) {
		free(buf);
		return -1;
	}
	if (write_full(fd, buf, size) < 0) {
		close(fd);
		free(buf);
		return -1;
	}
	close(fd);
	free(buf);

	if (copy_file(path, backup) < 0) {
		fprintf(stderr, "encrypt_seq: не удалось сделать копию %s: %s\n",
			backup, strerror(errno));
		return -1;
	}
	return 0;
}

static int restore_file(const char *dir, int idx)
{
	char name[64], path[PATH_MAX], backup[PATH_MAX];

	make_name(name, sizeof(name), idx);
	path_join(path, sizeof(path), dir, name);
	snprintf(backup, sizeof(backup), "%s/.backup/%s", dir, name);

	if (copy_file(backup, path) < 0)
		return -1;
	return 0;
}

static void random_bytes(uint8_t *buf, size_t len)
{
	size_t off = 0;

	while (off < len) {
		ssize_t n = getrandom(buf + off, len - off, 0);

		if (n < 0) {
			if (errno == EINTR)
				continue;
			break;
		}
		off += (size_t)n;
	}
}

/* ----------------------------- шифрование ---------------------------- */

static int encrypt_one(const char *dir, int idx, FILE *logfp)
{
	char name[64], path[PATH_MAX];
	struct stat st;
	uint8_t *buf;
	uint8_t key[32], nonce[12];
	int fd;
	ssize_t n;
	size_t got = 0;
	uint64_t t0, t1;
	int rc = 0;

	make_name(name, sizeof(name), idx);
	path_join(path, sizeof(path), dir, name);

	if (stat(path, &st) < 0) {
		fprintf(stderr, "encrypt_seq: нет файла %s: %s\n", path,
			strerror(errno));
		return -1;
	}
	if (st.st_size <= 0 || st.st_size > (off_t)(256 * 1024 * 1024))
		return -1;

	buf = malloc((size_t)st.st_size);
	if (!buf)
		return -1;

	fd = open(path, O_RDONLY);
	if (fd < 0) {
		free(buf);
		return -1;
	}
	while (got < (size_t)st.st_size) {
		n = read(fd, buf + got, (size_t)st.st_size - got);
		if (n <= 0) {
			if (n < 0 && errno == EINTR)
				continue;
			rc = -1;
			break;
		}
		got += (size_t)n;
	}
	close(fd);
	if (rc < 0) {
		free(buf);
		return -1;
	}

	random_bytes(key, sizeof(key));
	random_bytes(nonce, sizeof(nonce));

	t0 = now_ns();
	chacha20_xor(buf, got, key, nonce, 1);

	fd = open(path, O_WRONLY | O_TRUNC);
	if (fd < 0) {
		fprintf(stderr, "encrypt_seq: открытие на запись %s: %s\n", path,
			strerror(errno));
		free(buf);
		return -1;
	}
	if (write_full(fd, buf, got) < 0) {
		fprintf(stderr, "encrypt_seq: запись %s: %s\n", path,
			strerror(errno));
		rc = -1;
	}
	close(fd);
	t1 = now_ns();
	free(buf);

	if (logfp) {
		fprintf(logfp, "%d,%s,%zu,%llu,%llu,%ld\n", idx, name, got,
			(unsigned long long)t0, (unsigned long long)t1,
			(long)getpid());
		fflush(logfp);
	}
	if (rc == 0)
		fprintf(stderr, "encrypt_seq: зашифрован %s (%zu байт)\n", name,
			got);
	return rc;
}

static void sleep_until(uint64_t t_ns)
{
	uint64_t now = mono_ns();

	while (!stop_flag && now < t_ns) {
		uint64_t diff = t_ns - now;
		struct timespec ts;

		ts.tv_sec = (time_t)(diff / 1000000000ULL);
		ts.tv_nsec = (long)(diff % 1000000000ULL);
		if (nanosleep(&ts, NULL) < 0 && errno != EINTR)
			break;
		now = mono_ns();
	}
}

static void usage(const char *prog)
{
	printf("Использование: %s [опции]\n\n", prog);
	printf("  --dir DIR         каталог с тестовыми файлами (по умолчанию .)\n");
	printf("  --files N         число файлов (по умолчанию %d)\n", DEFAULT_FILES);
	printf("  --interval SEC    интервал между файлами (по умолчанию %d)\n",
	       DEFAULT_INTERVAL);
	printf("  --workers N       параллельных процессов (по умолчанию 1)\n");
	printf("  --size BYTES      размер файла (по умолчанию %d)\n", DEFAULT_SIZE);
	printf("  --prepare         пересоздать исходные файлы и зашифровать\n");
	printf("  --prepare-only    только подготовить исходные файлы и выйти\n");
	printf("  --restore         восстановить исходные файлы и выйти\n");
	printf("  --log FILE        CSV-журнал шифрования\n");
	printf("  --selftest        самопроверка ChaCha20\n");
	printf("  --quiet           не печатать прогресс\n");
	printf("  --help            эта справка\n");
}

int main(int argc, char **argv)
{
	const char *dir = DEFAULT_DIR;
	const char *log_path = NULL;
	int files = DEFAULT_FILES;
	int interval = DEFAULT_INTERVAL;
	int workers = 1;
	size_t size = DEFAULT_SIZE;
	int do_prepare = 0;
	int do_prepare_only = 0;
	int do_restore = 0;
	int do_selftest = 0;
	int quiet = 0;
	int opt;
	int i;
	FILE *logfp = NULL;
	struct sigaction sa;

	static const struct option long_opts[] = {
		{ "dir", required_argument, NULL, 'd' },
		{ "files", required_argument, NULL, 'n' },
		{ "interval", required_argument, NULL, 'i' },
		{ "workers", required_argument, NULL, 'w' },
		{ "size", required_argument, NULL, 's' },
		{ "prepare", no_argument, NULL, 'p' },
		{ "prepare-only", no_argument, NULL, 'P' },
		{ "restore", no_argument, NULL, 'r' },
		{ "log", required_argument, NULL, 'l' },
		{ "selftest", no_argument, NULL, 'S' },
		{ "quiet", no_argument, NULL, 'q' },
		{ "help", no_argument, NULL, 'h' },
		{ NULL, 0, NULL, 0 }
	};

	while ((opt = getopt_long(argc, argv, "d:n:i:w:s:pPrl:Sqh",
				  long_opts, NULL)) != -1) {
		switch (opt) {
		case 'd':
			dir = optarg;
			break;
		case 'n':
			files = atoi(optarg);
			break;
		case 'i':
			interval = atoi(optarg);
			break;
		case 'w':
			workers = atoi(optarg);
			break;
		case 's':
			size = (size_t)strtoull(optarg, NULL, 10);
			break;
		case 'p':
			do_prepare = 1;
			break;
		case 'P':
			do_prepare = 1;
			do_prepare_only = 1;
			break;
		case 'r':
			do_restore = 1;
			break;
		case 'l':
			log_path = optarg;
			break;
		case 'S':
			do_selftest = 1;
			break;
		case 'q':
			quiet = 1;
			break;
		case 'h':
			usage(argv[0]);
			return 0;
		default:
			usage(argv[0]);
			return 1;
		}
	}

	if (do_selftest)
		return selftest();

	if (files <= 0 || interval < 0 || workers <= 0 || size < 4096)
		return 1;
	if (workers > files)
		workers = files;

	if (mkdir_p(dir) < 0) {
		fprintf(stderr, "encrypt_seq: каталог %s: %s\n", dir,
			strerror(errno));
		return 1;
	}
	{
		char backup[PATH_MAX];

		snprintf(backup, sizeof(backup), "%s/.backup", dir);
		if (mkdir_p(backup) < 0) {
			fprintf(stderr, "encrypt_seq: каталог %s: %s\n", backup,
				strerror(errno));
			return 1;
		}
	}

	if (do_restore) {
		int err = 0;

		for (i = 0; i < files; i++) {
			if (restore_file(dir, i) < 0) {
				fprintf(stderr,
					"encrypt_seq: восстановление %d: %s\n",
					i, strerror(errno));
				err = 1;
			}
		}
		fprintf(stderr, "encrypt_seq: восстановлено %d файлов\n",
			files - err);
		return err;
	}

	{
		for (i = 0; i < files; i++) {
			struct stat st;
			char path[PATH_MAX], name[64];

			make_name(name, sizeof(name), i);
			path_join(path, sizeof(path), dir, name);
			if (do_prepare || stat(path, &st) < 0 ||
			    (size_t)st.st_size != size) {
				if (prepare_file(dir, i, size) < 0) {
					fprintf(stderr,
						"encrypt_seq: подготовка %d: %s\n",
						i, strerror(errno));
					return 1;
				}
			}
		}
	}

	if (do_prepare_only) {
		fprintf(stderr, "encrypt_seq: подготовлено %d файлов\n", files);
		return 0;
	}

	if (log_path) {
		logfp = fopen(log_path, "w");
		if (!logfp) {
			fprintf(stderr, "encrypt_seq: журнал %s: %s\n", log_path,
				strerror(errno));
			return 1;
		}
		fprintf(logfp, "idx,name,bytes,start_ns,end_ns,pid\n");
		fflush(logfp);
	}

	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_signal;
	sigemptyset(&sa.sa_mask);
	sigaction(SIGINT, &sa, NULL);
	sigaction(SIGTERM, &sa, NULL);

	if (workers == 1) {
		uint64_t t0 = mono_ns();

		for (i = 0; i < files && !stop_flag; i++) {
			sleep_until(t0 + (uint64_t)i * (uint64_t)interval *
					    1000000000ULL);
			if (stop_flag)
				break;
			if (encrypt_one(dir, i, logfp) < 0)
				break;
		}
	} else {
		pid_t *pids = calloc((size_t)workers, sizeof(pid_t));

		if (!pids) {
			fclose(logfp);
			return 1;
		}
		for (i = 0; i < workers; i++) {
			pid_t pid = fork();

			if (pid < 0) {
				fprintf(stderr, "encrypt_seq: fork: %s\n",
					strerror(errno));
				break;
			}
			if (pid == 0) {
				int j;
				uint64_t t0 = mono_ns();

				if (log_path)
					logfp = fopen(log_path, "a");

				for (j = i; j < files && !stop_flag; j += workers) {
					uint64_t k = (uint64_t)(j / workers);
					uint64_t target = t0 +
						k * (uint64_t)interval *
						1000000000ULL;

					sleep_until(target);
					if (stop_flag)
						break;
					if (encrypt_one(dir, j, logfp) < 0)
						break;
				}
				_exit(0);
			}
			pids[i] = pid;
		}
		for (i = 0; i < workers; i++) {
			if (pids[i] > 0)
				waitpid(pids[i], NULL, 0);
		}
		free(pids);
	}

	if (logfp)
		fclose(logfp);
	if (!quiet)
		fprintf(stderr, "encrypt_seq: готово\n");
	return 0;
}
