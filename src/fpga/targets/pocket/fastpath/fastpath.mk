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
