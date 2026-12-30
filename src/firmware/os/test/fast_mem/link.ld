/* SPDX-License-Identifier: Apache-2.0 */
ENTRY(_start)
SECTIONS {
    . = 0x10320000;
    .text : { KEEP(*(.text.start)) *(.text*) *(.fasttext*) *(.rodata*) *(.srodata*) *(.data*) *(.sdata*) }
    .bss : { *(.bss*) *(.sbss*) *(COMMON) }
}
