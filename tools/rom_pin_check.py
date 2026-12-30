#!/usr/bin/env python3
"""rom_pin_check.py FIRMWARE.elf : fail if the boot ROM holds an address that moves with the OS build.

The ROM image must depend on the ROM's own sources only, so that an OS change leaves every core image
valid (hal/os_vec.S).  In the OS image the ROM may point into the pinned block [__rompin_start,
__rompin_end) and nowhere else up to __os_bss_end.  Needs an ELF linked with --emit-relocs."""
import re
import subprocess
import sys


def main():
    elf = sys.argv[1]
    tool = sys.argv[2] if len(sys.argv) > 2 else "riscv64-elf-"
    syms = {}
    for line in subprocess.run([tool + "nm", elf], capture_output=True, text=True, check=True).stdout.splitlines():
        f = line.split()
        if len(f) == 3:
            syms[f[2]] = int(f[0], 16)
    lo, hi, rom_end = syms["__rompin_end"], syms["__os_bss_end"], syms["__app_bram_start"]
    out = subprocess.run([tool + "readelf", "-rW", elf], capture_output=True, text=True, check=True).stdout
    section, bad, seen = None, {}, 0
    for line in out.splitlines():
        m = re.match(r"Relocation section '\.rela(\S+)'", line)
        if m:
            section = m.group(1)
            continue
        f = line.split()
        if section is None or section.startswith((".debug", ".comment")) or len(f) < 5:
            continue
        if not re.fullmatch(r"[0-9a-f]{8}", f[0]) or f[2] in ("R_RISCV_RELAX", "R_RISCV_ALIGN", "R_RISCV_NONE"):
            continue
        try:
            value = int(f[3], 16)
        except ValueError:
            continue
        addend = int(f[6], 16) * (1 if f[5] == "+" else -1) if len(f) > 6 and f[5] in "+-" else 0
        offset = int(f[0], 16)
        if offset >= rom_end:
            continue
        seen += 1
        if lo <= value + addend < hi:
            bad.setdefault(f[4], []).append(offset)
    if not seen:
        sys.exit(f"{elf}: no relocations in the boot ROM; link with -Wl,--emit-relocs")
    if bad:
        for name, where in sorted(bad.items()):
            print("boot ROM holds the address of %s, outside the pinned block (%d places, first at 0x%x)"
                  % (name, len(where), min(where)), file=sys.stderr)
        sys.exit(1)
    print("  boot ROM: %d relocations, none into the movable part of os.bin" % seen)


if __name__ == "__main__":
    main()
