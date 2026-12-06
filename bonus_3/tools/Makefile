CC      ?= gcc
CFLAGS  ?= -O2 -g -Wall -Wextra -std=gnu11

BINS := encrypt_seq bench_write

all: $(BINS)

encrypt_seq: encrypt_seq.c
	$(CC) $(CFLAGS) -o $@ $<

bench_write: bench_write.c
	$(CC) $(CFLAGS) -o $@ $<

clean:
	rm -f $(BINS)

.PHONY: all clean
