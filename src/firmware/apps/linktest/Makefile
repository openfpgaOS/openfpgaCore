#------------------------------------------------------------------------------
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileType: SOURCE
# SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
#------------------------------------------------------------------------------
API    = ../../api
MUSL   = ../../musl
CROSS ?= riscv64-elf-
HOSTCC ?= cc

linktest.elf: main.c rfu.c rfu.h port.h
	$(CROSS)gcc -march=rv32imafc -mabi=ilp32f -O2 -g -Wall -Wextra -ffunction-sections -fdata-sections \
		-fno-tree-loop-distribute-patterns -I$(API) -I$(MUSL)/include -nostdlib -static -T $(API)/app.ld \
		-L$(MUSL)/lib -Wl,--gc-sections,--no-warn-rwx-segments -o $@ $(MUSL)/lib/crt1.o $(MUSL)/lib/crti.o \
		main.c rfu.c $(API)/of_init.c -Wl,--start-group -lc -lm -lgcc -Wl,--end-group $(MUSL)/lib/crtn.o

# The program on simulated Pockets, cables and wireless adapters, on this computer.
check:
	$(HOSTCC) -O1 -g -Wall -Wextra -DHOST_TEST -shared -fPIC -I. -Dmain=app_main main.c rfu.c -o /tmp/linktest_app.so
	$(HOSTCC) -O2 -g -Wall -Wextra test/sim.c -rdynamic -ldl -o /tmp/linktest_sim
	/tmp/linktest_sim 1 & p=$$!; /tmp/linktest_sim 2 && wait $$p

clean:
	rm -f linktest.elf
.PHONY: check clean
