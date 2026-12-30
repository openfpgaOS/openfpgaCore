/* SPDX-License-Identifier: Apache-2.0 */
/* Entry of the bare test program; the simulator jumps to 0x10320000. */
.section .text.start
.global _start
_start:
    lui sp, 0x10780
    call main
1:  j 1b
