#------------------------------------------------------------------------------
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileType: SOURCE
# SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
#------------------------------------------------------------------------------

# Host test for CRAM0 ownership between saves and async file reads.  Builds the
# real targets/pocket/file.c and save.c against a small model of the bridge.
# The copies in build/ only differ in register access and rv32 inline asm.
#
#   make run     build and run
#   make clean

OS_DIR := ../../../..
CC     ?= cc
CFLAGS := -D_GNU_SOURCE -O1 -g -std=gnu11 -Wall -fno-pie -fno-strict-aliasing \
          -Wno-pointer-to-int-cast -Wno-int-to-pointer-cast -Wno-unused-function -Wno-unused-but-set-variable \
          -include build/regs.h \
          -I$(OS_DIR)/targets/pocket -I$(OS_DIR)/hal -I$(OS_DIR)/../api

# asm with an output becomes "output = 0"; any other asm statement is dropped.
# The settle delay after an ownership change becomes a step of the model.
HOSTIFY := sed -E \
  -e 's/^.define REG32\(addr\).*/volatile uint32_t *mock_reg(uint32_t addr);\n\#define REG32(addr) (*mock_reg((uint32_t)(addr)))/' \
  -e 's/__asm__ volatile *\(.*"=r" *\(([a-z_]+)\).*\);/\1 = 0;/' \
  -e 's/__asm__ volatile *\(.*\);/;/' \
  -e 's/for \(volatile int s = 0; s < 8; s\+\+\) \{\}/(void)mock_reg(SYSREG_BASE);/'

.PHONY: run clean
run: build/cram0_owner_test
	./$<

build/cram0_owner_test: test_cram0_owner.c build/regs.h build/file.c build/save.c
	$(CC) $(CFLAGS) -no-pie -o $@ $<

build/regs.h: $(OS_DIR)/hal/regs.h Makefile
	@mkdir -p build
	$(HOSTIFY) $< > $@
build/%.c: $(OS_DIR)/targets/pocket/%.c Makefile
	@mkdir -p build
	$(HOSTIFY) $< > $@

clean:
	rm -rf build
