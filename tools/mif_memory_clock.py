#!/usr/bin/env python3
"""mif_memory_clock.py IN.mif OUT.mif KHZ : write the SDRAM clock of a bitstream into its boot ROM image.

The boot screen shows it next to the CPU clock (src/firmware/os/kernel/main.c, boot_memory_clock).
Only the contents of the ROM change, so the fit and its timing stay as they are."""
import re
import sys

MARKER = 0x4B4C434D  # 'MCLK'


def main():
    source, target, khz = sys.argv[1], sys.argv[2], int(sys.argv[3])
    text = open(source).read()
    found = re.findall(r"^(\d+) : %08X;$" % MARKER, text, re.M)
    if len(found) != 1:
        sys.exit(f"{source}: {len(found)} memory clock markers, expected 1 (older firmware? rebuild it)")
    text, count = re.subn(r"^%d : [0-9A-F]{8};$" % (int(found[0]) + 1),
                          "%d : %08X;" % (int(found[0]) + 1, khz), text, flags=re.M)
    if count != 1:
        sys.exit(f"{source}: no word behind the memory clock marker")
    open(target, "w").write(text)


if __name__ == "__main__":
    main()
