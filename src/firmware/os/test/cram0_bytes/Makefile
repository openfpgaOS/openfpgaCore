# SPDX-License-Identifier: Apache-2.0
# Byte and halfword stores into CRAM0 on the simulated core (see test.c).
#   make bare.bin   then run the full-system simulator with BIN=bare.bin; it must print PASS
CROSS ?= riscv64-elf-
RV = -march=rv32imafc_zicsr -mabi=ilp32f -O2 -ffreestanding -fno-builtin -nostdlib -fno-tree-loop-distribute-patterns
bare.bin: test.c ../fast_mem/start.S ../fast_mem/link.ld ../../hal/fast_copy.c ../../hal/fast_mem.S
	$(CROSS)gcc $(RV) -DCRAM0_MODE_CPU_VALUE=1u -T ../fast_mem/link.ld -o bare.elf ../fast_mem/start.S test.c ../../hal/fast_copy.c ../../hal/fast_mem.S
	$(CROSS)objcopy -O binary bare.elf $@
clean:
	rm -f bare.elf bare.bin
.PHONY: clean
