# Opt-in profile on top of the optimized 95 MHz profiles: FASTPATH=1.
#   make build VARIANT=os20 OS20_OPTIMIZED=1 AUDIO_BANK=1 QPROCS=4 FASTPATH=1
#   make build VARIANT=os25 OS25_OPTIMIZED=1 AUDIO_BANK=1 QPROCS=4 FASTPATH=1
#   make build VARIANT=os30 OS30_OPTIMIZED=1 AUDIO_BANK=1 QPROCS=4 FASTPATH=1
# Without FASTPATH nothing changes: the release build keeps its CPU, macros, seed and image name.
# This file is not in variants/ because every variants/*.mk counts as a variant.
ifneq ($(filter $(VARIANT),os20 os25 os30),$(VARIANT))
$(error FASTPATH=1 is made for os20, os25 and os30)
endif
ifneq ($(if $(filter os20,$(VARIANT)),$(OS20_OPTIMIZED),$(if $(filter os25,$(VARIANT)),$(OS25_OPTIMIZED),$(OS30_OPTIMIZED))),1)
$(error FASTPATH=1 needs the optimized profile of $(VARIANT))
endif
ifeq ($(filter INCLUDE_CLK95,$(DEFS)),)
$(error FASTPATH=1 requires the standard 95 MHz clocks)
endif

# CPU: configs/<variant>_fastpath.cfg, then one exact patch on the generated netlist (timing of the
# fetch, forwarding, predictor and float paths; on os25 and os30 also uncached stores that do not wait).
include fastpath/cpu-hashes.mk
VEXII_CFG          := $(VARIANT)_fastpath
CPU_TIMING_PATCH   := $(VEXII_DIR)/../$(VARIANT)-fastpath-timing.patch
TIMING_CPU_IN_SHA  := $(FASTPATH_CPU_IN_$(VARIANT))
TIMING_CPU_OUT_SHA := $(FASTPATH_CPU_OUT_$(VARIANT))
JOB                := $(VARIANT)-fastpath
BITSTREAM          := $(VARIANT)f
SEED_FILE          := seeds/$(VARIANT)-fastpath.seed
# Keep the two SDRAM clocks on the clock lines the shipped fits use.
PROFILE_QSF        += fastpath/clocks.qsf

# The hooks for the options below. Without this macro the sources read exactly as in the release, so the
# release images come out bit by bit the same. The options do not work without it.
DEFS += INCLUDE_FASTPATH
# SDRAM path: a READ is sent while the data of the last one still arrives, the CPU port has two reads
# on their way and collects writebacks, and two register stages between the slave and the pins are gone.
DEFS += INCLUDE_SDRAM_OVERLAP INCLUDE_CPU_PORT2 INCLUDE_SDRAM_FASTCMD
# The CPU needs this one: line reads that start at the missing word and wrap.
DEFS += INCLUDE_LINE_WRAP
# Timing only: data registers without reset, precomputed GPU stall terms, shorter texture cache, render
# cache, span, command and SDRAM controller paths. A GPU fence takes one cycle more, everything else keeps
# its cycles.
DEFS += INCLUDE_DATA_NO_RESET INCLUDE_GPU_STALL_REGS INCLUDE_SHORT_PATHS INCLUDE_SHORT_PATHS2 INCLUDE_SDRAM_TIMING
# Area only: small queues in MLABs, one register instead of two at the data slot and CRAM0 crossings, one
# scanner for the controller words.
DEFS += INCLUDE_LEAN_QUEUES INCLUDE_LEAN_CDC INCLUDE_LEAN_INPUT
ifeq ($(VARIANT),os20)
# Same results and cycles, shorter compare paths (os25 and os30 have it already).
DEFS += INCLUDE_Z_COMPARE_PARALLEL
else
# Uncached stores go into the port's queue and the CPU does not wait for the answer. The CPU patches of
# os25 and os30 rely on it. Diablo gains nothing from it.
DEFS += INCLUDE_IO_POST
# Words that the CPU appends to the GPU command ring go from that queue straight to the GPU, one per
# cycle, instead of one AXI write of about four cycles each.
DEFS += INCLUDE_RING_PUSH
endif
ifneq ($(VARIANT),os25)
# The CPU writes lines back with only a part of their bytes: do not send groups of words without any.
DEFS += INCLUDE_WR_TRIM
endif
ifeq ($(VARIANT),os30)
# io_sdram latches write data at dispatch (os25 has this already). The CPU has two refill and two
# writeback slots, so its cache transactions need their IDs.
DEFS += INCLUDE_SDRAM_WRITE_PIPE OS30_CPU_IDS
# 32 posted GPU writes; a waiting CPU read goes before a write group while the queue has room.
DEFS += GPU_WQ_ENTRIES=32 INCLUDE_GPU_WQ_YIELD
# A clear that the program marks as "depth buffer, only the GPU reads it" (of_gpu_clear_rect_flags) sets one bit per line
# in the render cache instead of writing 150 KB to the SDRAM and reading it back. Unmarked clears work as before.
DEFS += INCLUDE_RC_FAST_CLEAR
# Shorter waits in the GPU. The pictures stay the same. A program that uses the screen tint looks at bit 22 of GPU_STATUS.
DEFS += INCLUDE_GPU_FASTPATH
# Screen tint: one constant colour mixed into every pixel while it is drawn (0x60, control bit 6).
DEFS += INCLUDE_SCREEN_TINT
# Render cache: a new line is marked empty in four clocks and during the write back of the old one, a read goes to the
# SDRAM before the old line is written back, and a depth read passes older writes to other addresses.
DEFS += INCLUDE_RC_QUICK_CLEAR INCLUDE_RC_EARLY_FILL INCLUDE_RC_READ_FIRST INCLUDE_GPU_READ_PASS
# Texture memory: a request reaches the pins in the same clock, a word leaves as soon as its second half is there, and more
# pixels can wait in front of the texture stage. The signals at the pins stay as they were.
DEFS += INCLUDE_TEX_FAST_START INCLUDE_TEX_FAST_DATA INCLUDE_TEX_QUEUE_DEEP
# Before the first pixel: overlapped vertex transform, vertex words straight into the vertex memory, overlapped triangle
# setup that starts early and prepares the first span, edge slopes only for edges with rows, and both perspective points of
# a span one clock apart.
DEFS += INCLUDE_GEOM_PIPE INCLUDE_VTX_THROUGH INCLUDE_DERIVE_PIPELINE INCLUDE_TRI_EARLY INCLUDE_SPAN_EARLY
DEFS += INCLUDE_EW_SKIP_ZEROS INCLUDE_EW_EARLY INCLUDE_PERSP_PAIR
endif

# Sprite blitter for the Diablo port (common/blit2d.v): BLIT2D=1 in addition to FASTPATH=1, own image (os20bab with the
# audio bank) and own seed.
#   make build VARIANT=os20 OS20_OPTIMIZED=1 AUDIO_BANK=1 QPROCS=4 FASTPATH=1 BLIT2D=1
# It uses the memory port of the GPU while the GPU is idle. Programs that do not know it run as before.
ifeq ($(BLIT2D),1)
ifneq ($(VARIANT),os20)
$(error BLIT2D=1 is made for os20)
endif
JOB         := os20-blit
BITSTREAM   := os20b
SEED_FILE   := seeds/os20-blit.seed
PROFILE_QSF += fastpath/blit2d.qsf
# Its writes are short groups: 16 posted ones, data latched at dispatch, and a waiting CPU read goes first.
DEFS += INCLUDE_BLIT2D INCLUDE_SDRAM_WRITE_PIPE GPU_WQ_ENTRIES=16 INCLUDE_GPU_WQ_YIELD
endif

# SDRAM and its controller at 142.5 MHz, CPU and GPU stay at 95 MHz (3:2, one PLL). SDRAM_142=1 in addition to FASTPATH=1,
# on os20 with or without BLIT2D=1.
#   make build VARIANT=os30 OS30_OPTIMIZED=1 AUDIO_BANK=1 QPROCS=4 FASTPATH=1 SDRAM_142=1
#   make build VARIANT=os25 OS25_OPTIMIZED=1 AUDIO_BANK=1 QPROCS=4 FASTPATH=1 SDRAM_142=1
#   make build VARIANT=os20 OS20_OPTIMIZED=1 AUDIO_BANK=1 QPROCS=4 FASTPATH=1 SDRAM_142=1 BLIT2D=1
# The logic closes timing. The memory pins cannot be signed off on paper at this rate, so the timing report shows them as
# failed. Clock phase and read point (fastpath/sdram142.qsf) come from a 30 minute test on one Pocket, where 29 of 48
# phases had no errors.
ifeq ($(SDRAM_142),1)
JOB         := $(VARIANT)$(if $(filter 1,$(BLIT2D)),-blit)-sdram142
BITSTREAM   := $(BITSTREAM:f=)m
SEED_FILE   := seeds/$(JOB).seed
PROFILE_QSF := $(filter-out fastpath/clocks.qsf,$(PROFILE_QSF)) fastpath/sdram142.qsf
# Timing only: shorter SDRAM controller paths and a register behind the line address product of the picture output (one
# clock more per line).
DEFS += INCLUDE_SDRAM_SHORT INCLUDE_SCAN_CALC_PIPE
ifeq ($(VARIANT),os30)
PROFILE_QSF += fastpath/sdram142-area.qsf
# Timing only: more short controller paths, and the burst length of the render cache from its own register.
DEFS += INCLUDE_SDRAM_SHORT2 INCLUDE_RC_FIRST_LEN
# The fitter aims for 0.3 ns more than needed on the SDRAM clock and half of it on the CPU clock (core_constraints.sdc).
DEFS += OS30_FIT_MARGIN_PS=300
else
# The controller of os30 has the read and clock options for this rate.
PROFILE_SOURCE_MAP := fastpath/sdram142.sources
endif
ifeq ($(BLIT2D),1)
# os20 is almost full with the blitter: area settings, and no counter for short picture fetches (it only prints a warning).
PROFILE_QSF += fastpath/sdram142-area.qsf
DEFS += EXCLUDE_SCANOUT_DIAG
endif
# For the boot screen.
MEM_CLK_KHZ := 142500
endif

# The next steps, the images of release 1.1.1. The memory controller waits exactly as long as the chip needs.
#   SDRAM_158=1: SDRAM at 158.33 MHz, CPU and GPU at 95 MHz (5:3). os20 with or without BLIT2D=1, and os30 with GPU_FLOW=1.
#   SDRAM_160=1: SDRAM at 160 MHz, CPU and GPU at 100 MHz (8:5). os25.
#   make build VARIANT=os20 OS20_OPTIMIZED=1 AUDIO_BANK=1 QPROCS=4 FASTPATH=1 SDRAM_158=1
#   make build VARIANT=os20 OS20_OPTIMIZED=1 AUDIO_BANK=1 QPROCS=4 FASTPATH=1 SDRAM_158=1 BLIT2D=1
#   make build VARIANT=os25 OS25_OPTIMIZED=1 AUDIO_BANK=1 QPROCS=4 FASTPATH=1 SDRAM_160=1
#   make build VARIANT=os30 OS30_OPTIMIZED=1 AUDIO_BANK=1 QPROCS=4 FASTPATH=1 SDRAM_158=1 GPU_FLOW=1
#   ... SDRAM_158=1 GPU_FLOW=1 BLEND_FLOW=1: the os30 image of Quake 2 1.1.1, faster see-through surfaces
# As at 142.5 MHz the logic closes timing and the memory pins cannot be signed off on paper. Clock phase and read point at
# 158.33 MHz (fastpath/sdram158.qsf) come from a 61 minute test on one Pocket without errors, where 33 of 48 phases passed.
# 160 MHz uses the same setting, moved to the shorter clock; it was not measured on its own.
SDRAM_FAST := $(if $(filter 1,$(SDRAM_158)),158)$(if $(filter 1,$(SDRAM_160)),160)
ifneq ($(SDRAM_FAST),)
ifneq ($(filter 1,$(SDRAM_142)),)
$(error Choose one of SDRAM_142=1, SDRAM_158=1 and SDRAM_160=1)
endif
ifeq ($(filter os20-158 os25-160 os30-158-1,$(VARIANT)-$(SDRAM_FAST)$(if $(filter os30,$(VARIANT)),-$(GPU_FLOW))),)
$(error SDRAM_158=1 is made for os20 and for os30 with GPU_FLOW=1, SDRAM_160=1 for os25)
endif
ifeq ($(BLEND_FLOW),1)
ifneq ($(VARIANT),os30)
$(error BLEND_FLOW=1 is made for os30)
endif
endif
JOB         := $(VARIANT)$(if $(filter 1,$(BLIT2D)),-blit)$(if $(filter 1,$(BLEND_FLOW)),-blend)-sdram$(SDRAM_FAST)
BITSTREAM   := $(BITSTREAM:f=)x
SEED_FILE   := seeds/$(JOB).seed
PROFILE_QSF := $(filter-out fastpath/clocks.qsf,$(PROFILE_QSF)) fastpath/sdram$(SDRAM_FAST).qsf fastpath/sdram-capture.qsf
# Timing only: shorter controller paths, a register behind the line address product of the picture output. INCLUDE_SDRAM_REF_WAIT
# is a repair: a refresh leaves the last opened row its minimum time (tRAS).
DEFS += INCLUDE_SDRAM_SHORT INCLUDE_SCAN_CALC_PIPE INCLUDE_SDRAM_SHORT2 INCLUDE_SDRAM_REF_WAIT INCLUDE_SDRAM_SHORT3
ifeq ($(VARIANT),os30)
PROFILE_QSF += fastpath/sdram142-area.qsf
DEFS += INCLUDE_SDRAM_SHORT4 INCLUDE_RC_FIRST_LEN
ifeq ($(BLEND_FLOW),1)
# See-through surfaces in less time: the pixel underneath is looked up earlier, its line is read ahead into a second window, and
# reading passes writes to other lines. Same picture. INCLUDE_TIMING_158 is timing only: copies of registers, two clocks more
# per picture line for its address.
DEFS += INCLUDE_BLEND_EARLY INCLUDE_BLEND_PASS INCLUDE_BLEND_PREFINISH INCLUDE_BLEND_RESTART INCLUDE_BLEND_READAHEAD
DEFS += BLEND_NO_WAITLOOK INCLUDE_TIMING_158 OS30_FIT_MARGIN_PS=500 OS30_FIT_HOLD_PS=180
else
DEFS += OS30_FIT_MARGIN_PS=300 OS30_FIT_HOLD_PS=60
endif
# Texture filter: a program can have the texel position of a pixel moved by up to half a texel in a fixed 4x4 pattern, where a
# texel covers more than one pixel (bit 1 of the texture route register, off after reset).
DEFS += INCLUDE_TEX_DITHER TEX_DITHER_4X4 TEX_DITHER_MAG
else
PROFILE_SOURCE_MAP := fastpath/sdram142.sources
# No counter for short picture fetches (it only prints a warning).
DEFS += EXCLUDE_SCANOUT_DIAG
endif
ifeq ($(VARIANT),os20)
# Timing only: the request flag of the controller does not wait for the next state, and the line address of the picture output
# gets another register. The fitter aims for more room.
DEFS += INCLUDE_SDRAM_REQ_FLAG INCLUDE_SCAN_CALC_PIPE2
ifeq ($(BLIT2D),1)
# The Diablo port does not use the 3D unit: left out, for room. HW_FEATURES says so.
DEFS += EXCLUDE_GPU INCLUDE_SDRAM_STATE_COPY
DEFS += OS30_FIT_MARGIN_PS=62.5 OS30_FIT_MARGIN_CPU_PS=500 OS30_FIT_HOLD_PS=60
else
DEFS += OS30_FIT_MARGIN_PS=500 OS30_FIT_HOLD_PS=120
endif
endif
ifneq ($(VARIANT),os20)
# CPU: a conditional branch does not wait for a load or multiplication in front of it, it compares two stages later.
CPU_TIMING_PATCH  := $(VEXII_DIR)/../$(VARIANT)-latebranch-timing.patch
TIMING_CPU_OUT_SHA := $(LATEBRANCH_CPU_OUT_$(VARIANT))
endif
ifeq ($(SDRAM_FAST),160)
DEFS := $(filter-out INCLUDE_CLK95,$(DEFS))
endif
# For the boot screen.
MEM_CLK_KHZ := $(if $(filter 158,$(SDRAM_FAST)),158333,160000)
endif

# The next step of the os30 GPU and its way to the memory: GPU_FLOW=1 in addition to SDRAM_142=1, own image (os30nab with the
# audio bank) and own seed.
#   make build VARIANT=os30 OS30_OPTIMIZED=1 AUDIO_BANK=1 QPROCS=4 FASTPATH=1 SDRAM_142=1 GPU_FLOW=1
# Programs run on it as before. What a program must ask for has a bit in GPU_STATUS (23 to 25, see of_gpu.h).
# Tests: make gpu-flow-os30 arb-write-soak in src/fpga/test.
ifeq ($(GPU_FLOW),1)
ifneq ($(VARIANT)$(filter 1,$(SDRAM_142) $(SDRAM_158)),os301)
$(error GPU_FLOW=1 is made for os30 with SDRAM_142=1 or SDRAM_158=1)
endif
ifeq ($(SDRAM_142),1)
JOB         := os30-flow
BITSTREAM   := os30n
SEED_FILE   := seeds/os30-flow.seed
endif
# Repairs: the light of a pixel stops at the end of its range (it wrapped: single bright pixels on polygon edges), and a
# refresh leaves the last opened row its minimum time (tRAS).
DEFS += INCLUDE_LIGHT_CLAMP INCLUDE_SDRAM_REF_WAIT
# Render cache: a word in every clock when colour and depth take turns, an old line is copied aside and written in the
# background, and a new line starts with the word that is wanted.
DEFS += INCLUDE_Z_TURN INCLUDE_WRITE_FLOW INCLUDE_RC_WB_BUFFER INCLUDE_RC_FILL_WRAP
# Arbiter: whole cache lines in one burst, and a write ends its grant with its last word instead of its answer.
DEFS += INCLUDE_WQ_LINES INCLUDE_WR_OVERLAP
# Spans that write depth without a test get the look-ahead of the others, and the next span of a triangle takes over sooner.
DEFS += INCLUDE_ZWO_LOOKAHEAD INCLUDE_Z_SOURCE_FLOW INCLUDE_SPAN_QUICK
# Marked depth clears up to 640x480 (GPU_STATUS bit 24).
DEFS += INCLUDE_RC_LARGE_CLEAR
# Shorter vertex, triangle and fragment commands (bit 23). Timing only: the half word for the depth compare is chosen one
# stage earlier.
DEFS += INCLUDE_GEOM_SHORT INCLUDE_Z_HALF_SAMPLE
# Textures with one byte per texel and a palette behind the texture cache (bit 25).
DEFS += INCLUDE_TEX_PALETTE
# Room for all of it, same clocks: what a pixel carries waits in one memory instead of seven stages of registers, and the
# corner values of a triangle stay in the vertex memory.
DEFS += INCLUDE_PIPE_LEAN INCLUDE_TRI_LEAN
# Up to 15 rows of a triangle are prepared ahead of its pixels, and the next triangle is read and set up beside them.
DEFS += INCLUDE_ROW_FLOW INCLUDE_TRI_AHEAD
# Blended pixels read and mix ahead, four words of the picture at a time; light texels are answered during a base texture fill.
DEFS += INCLUDE_BLEND_AHEAD INCLUDE_CB_WINDOW4 INCLUDE_TEX_HUM INCLUDE_TEX_B_FIRST
endif
# Analogizer on os30: the 640x480 picture for a VGA monitor and one PlayStation pad. ANALOGIZER_VGA=1 in addition to
# SDRAM_158=1 GPU_FLOW=1 BLEND_FLOW=1, own image (os30v) and own seed. No TV modes, no other controllers.
# Tests: make psx-pad vga-pins in src/fpga/test.
ifeq ($(ANALOGIZER_VGA),1)
ifneq ($(VARIANT)$(filter 1,$(SDRAM_158))$(filter 1,$(BLEND_FLOW)),os3011)
$(error ANALOGIZER_VGA=1 is made for os30 with SDRAM_158=1 GPU_FLOW=1 BLEND_FLOW=1)
endif
JOB         := os30-vga-sdram158
BITSTREAM   := os30v
SEED_FILE   := seeds/os30-vga-sdram158.seed
PROFILE_QSF += fastpath/analogizer-vga.qsf
DEFS += INCLUDE_ANALOGIZER_VGA
endif
# Keyboard and mouse at the dock on os30: DOCK_INPUT=1 in addition to SDRAM_158=1 GPU_FLOW=1 BLEND_FLOW=1, with or without
# ANALOGIZER_VGA=1. The dock sends them as controllers 3 and 4. All four controllers then wait in one small memory, which
# takes the place of the registers of 1 and 2.
ifeq ($(DOCK_INPUT),1)
ifneq ($(VARIANT)$(filter 1,$(SDRAM_158))$(filter 1,$(BLEND_FLOW)),os3011)
$(error DOCK_INPUT=1 is made for os30 with SDRAM_158=1 GPU_FLOW=1 BLEND_FLOW=1)
endif
JOB         := $(if $(filter 1,$(ANALOGIZER_VGA)),os30-vga-dock-sdram158,os30-dock-sdram158)
BITSTREAM   := $(if $(filter 1,$(ANALOGIZER_VGA)),os30w,os30k)
SEED_FILE   := seeds/$(JOB).seed
DEFS += INCLUDE_PAD_MEM
endif
# A PS/2 keyboard and mouse on the Analogizer's controller port in place of the pad, chosen in the menu (0x14): ANALOGIZER_PS2=1
# in addition to ANALOGIZER_VGA=1 DOCK_INPUT=1. The OS must have targets/pocket/ps2.c.
ifeq ($(ANALOGIZER_PS2),1)
ifneq ($(filter 1,$(ANALOGIZER_VGA))$(filter 1,$(DOCK_INPUT)),11)
$(error ANALOGIZER_PS2=1 needs ANALOGIZER_VGA=1 DOCK_INPUT=1)
endif
JOB         := os30-vga-dock-ps2-sdram158
BITSTREAM   := os30p
SEED_FILE   := seeds/$(JOB).seed
PROFILE_QSF += fastpath/analogizer-ps2.qsf
DEFS += INCLUDE_ANALOGIZER_PS2
endif
# Bilinear texture filter and dithering of shaded colours: TEX_BILINEAR=1 in addition to all of the options above, own seed.
# Bit 1 of the texture route register (off after reset) switches both on; it is the bit of the dithered filter it replaces.
# Quartus once removed registers of the filter although the source was right: compare the removed registers and the memory
# widths in the synthesis report with those of the last release before an image goes on a Pocket.
ifeq ($(TEX_BILINEAR),1)
ifneq ($(filter 1,$(ANALOGIZER_PS2)),1)
$(error TEX_BILINEAR=1 needs ANALOGIZER_VGA=1 DOCK_INPUT=1 ANALOGIZER_PS2=1)
endif
JOB         := os30-vga-dock-ps2-sdram158-bilinear
BITSTREAM   := os30b
SEED_FILE   := seeds/$(JOB).seed
DEFS += INCLUDE_TEX_BILINEAR INCLUDE_OUT_DITHER
# The CPU of this image: the late branch as above and two shorter paths.
CPU_TIMING_PATCH   := $(VEXII_DIR)/../os30-bilinear-timing.patch
TIMING_CPU_OUT_SHA := $(BILINEAR_CPU_OUT_os30)
endif
# GBA-style link port, for a ChisLink: LINK_GBA=1 in addition to the options of the release images, own image and own seed.
# HW_FEATURES does not announce it: the OS driver (hal/chislink.c) finds it by bit 8 of its status word.
#   make build VARIANT=os20 OS20_OPTIMIZED=1 AUDIO_BANK=1 FASTPATH=1 SDRAM_158=1 LINK_GBA=1            (os20l, ScummVM)
#   make build VARIANT=os20 OS20_OPTIMIZED=1 AUDIO_BANK=1 FASTPATH=1 SDRAM_158=1 BLIT2D=1 LINK_GBA=1   (os20bl, Diablo)
#   make build VARIANT=os25 OS25_OPTIMIZED=1 AUDIO_BANK=1 FASTPATH=1 SDRAM_160=1 LINK_GBA=1
#   make build VARIANT=os30 OS30_OPTIMIZED=1 AUDIO_BANK=1 FASTPATH=1 SDRAM_158=1 GPU_FLOW=1 BLEND_FLOW=1 ANALOGIZER_VGA=1 \
#     DOCK_INPUT=1 ANALOGIZER_PS2=1 TEX_BILINEAR=1 LINK_GBA=1
# LINK_CABLE=1 on top adds what a normal link cable between two Pockets needs: this side can make the clock, data on SD.
# LINK_CABLE=2: also faster clocks, a ready signal through three and four Pockets, and what a GBA wireless adapter needs.
# Test: make link-gba in src/fpga/test.
ifeq ($(LINK_GBA),1)
ifeq ($(filter os20-158- os25-160- os30-158-1,$(VARIANT)-$(SDRAM_FAST)-$(TEX_BILINEAR)),)
$(error LINK_GBA=1 is made for os20 with SDRAM_158=1, os25 with SDRAM_160=1 and os30 with TEX_BILINEAR=1)
endif
JOB         := $(JOB)-link
BITSTREAM   := $(VARIANT)$(if $(filter 1,$(BLIT2D)),b)l
SEED_FILE   := seeds/$(JOB).seed
PROFILE_QSF += fastpath/link-gba.qsf
DEFS += INCLUDE_LINK_GBA
ifeq ($(VARIANT),os25)
# None of 99 layouts of os25 with the port met timing. Timing only, same results: the picture address (one clock more per line),
# volume times gain in the mixer (one clock more per voice), the lengths of the GPU's write bursts, and the queues and compares
# in front of the SDRAM controller, as on os30.
DEFS += INCLUDE_SCAN_CALC_PIPE2 INCLUDE_MIX_GAIN_STEP INCLUDE_GPU_LINK_QUEUE INCLUDE_SDRAM_SHORT4
# Room that the fitter aims for (core_constraints.sdc), for example LINK_FIT="OS30_FIT_MARGIN_PS=200 OS30_FIT_HOLD_PS=40".
DEFS += $(LINK_FIT)
endif
# The Diablo image has no GPU and already has the longer picture address: it takes the other two.
ifeq ($(VARIANT)$(filter 1,$(BLIT2D)),os201)
DEFS += INCLUDE_MIX_GAIN_STEP INCLUDE_SDRAM_SHORT4
endif
ifeq ($(LINK_CABLE),1)
JOB  := $(JOB)-cable
DEFS += INCLUDE_LINK_CABLE
endif
ifeq ($(LINK_CABLE),2)
JOB  := $(JOB)-cable2
DEFS += INCLUDE_LINK_CABLE INCLUDE_LINK_CABLE_FAST
endif
else ifneq ($(filter 1 2,$(LINK_CABLE)),)
$(error LINK_CABLE needs LINK_GBA=1)
endif
