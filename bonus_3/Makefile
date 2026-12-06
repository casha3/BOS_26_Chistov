# Короткие цели для сборки всего комплекса.
# Для сборки модуля нужны заголовки текущего ядра:
#   apt-get install linux-headers-$(uname -r)

KDIR ?= /lib/modules/$(shell uname -r)/build

all: kernel user tools

kernel:
	$(MAKE) -C kernel KDIR=$(KDIR)

user:
	$(MAKE) -C user

tools:
	$(MAKE) -C tools

clean:
	$(MAKE) -C kernel KDIR=$(KDIR) clean
	$(MAKE) -C user clean
	$(MAKE) -C tools clean

.PHONY: all kernel user tools clean
