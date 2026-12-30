//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * Entry table of the OS image for the boot ROM.
 *
 * It is the first thing in os.bin (os.ld, .rompin.vec), so every slot has a
 * fixed address.  The boot ROM jumps to a slot, never to the function behind
 * it: the functions move with every OS build, the slots do not.  That keeps
 * the ROM image, and with it every core image, the same across OS changes.
 *
 * APPEND ONLY.  Four bytes a slot, in this order for good:
 *   +0  irq_handler(frame)              from _trap_entry
 *   +4  syscall_dispatch(a0..a7)        from _trap_entry
 *   +8  memcpy_unaligned(d, s, n)       from memcpy in fast_mem.S
 *   +12 os_main()                       entry, if os.bin carries no header
 */
    .section .rompin.vec, "ax"
    .option push
    .option norvc
    .option norelax
    .global os_vec_irq, os_vec_ecall, os_vec_memcpy_unaligned, os_vec_entry
os_vec_irq:               j irq_handler
os_vec_ecall:             j syscall_dispatch
os_vec_memcpy_unaligned:  j memcpy_unaligned
os_vec_entry:             j os_main
    .option pop
