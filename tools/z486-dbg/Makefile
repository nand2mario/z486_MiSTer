CC ?= cc
ARM_CC ?= $(shell command -v arm-linux-gnueabihf-gcc 2>/dev/null || command -v arm-none-linux-gnueabihf-gcc 2>/dev/null || ls /opt/gcc-arm-*/bin/arm-none-linux-gnueabihf-gcc 2>/dev/null | head -1)
CFLAGS ?= -std=c11 -O2 -Wall -Wextra -Werror

.PHONY: all arm test clean

all: z486-dbg test_z486_dbg

z486-dbg: z486-dbg.c z486_regs.h
	$(CC) $(CFLAGS) -o $@ z486-dbg.c

test_z486_dbg: test_z486_dbg.c z486-dbg.c z486_regs.h
	$(CC) $(CFLAGS) -o $@ test_z486_dbg.c

arm: z486-dbg.c z486_regs.h
	$(ARM_CC) $(CFLAGS) -static -o z486-dbg-arm z486-dbg.c

test: test_z486_dbg
	./test_z486_dbg

clean:
	rm -f z486-dbg z486-dbg-arm test_z486_dbg
