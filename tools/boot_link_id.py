#!/usr/bin/env python3
"""boot_link_id.py id BOOT.bin            : print the link id of a boot ROM image (its CRC32, never 0)
boot_link_id.py patch FIRMWARE.mif ID  : write the id behind the marker 'LKID' in the ROM image

os.bin and the boot ROM are one link and hold each other's addresses.  The id goes into both
(os.bin: append_os_crc.py, block 'OLNK'), and the boot ROM refuses an os.bin with another id
(targets/pocket/boot/boot.c, boot_check_os_link).  The id is taken from the image as linked,
before any later patch of the ROM (this one, tools/mif_memory_clock.py)."""
import re
import sys
import zlib

MARKER = 0x44494B4C  # 'LKID'


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "id":
        print("%08x" % ((zlib.crc32(open(sys.argv[2], "rb").read()) & 0xFFFFFFFF) or 1))
        return
    if len(sys.argv) == 4 and sys.argv[1] == "patch":
        path, ident = sys.argv[2], int(sys.argv[3], 16)
        text = open(path).read()
        found = re.findall(r"^(\d+) : %08X;$" % MARKER, text, re.M)
        if len(found) != 1:
            sys.exit(f"{path}: {len(found)} link id markers, expected 1")
        text, count = re.subn(r"^%d : 00000000;$" % (int(found[0]) + 1),
                              "%d : %08X;" % (int(found[0]) + 1, ident), text, flags=re.M)
        if count != 1:
            sys.exit(f"{path}: the word behind the link id marker is not 0")
        open(path, "w").write(text)
        return
    sys.exit(__doc__)


if __name__ == "__main__":
    main()
