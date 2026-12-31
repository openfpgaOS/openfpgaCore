# openfpgaOS

Bare-metal OS and RISC-V (VexiiRiscv) FPGA core for the Analogue Pocket
(`pocket`) and MiSTer (`mister`). Apps are built with the
[openfpgaOS SDK](https://github.com/openfpgaOS/openfpgaSDK).

## Requirements

- Docker (or Apple `container` on Apple silicon), git, make, bash
- Quartus (not redistributable): drop the Linux installer tarball anywhere
  under `tools/`
  - pocket: Quartus Prime 25.1 Lite or Standard (`Quartus-*-linux.tar`)
  - mister: Quartus 17.0.x (installer tar or a pre-extracted
    `altera-17-quartus.tar*`)
- Verilator 5.x, only for `make test`

The first build creates the toolchain containers (the Quartus image takes
about 10 minutes, once).

## Build

```bash
make full                    # CPU, bootloader, OS and bitstream (default: pocket)
make full TARGET=mister      # MiSTer core
make build VARIANT=os30      # one Pocket variant bitstream (os20, os25, os30)
make build VARIANT=os30 OS30_HALFLIFE=1   # os30 Half-Life profile (see variants/os30.mk)
make firmware                # rebuild bootloader + os.bin into the last bitstream
make sweep VARIANT=os30      # fitter seed search, stored in seeds/<variant>.seed
make test                    # Verilator RTL tests
make package                 # SD-card tree in build/ (pocket) or release zip (mister)
make sdk DEST=<sdk checkout> # copy headers and runtime into an SDK checkout
```

The Pocket images of release 1.3.0 are built with:

```bash
make build VARIANT=os20 OS20_OPTIMIZED=1 AUDIO_BANK=1 FASTPATH=1 SDRAM_158=1 LINK_GBA=1            # ScummVM
make build VARIANT=os20 OS20_OPTIMIZED=1 AUDIO_BANK=1 FASTPATH=1 SDRAM_158=1 BLIT2D=1 \
    LINK_GBA=1 LINK_CABLE=2                                                                        # Diablo
make build VARIANT=os25 OS25_OPTIMIZED=1 AUDIO_BANK=1 FASTPATH=1 SDRAM_160=1 LINK_GBA=1
make build VARIANT=os30 OS30_OPTIMIZED=1 AUDIO_BANK=1 FASTPATH=1 SDRAM_158=1 GPU_FLOW=1 \
    BLEND_FLOW=1 ANALOGIZER_VGA=1 DOCK_INPUT=1 ANALOGIZER_PS2=1 TEX_BILINEAR=1 \
    LINK_GBA=1 LINK_CABLE=2
```

os20 and os30 run at 95 MHz with the SDRAM at 158.3 MHz, os25 runs at 100 MHz
with the SDRAM at 160 MHz. `SDRAM_142=1` in place of these options builds the
95/142.5 MHz images of release 1.1.0.

os30 is one image for Quake, Quake II, Half-Life and Super Mario 64. `TEX_BILINEAR=1`
adds the bilinear texture filter and dithering of shaded colours, `DOCK_INPUT=1`
keyboard and mouse at the dock, `ANALOGIZER_VGA=1` and `ANALOGIZER_PS2=1` video
and one PlayStation pad or a PS/2 keyboard and mouse at the Analogizer.

`LINK_GBA=1` adds the link port for a ChisLink. The OS drives it: an Xbox Wireless
Controller becomes player 1, and games send and receive UDP packets through
`of_udp.h`. `LINK_CABLE=2` adds Game Boy Advance link cables (two Pockets)
and Wireless Adapters (two to four); the same UDP calls work over them.
A firmware of our own for the ChisLink, which keeps Wi-Fi and controller connected
at the same time, is in [src/chislink](src/chislink/README.md).

The boot ROM holds no address of the OS that can move, so a later `os.bin` runs
with these images as long as the boot ROM stays the same (`make check-rom-stable` in
`src/firmware/os`). It refuses an `os.bin` that does not belong to it.

The SDRAM pins miss the calculated worst-case timing at all of these speeds.
The clock phase comes from memory tests on one Pocket at 142.5 and 158.3 MHz;
at 160 MHz it is the one measured at 158.3 MHz. Other units may not run
reliably at them. Without the SDRAM option the SDRAM runs at 95 MHz.

`make use-mister` or `make use-os30` sets a sticky default; `make` lists all
goals.

See [Pocket audio](src/fpga/targets/pocket/AUDIO.md) for the optional
compact mixer, immutable sample cache and audio regression tests.

## Retained Quake2 release

The supported Quake2 I64 release is a frozen, hardware-tested app/core pair,
separate from the general development source tree:

```bash
python3 tools/core_release.py verify
python3 tools/core_release.py export  # new build/releases/os30-quake2/
python3 tools/core_release.py stage   # new build/releases/os30-quake2-sources/
```

The [profile instructions](release/os30-quake2/README.txt) include the exact
sources, binary hashes, licenses and complete 30-seed timing evidence.
Seed 16 estimates **90.69 MHz**, with the clock configured at 100 MHz; this
does **not** establish 100 MHz timing closure. The slower I32 cache cut and
the I64 RAM repack that failed the >90 MHz sweep are excluded.

Use Quake2's approved release targets with this core. Keep SM64's separately
tested core. Generic `make build`, `make package` and `make sdk` operate on
the development tree and do not reproduce these specialized release pairs.
No release-profile command writes to an SD card or publishes a release.

See [os20/os25 qualification](release/OS20-OS25.txt) for the faster os20 divider,
the retained os25 build, rejected trials and scoped SDK update instructions.

## Acknowledgments

VexiiRiscv (SpinalHDL, Charles Papon), musl libc, Analogizer and SNAC
reference (RndMnkIII), openFPGA (Analogue), MiSTer framework (MiSTer-devel,
Sorgelig), FatFs (ChaN).
