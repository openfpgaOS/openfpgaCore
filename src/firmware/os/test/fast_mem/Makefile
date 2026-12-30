# SPDX-License-Identifier: Apache-2.0
# Test of hal/fast_mem.S and hal/fast_copy.c.
#   make host      fast_copy.c on this machine, with and without overlap checks
#   make bare.bin  the real routines for the simulated CPU: run the full-system
#                  simulator with BIN=bare.bin; it must print PASS
CROSS ?= riscv64-elf-
RV = -march=rv32imafc_zicsr -mabi=ilp32f -O2 -ffreestanding -fno-builtin -nostdlib -fno-tree-loop-distribute-patterns
host: test.c ../../hal/fast_copy.c
	$(CC) -O2 -DHOST -fsanitize=address,undefined -fno-builtin -o test-host test.c ../../hal/fast_copy.c && ./test-host
bare.bin: test.c start.S link.ld ../../hal/fast_copy.c ../../hal/fast_mem.S
	$(CROSS)gcc $(RV) -T link.ld -o bare.elf start.S test.c ../../hal/fast_copy.c ../../hal/fast_mem.S
	$(CROSS)objcopy -O binary bare.elf $@
clean:
	rm -f test-host bare.elf bare.bin
.PHONY: host clean
