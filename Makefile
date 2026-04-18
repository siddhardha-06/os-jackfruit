CC ?= gcc
CFLAGS ?= -O2 -Wall -Wextra -Iinclude
WORKLOAD_CFLAGS ?= -O2 -Wall -Iinclude

# If you want host-built workload binaries to run directly inside an Alpine
# rootfs, you can override this with WORKLOAD_LDFLAGS=-static when your
# toolchain supports it.
WORKLOAD_LDFLAGS ?= -static

KDIR := /lib/modules/$(shell uname -r)/build
PWD := $(shell pwd)

obj-m += src/monitor.o
ccflags-y += -I$(PWD)/include

USER_TARGETS := engine memory_hog cpu_hog io_pulse

all: $(USER_TARGETS) module

ci: WORKLOAD_LDFLAGS =
ci: $(USER_TARGETS)

engine: src/engine.c include/monitor_ioctl.h
	$(CC) $(CFLAGS) -o $@ src/engine.c -lpthread

memory_hog: tests/memory_hog.c
	$(CC) $(WORKLOAD_CFLAGS) $(WORKLOAD_LDFLAGS) -o $@ tests/memory_hog.c

cpu_hog: tests/cpu_hog.c
	$(CC) $(WORKLOAD_CFLAGS) $(WORKLOAD_LDFLAGS) -o $@ tests/cpu_hog.c

io_pulse: tests/io_pulse.c
	$(CC) $(WORKLOAD_CFLAGS) $(WORKLOAD_LDFLAGS) -o $@ tests/io_pulse.c

module: monitor.ko

monitor.ko: src/monitor.c include/monitor_ioctl.h
	@if [ -d "$(KDIR)" ]; then \
		$(MAKE) -C $(KDIR) M=$(PWD) modules; \
		if [ -f src/monitor.ko ] && [ ! -f monitor.ko ]; then cp src/monitor.ko monitor.ko; fi; \
	else \
		echo "Kernel build directory $(KDIR) not found. Skipping kernel module build."; \
	fi

clean:
	@if [ -d "$(KDIR)" ]; then $(MAKE) -C $(KDIR) M=$(PWD) clean; fi
	rm -f $(USER_TARGETS)
	rm -f src/*.o src/*.ko src/*.mod src/*.mod.c src/*.mod.o src/.*.cmd src/Module.symvers src/modules.order
	rm -f *.o *.ko *.mod *.mod.c *.symvers *.order .*.cmd
	rm -f *.log
	rm -rf logs
	rm -f /tmp/mini_runtime.sock

.PHONY: all ci module clean
