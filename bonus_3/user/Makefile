CC      ?= gcc
CFLAGS  ?= -O2 -g -Wall -Wextra -std=gnu11
CPPFLAGS += -I../include

BIN := fsentropyd

all: $(BIN)

$(BIN): fsentropyd.c ../include/entropymon.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -o $@ fsentropyd.c

clean:
	rm -f $(BIN)

.PHONY: all clean
