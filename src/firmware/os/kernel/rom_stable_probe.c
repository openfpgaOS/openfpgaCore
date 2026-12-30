//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * Probe for `make check-rom-stable`.  Empty in a normal build.
 *
 * With ROM_STABLE_PROBE defined it adds code, constants, data and .bss to the
 * OS, which moves every address in os.bin that is not pinned.  The boot ROM
 * image must come out the same as without it: that is what lets a new os.bin
 * run on core images that are already built (hal/os_vec.S).
 */
#ifdef ROM_STABLE_PROBE
#include <stdint.h>

volatile uint32_t rom_stable_probe_bss[37];
volatile uint32_t rom_stable_probe_data[5] = { 1, 2, 3, 4, 5 };

__attribute__((used, noinline))
const char *rom_stable_probe(int x) {
    rom_stable_probe_bss[x & 7] += rom_stable_probe_data[x & 3];
    return x ? "rom stable probe" : "rom stable probe, the other one";
}
#else
typedef int rom_stable_probe_is_empty;
#endif
