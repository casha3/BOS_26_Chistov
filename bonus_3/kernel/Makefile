obj-m := entropymon.o

KDIR ?= /lib/modules/$(shell uname -r)/build
PWD  := $(shell pwd)
CC_FILTER := $(CURDIR)/cc-filter.sh

ccflags-y += -I$(src)/../include

# На Astra ядро и системный gcc могут быть собраны разными сборками одного
# и того же gcc (8.3.0-6+b1 против 8.3.0-6.astra2). Kbuild при этом включает
# -fplugin=.../stackleak_plugin.so, и cc1 падает с "incompatible gcc/plugin
# versions". Для внешнего модуля плагины не обязательны — убираем их флаги.
KBUILD_CFLAGS := $(filter-out -fplugin%,$(KBUILD_CFLAGS))

all:
	$(MAKE) -C $(KDIR) M=$(PWD) CC="$(CC_FILTER)" modules

clean:
	$(MAKE) -C $(KDIR) M=$(PWD) clean

install:
	$(MAKE) -C $(KDIR) M=$(PWD) CC="$(CC_FILTER)" modules_install

.PHONY: all clean install
