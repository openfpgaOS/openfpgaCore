#------------------------------------------------------------------------------
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileType: SOURCE
# SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
#------------------------------------------------------------------------------

# Host (PC-native) harness for the app mmap allocator in kernel/syscall.c.
#
# Builds and runs the REAL sys_mmap2/sys_munmap, lifted out of syscall.c by
# extract.sh (never retyped), against workloads that model what musl's
# mallocng does to the arena.  Nothing in the firmware tree is touched.
#
#   make run     extract, build, run the tests
#   make clean   remove generated artifacts
#
# Regression this locks down: the allocator used to return ENOMEM for any
# request that was not an exact-size match once its slot table filled, with
# tens of MB of arena still free.  That wedged DevilutionX's level loads
# (openfpgaOS/Diablo issue #4) after only ~4 MB of live mappings.
#
# This directory is self-contained; the firmware Makefile globs nothing here.

SYSCALL_C := ../../syscall.c
CFLAGS    := -O1 -g -Wall -Wextra -Wno-unused-parameter -Wno-unused-function

.PHONY: run clean biquad
run: test_mmap
	./test_mmap

extracted.inc: $(SYSCALL_C) extract.sh
	./extract.sh $(SYSCALL_C) $@

test_mmap: test_mmap.c extracted.inc
	$(CC) $(CFLAGS) -o $@ test_mmap.c

replay: replay.c extracted.inc
	$(CC) $(CFLAGS) -o $@ replay.c

# What the OS does when an app runs out of memory: the loan from the file
# cache, the cache with part of its storage lent, discardable blocks, memory
# info (test_mem.c).  `make mem` runs it on the working tree; `make mem-base`
# runs the scenarios that exist for both on the allocator of a released OS
# (BASE_REV, taken from git with that revision's own extract.sh), for the
# before/after numbers.
BASE_REV ?= a110bd9
KDIR_GIT := src/firmware/os/kernel

.PHONY: mem mem-base
extracted_cache.inc: $(SYSCALL_C) extract_cache.sh
	./extract_cache.sh $(SYSCALL_C) $@

test_mem: test_mem.c extracted.inc extracted_cache.inc
	$(CC) $(CFLAGS) -O2 -o $@ test_mem.c

mem: test_mem
	./test_mem

extracted_base.inc:
	git show $(BASE_REV):$(KDIR_GIT)/syscall.c > base_syscall.c
	git show $(BASE_REV):$(KDIR_GIT)/test/pc/extract.sh > base_extract.sh
	bash base_extract.sh base_syscall.c $@
	rm -f base_syscall.c base_extract.sh

test_mem_base: test_mem.c extracted_base.inc
	$(CC) $(CFLAGS) -O2 -DBASELINE='"$(BASE_REV)"' -o $@ test_mem.c

mem-base: test_mem_base
	./test_mem_base

# The boot-time sample filter against its 64-bit reference.
biquad.inc: ../../bank_preload.c
	awk '/^#define BQ_/ { print } /^__attribute__\(\(noinline, aligned/ { emit = 1 } emit { print } emit && /^}/ { emit = 0; done = 1 } END { if (!done) exit 1 }' $< > $@

biquad: test_biquad.c biquad.inc
	$(CC) $(CFLAGS) -O2 -o test_biquad test_biquad.c
	./test_biquad

clean:
	rm -f test_mmap replay test_biquad biquad.inc extracted.inc extracted.inc.part1 extracted.inc.part2 \
	      test_mem test_mem_base extracted_cache.inc extracted_base.inc base_syscall.c base_extract.sh
