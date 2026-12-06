// SPDX-License-Identifier: GPL-2.0
/*
 * bench_write - генератор контролируемых записей для исследования
 * зависимости обнаружения от размера блока и порога энтропии.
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
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/random.h>
#include <limits.h>

static uint64_t now_ns(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static const char *text_block =
	"Мониторинг файловых операций и энтропия Шеннона. "
	"The quick brown fox jumps over the lazy dog. "
	"0123456789 abcdefghijklmnopqrstuvwxyz.\n";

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

static void fill_text(uint8_t *buf, size_t len)
{
	size_t off = 0, n = strlen(text_block);

	while (off < len) {
		size_t k = (len - off < n) ? len - off : n;

		memcpy(buf + off, text_block, k);
		off += k;
	}
}

static void fill_random(uint8_t *buf, size_t len)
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

static void usage(const char *prog)
{
	printf("Использование: %s --file PATH [опции]\n\n", prog);
	printf("  --file PATH        файл для записи (обязателен)\n");
	printf("  --pattern text|random  содержимое записей (по умолчанию text)\n");
	printf("  --block BYTES      размер одной записи (по умолчанию 4096)\n");
	printf("  --count N          число записей (по умолчанию 1000)\n");
	printf("  --interval-ms MS   пауза между записями (по умолчанию 0)\n");
	printf("  --size BYTES       исходный размер файла (по умолчанию block*4)\n");
	printf("  --no-init          не создавать/не заполнять файл (он уже есть)\n");
	printf("  --log FILE         CSV с итогами прогона\n");
	printf("  --help             эта справка\n");
}

int main(int argc, char **argv)
{
	const char *file = NULL;
	const char *pattern = "text";
	const char *log_path = NULL;
	unsigned int block = 4096;
	unsigned int count = 1000;
	unsigned int interval_ms = 0;
	size_t size = 0;
	int no_init = 0;
	int opt;
	uint8_t *buf = NULL;
	uint8_t *init = NULL;
	int fd;
	unsigned int i;
	uint64_t t0, t1;

	static const struct option long_opts[] = {
		{ "file", required_argument, NULL, 'f' },
		{ "pattern", required_argument, NULL, 'p' },
		{ "block", required_argument, NULL, 'b' },
		{ "count", required_argument, NULL, 'c' },
		{ "interval-ms", required_argument, NULL, 'i' },
		{ "size", required_argument, NULL, 's' },
		{ "no-init", no_argument, NULL, 'N' },
		{ "log", required_argument, NULL, 'l' },
		{ "help", no_argument, NULL, 'h' },
		{ NULL, 0, NULL, 0 }
	};

	while ((opt = getopt_long(argc, argv, "f:p:b:c:i:s:Nl:h",
				  long_opts, NULL)) != -1) {
		switch (opt) {
		case 'f':
			file = optarg;
			break;
		case 'p':
			pattern = optarg;
			break;
		case 'b':
			block = (unsigned int)strtoul(optarg, NULL, 10);
			break;
		case 'c':
			count = (unsigned int)strtoul(optarg, NULL, 10);
			break;
		case 'i':
			interval_ms = (unsigned int)strtoul(optarg, NULL, 10);
			break;
		case 's':
			size = (size_t)strtoull(optarg, NULL, 10);
			break;
		case 'N':
			no_init = 1;
			break;
		case 'l':
			log_path = optarg;
			break;
		case 'h':
			usage(argv[0]);
			return 0;
		default:
			usage(argv[0]);
			return 1;
		}
	}

	if (!file || block < 64 || block > 32768 || count == 0) {
		usage(argv[0]);
		return 1;
	}
	if (strcmp(pattern, "text") != 0 && strcmp(pattern, "random") != 0) {
		fprintf(stderr, "bench_write: pattern должен быть text|random\n");
		return 1;
	}
	if (size == 0)
		size = (size_t)block * 4;

	buf = malloc(block);
	if (!buf) {
		fprintf(stderr, "bench_write: нет памяти\n");
		return 1;
	}

	if (no_init) {
		fd = open(file, O_WRONLY);
		if (fd < 0) {
			fprintf(stderr, "bench_write: %s: %s\n", file,
				strerror(errno));
			free(buf);
			return 1;
		}
	} else {
		if (size == 0)
			size = (size_t)block * 4;
		init = malloc(size);
		if (!init) {
			fprintf(stderr, "bench_write: нет памяти\n");
			free(buf);
			return 1;
		}
		fill_text(init, size);
		fd = open(file, O_WRONLY | O_CREAT | O_TRUNC, 0644);
		if (fd < 0) {
			fprintf(stderr, "bench_write: %s: %s\n", file,
				strerror(errno));
			free(init);
			free(buf);
			return 1;
		}
		if (size && write_full(fd, init, size) < 0) {
			fprintf(stderr, "bench_write: начальная запись: %s\n",
				strerror(errno));
			close(fd);
			free(init);
			free(buf);
			return 1;
		}
		free(init);
	}

	if (strcmp(pattern, "random") == 0)
		fill_random(buf, block);
	else
		fill_text(buf, block);

	t0 = now_ns();
	for (i = 0; i < count; i++) {
		if (lseek(fd, 0, SEEK_SET) < 0)
			break;
		if (write_full(fd, buf, block) < 0) {
			fprintf(stderr, "bench_write: запись: %s\n",
				strerror(errno));
			break;
		}
		if (interval_ms) {
			struct timespec ts = {
				.tv_sec = interval_ms / 1000,
				.tv_nsec = (long)(interval_ms % 1000) * 1000000L
			};

			nanosleep(&ts, NULL);
		}
	}
	t1 = now_ns();
	close(fd);
	free(buf);

	{
		double secs = (double)(t1 - t0) / 1e9;
		double mb = (double)block * count / (1024.0 * 1024.0);
		double mbps = secs > 0.0 ? mb / secs : 0.0;

		printf("bench_write: file=%s pattern=%s block=%u count=%u "
		       "elapsed_ms=%.3f MiB=%.3f MiB/s=%.3f\n",
		       file, pattern, block, count, secs * 1000.0, mb, mbps);

		if (log_path) {
			FILE *lf = fopen(log_path, "w");

			if (lf) {
				fprintf(lf,
					"file,pattern,block,count,size,elapsed_ms,mib,mbps\n");
				fprintf(lf, "%s,%s,%u,%u,%zu,%.3f,%.3f,%.3f\n",
					file, pattern, block, count, size,
					secs * 1000.0, mb, mbps);
				fclose(lf);
			}
		}
	}

	return 0;
}
