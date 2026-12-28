#------------------------------------------------------------------------------
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileType: SOURCE
# SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
#------------------------------------------------------------------------------

# openfpgaOS — Analogue Pocket Build System
#
# Quick start:
#   make full     Full build: cpu → bootloader → os → build
#   make help     Show all targets (also the default)

# ── Configuration ────────────────────────────────────────────────────
PROJECT    = ap_core
TARGET     = pocket
FW_DIR     = ../../../firmware/os
VEXII_DIR  = ../../vendor/vexriscv/VexiiRiscv
# Per-variant CPU netlist (generated separately): VexiiRiscv_os25.v / _os30.v.
# VEXII_CFG names the CPU config (configs/<cfg>.cfg → VexiiRiscv_<cfg>.v).  It
# is the variant unless a variant profile selects another one (os30 Half-Life:
# os30_c1a) — VARIANT, the seed, the qsf and the bitstream name do not change.
VEXII_CFG ?= $(VARIANT)
VEXII_OUT  = $(VEXII_DIR)/VexiiRiscv_$(VEXII_CFG).v
# A profile may derive a job-local file from the generated CPU.
PROJECT_CPU ?= $(VEXII_OUT)
TEST_DIR   = ../../test
ROOT_DIR   = ../../../..
RELEASE_DIR = $(ROOT_DIR)/build/pocket/Cores/ThinkElastic.openfpgaOS
ASSETS_DIR  = $(ROOT_DIR)/build/pocket/Assets/openfpgaos/common
TOOLS_DIR   = $(ROOT_DIR)/tools
REVERSE_BITS = $(TOOLS_DIR)/reverse_bits

# ── Variant registry + resolution (defined early: used by rules below) ──
# Variants are AUTO-DISCOVERED from variants/<name>.mk — adding one is a
# file drop, no Makefile edits (see the registry block further down).
VARIANTS := $(sort $(patsubst variants/%.mk,%,$(wildcard variants/*.mk)))
DEFAULT_VARIANT := os25

# VARIANT resolution, highest priority first:
#   1. command line:  make build VARIANT=os30
#   2. environment:   export VARIANT=os30
#   3. .variant file: make use-os30 at the repo root (gitignored, sticky)
#   4. fallback:      $(DEFAULT_VARIANT)
# The sticky .variant is SOFT — it applies only when it names one of THIS
# target's variants (so a sticky pocket variant never breaks a mister
# build); an explicit VARIANT=<unknown> is a hard error (validated below).
STICKY_VARIANT := $(strip $(shell cat $(ROOT_DIR)/.variant 2>/dev/null))
ifeq ($(strip $(VARIANT)),)
override VARIANT := $(if $(filter $(STICKY_VARIANT),$(VARIANTS)),$(STICKY_VARIANT),$(DEFAULT_VARIANT))
endif
# Fail loudly on an unknown VARIANT (the old ifeq/else silently built os25).
$(if $(filter $(VARIANT),$(VARIANTS)),,$(error Unknown VARIANT '$(VARIANT)' — known variants: $(VARIANTS)))

# The variant's module list (see "Adding a variant" further down).  Included
# here, ahead of every rule, because a variant profile may select its CPU
# config (VEXII_CFG) and that names the $(VEXII_OUT) rule target below.
DEFS :=
include variants/$(VARIANT).mk
# Bank caching builds on the compact mixer. Compact alone is the smaller
# alternative for os20/os25 and is already selected by standard os30.
ifeq ($(AUDIO_BANK),1)
DEFS += INCLUDE_AUDIO_MIXER_BANK
AUDIO_PROFILE := audio
else ifeq ($(AUDIO_COMPACT),1)
ifeq ($(filter INCLUDE_AUDIO_MIXER_COMPACT,$(DEFS)),)
DEFS += INCLUDE_AUDIO_MIXER_COMPACT
AUDIO_PROFILE := compact
endif
endif
# Opt-in: shorter memory path and the CPU for it, on top of the optimized profiles.
ifeq ($(FASTPATH),1)
include fastpath/fastpath.mk
else ifneq ($(filter 1,$(SDRAM_142) $(SDRAM_158) $(SDRAM_160)),)
$(error SDRAM_142=1, SDRAM_158=1 and SDRAM_160=1 need FASTPATH=1)
else ifeq ($(BLIT2D),1)
$(error BLIT2D=1 needs FASTPATH=1)
else ifeq ($(GPU_FLOW),1)
$(error GPU_FLOW=1 needs FASTPATH=1)
endif
VARIANT_DEFS := $(DEFS)

# os20 and os25 have distinct generated forwarding and predictor logic.
# Apply only the patch for the selected CPU to a private build copy.
ifneq ($(CPU_TIMING_PATCH),)
JOB ?= $(VARIANT)-optimized
BITSTREAM ?= $(VARIANT)opt
SEED_FILE ?= seeds/$(VARIANT)-optimized.seed
PROJECT_CPU = $(BDIR)/VexiiRiscv_$(VARIANT)_timing.v
endif

# JOB names the build INSTANCE.  Defaults to the variant (so `make build
# VARIANT=os30` → bld/os30), but a parallel seed search assigns distinct jobs
# (e.g. JOB=os30-s7) so MANY builds of the SAME variant get separate bld/<job>/
# dirs and never collide.  SEED can be overridden per job on the command line.
# BDIR/QOUT give each job its OWN db/ + output_files/ so builds share zero
# writable paths (concurrent-safe).
ifneq ($(AUDIO_PROFILE),)
# Keep audio builds, sweep winners and bitstreams separate from both the
# standard and optimized CPU/GPU projects. Start with the parent seed.
JOB := $(or $(JOB),$(VARIANT))-$(AUDIO_PROFILE)
BITSTREAM := $(or $(BITSTREAM),$(VARIANT))$(if $(filter audio,$(AUDIO_PROFILE)),ab,ac)
AUDIO_PARENT_SEED := $(or $(SEED_FILE),seeds/$(VARIANT).seed)
SEED_FILE := $(basename $(AUDIO_PARENT_SEED))-$(AUDIO_PROFILE).seed
endif
JOB ?= $(VARIANT)
BDIR := bld/$(JOB)
QOUT := $(BDIR)/output_files

# ── Quartus 25.1: containerized for EVERY invocation ─────────────────
# Full compiles always run via tools/quartus-container.sh (that isolation is
# what lets build-all/sweep fan out — never add a host build path back).  The
# lighter single-tool steps (firmware MIF patch, check, report FULL) go
# through the same container in exec mode via $(QRUN), so no step ever mixes
# a host Quartus into container-built artifacts.  USE_QUARTUS_CONTAINER=0
# falls back to a host install at $(QUARTUS) for THOSE steps only; `program`
# (JTAG over USB) always uses the host install — a container can't own the
# USB Blaster.
USE_QUARTUS_CONTAINER ?= 1
QUARTUS ?= /home/alberto/altera_lite/25.1std/quartus/bin
ifeq ($(USE_QUARTUS_CONTAINER),1)
QRUN = bash $(ROOT_DIR)/tools/quartus-container.sh "$(CURDIR)/$(BDIR)"
# report.sh cd's into the build dir before invoking $QRUN — absolute path.
# NO embedded quotes: report.sh expands $QRUN unquoted (word-splitting only,
# no quote removal), so quoted args would reach the script with literal
# quote characters.  Repo paths contain no spaces.
REPORT_QRUN = bash $(abspath $(TOOLS_DIR))/quartus-container.sh $(CURDIR)/$(BDIR)
else
export PATH := $(QUARTUS):$(PATH)
QRUN = cd $(BDIR) &&
REPORT_QRUN =
endif

# ── Colors ───────────────────────────────────────────────────────────
ifneq ($(shell tput colors 2>/dev/null),)
C_LOGO  := \033[96m
C_HEAD  := \033[1m
C_CMD   := \033[93m
C_OK    := \033[32m
C_WARN  := \033[33m
C_ERR   := \033[31m
C_DIM   := \033[2m
C_RESET := \033[0m
else
C_LOGO  :=
C_HEAD  :=
C_CMD   :=
C_OK    :=
C_WARN  :=
C_ERR   :=
C_DIM   :=
C_RESET :=
endif

# ── Default ──────────────────────────────────────────────────────────
all: help

# ── Full build ───────────────────────────────────────────────────────
# bootloader → os → build → summary. `build` itself auto-runs the cpu
# generation (file-target rule below) when VexiiRiscv.v is missing.
# Verilator tests are NOT part of a full build — run them explicitly
# via `make test` when you've changed RTL.
full: cpu bootloader os build summary

# ── Help ─────────────────────────────────────────────────────────────
help:
	@printf "$(C_LOGO)"
	@echo "  openfpgaOS — $(TARGET)"
	@printf "$(C_RESET)\n"
	@printf "  $(C_HEAD)Build:$(C_RESET)\n"
	@printf "    $(C_CMD)make $(C_CMD)full$(C_RESET)              bootloader → os → build            $(C_DIM)(~9 min)$(C_RESET)\n"
	@printf "    $(C_CMD)make $(C_CMD)build$(C_RESET)             cpu → container compile → rbf      $(C_DIM)(~7 min)$(C_RESET)\n"
	@printf "      $(C_DIM)VARIANT=$(subst $() $(),|,$(VARIANTS))  → <variant>.rbf_r (seed stored in seeds/<variant>.seed)$(C_RESET)\n"
	@printf "      $(C_DIM)current: $(VARIANT) — sticky via make use-<variant> at the repo root$(C_RESET)\n"
	@printf "    $(C_CMD)make $(C_CMD)build-all$(C_RESET)         all variants in parallel containers $(C_DIM)(~7 min)$(C_RESET)\n"
	@printf "    $(C_CMD)make $(C_CMD)firmware$(C_RESET)          bootloader → os → MIF patch        $(C_DIM)(~10 sec)$(C_RESET)\n"
	@printf "    $(C_CMD)make $(C_CMD)os$(C_RESET)                Builds os.bin                      $(C_DIM)(~5 sec)$(C_RESET)\n"
	@printf "    $(C_CMD)make $(C_CMD)clean$(C_RESET)             Remove all build artifacts\n"
	@echo ""
	@printf "  $(C_HEAD)Development:$(C_RESET)\n"
	@printf "    $(C_CMD)make $(C_CMD)test$(C_RESET)              Run Verilator test suite           $(C_DIM)(~30 sec)$(C_RESET)\n"
	@printf "    $(C_CMD)make $(C_CMD)check$(C_RESET)             RTL check (Analysis & Synthesis)   $(C_DIM)(~45 sec)$(C_RESET)\n"
	@printf "    $(C_CMD)make $(C_CMD)timing$(C_RESET)            Show Fmax and slack from last build\n"
	@printf "    $(C_CMD)make $(C_CMD)sweep$(C_RESET)             Parallel container seed search     $(C_DIM)(MAXJOBS-wide)$(C_RESET)\n"
	@printf "      $(C_DIM)VARIANT=os30 SWEEP_MIN=1 SWEEP_MAX=12 MAXJOBS=4  → seeds/<variant>.seed$(C_RESET)\n"
	@printf "    $(C_CMD)make $(C_CMD)sdk $(C_CMD)DEST=$(C_CMD)\"path\"$(C_RESET)   Sync headers + runtime to SDK repo(s)\n"
	@printf "    $(C_CMD)make $(C_CMD)program$(C_RESET)           JTAG program via USB Blaster\n"
	@echo ""
	@printf "  $(C_HEAD)Setup (one-time per machine):$(C_RESET)\n"
	@printf "    $(C_CMD)make $(C_CMD)quartus-image$(C_RESET)\n"
	@printf "      $(C_DIM)Bake Quartus into a local image so `make build` works without a host install.$(C_RESET)\n"
	@printf "      $(C_DIM)Place quartus.tar.gz at tools/docker/ first — see tools/build-quartus-image.sh.$(C_RESET)\n"
	@echo ""

# ── CPU generation (file target) ─────────────────────────────────────
# $(VEXII_OUT) = VexiiRiscv/VexiiRiscv_<cfg>.v — the SpinalHDL-generated
# top wrapper Quartus reads.  The per-variant netlist is wired into the
# generated bld/<job>/ap_core.qsf as a VERILOG_FILE (see the qsf rule below),
# so no preprocessor-macro indirection or shim is needed.  Generated by
# generate_vexii.sh invoking stock vexiiriscv.Generate. Not tracked in git —
# a fresh checkout triggers the recipe automatically the first time `make build`
# runs.  Runs in a Docker container by DEFAULT (mirrors the Quartus build
# container) so a fresh machine needs only Docker + internet — no host JDK/sbt:
# the openfpgaos-vexii image auto-builds on first use and the Scala/SpinalHDL deps
# cache in tools/.vexii-home.  Set USE_VEXII_CONTAINER=0 to use host sbt instead.
USE_VEXII_CONTAINER ?= 1

# Firmware (bootloader + os.bin) runs in a Docker container by DEFAULT — many
# hosts (notably Homebrew's riscv64-elf-gcc on macOS) ship the compiler
# without a C library, breaking `#include <string.h>` even in -ffreestanding
# mode.  The container bakes in a newlib-equipped riscv64-unknown-elf toolchain
# so the build is identical across Linux and macOS hosts.  Set
# USE_FIRMWARE_CONTAINER=0 to use the host toolchain instead.
USE_FIRMWARE_CONTAINER ?= 1
ifeq ($(USE_FIRMWARE_CONTAINER),1)
FW_MAKE = bash $(ROOT_DIR)/tools/firmware-container.sh
else
FW_MAKE = $(MAKE) -C $(FW_DIR)
endif
$(VEXII_OUT): $(VEXII_DIR)/../generate_vexii.sh \
              $(VEXII_DIR)/../retime_fetch_reads.pl \
              $(VEXII_DIR)/../retime_aligner_pc.pl \
              $(VEXII_DIR)/../factor_fetch_ready.pl \
              $(VEXII_DIR)/../retime_dcache_writes.pl \
              $(VEXII_DIR)/../retime_fpu_matches.pl \
              $(if $(filter os20 os25,$(VEXII_CFG)),$(VEXII_DIR)/../retime_int_matches.pl) \
              $(if $(filter os25,$(VEXII_CFG)),$(VEXII_DIR)/../retime_aligner_buffer.pl) \
              $(VEXII_DIR)/../retime_fetch_pipeline.pl \
              $(VEXII_DIR)/../optimize_os20_timing.pl \
              $(if $(filter os30 os30_c1a,$(VEXII_CFG)),$(VEXII_DIR)/../factor_os30_fp_rs3.pl $(VEXII_DIR)/../factor_os30_frontend.pl $(VEXII_DIR)/../os30-rvc-pipeline.patch $(VEXII_DIR)/../factor_os30_load_forward.pl $(VEXII_DIR)/../factor_os30_control_paths.pl $(VEXII_DIR)/../factor_os30_parallel_paths.pl $(VEXII_DIR)/../factor_os30_endpoint_paths.pl) \
              $(if $(filter os30_c1a,$(VEXII_CFG)),$(VEXII_DIR)/../configs/os30.cfg $(VEXII_DIR)/../factor_os30_c1a.pl $(VEXII_DIR)/../os30_c1a-factor.patch) \
              $(if $(filter os20,$(VEXII_CFG)),$(VEXII_DIR)/../os20-lsu-dispatch.patch) \
              $(if $(filter %_fastpath,$(VEXII_CFG)),$(wildcard $(VEXII_DIR)/../configs/$(VARIANT)*.cfg $(VEXII_DIR)/../$(VARIANT)-*.patch $(VEXII_DIR)/../$(VARIANT)-*.sha256 $(VEXII_DIR)/../retime_*.pl)) \
              $(VEXII_DIR)/../configs/$(VEXII_CFG).cfg \
              $(wildcard $(VEXII_DIR)/../patches/*.patch) \
              | $(VEXII_DIR)/build.sbt $(VEXII_DIR)/ext/SpinalHDL/build.sbt
	@printf "$(C_HEAD)[cpu]$(C_RESET) Generating VexiiRiscv ($(VEXII_CFG))...\n"
ifeq ($(USE_VEXII_CONTAINER),1)
	@bash $(ROOT_DIR)/tools/vexii-container.sh $(VEXII_CFG)
else
	@cd $(VEXII_DIR) && bash ../generate_vexii.sh $(VEXII_CFG)
endif
	@printf "$(C_OK)[cpu] Done$(C_RESET)\n"

# Submodule auto-init: on a fresh clone the VexiiRiscv submodule is not
# checked out (only an empty dir / stale target/ may exist). Trigger
# `git submodule update --init` the first time anything needs build.sbt.
# If the pinned commit is orphaned on the remote (e.g. an unpushed rebase),
# fall back to the openfpgaos-patches branch so a fresh clone still builds
# end-to-end without manual intervention.
VEXII_FALLBACK_BRANCH ?= openfpgaos-patches
$(VEXII_DIR)/build.sbt:
	@printf "$(C_HEAD)[submodule]$(C_RESET) Initializing VexiiRiscv submodule...\n"
	@rm -rf $(VEXII_DIR)/target  # stale sbt scratch can block git clone
	@if ! git -C $(ROOT_DIR) submodule update --init --recursive src/fpga/vendor/vexriscv/VexiiRiscv 2>&1; then \
	    printf "$(C_WARN)[submodule]$(C_RESET) pinned commit unavailable on remote; falling back to $(VEXII_FALLBACK_BRANCH) branch.\n"; \
	    url=$$(git -C $(ROOT_DIR) config -f .gitmodules submodule.src/fpga/vendor/vexriscv/VexiiRiscv.url); \
	    rm -rf $(VEXII_DIR) $(ROOT_DIR)/.git/modules/src/fpga/vendor/vexriscv/VexiiRiscv; \
	    git clone --branch $(VEXII_FALLBACK_BRANCH) --recurse-submodules "$$url" $(VEXII_DIR) || exit 1; \
	fi

# Nested-submodule guard (submodule-of-a-submodule).  VexiiRiscv/build.sbt does
#   lazy val spinalHdlIdslPlugin = ProjectRef(file("./ext/SpinalHDL"), "idslplugin")
# so ext/SpinalHDL MUST be checked out or sbt aborts loading the build with
#   [error] No project 'idslplugin' in '.../ext/SpinalHDL/'.
#   [error] Valid project IDs: spinalhdl
# (an empty dir makes sbt synthesize a lone default project named after the dir).
# The outer rule above only fires when VexiiRiscv/build.sbt is ABSENT, so a clone
# that has VexiiRiscv but was init'd NON-recursively (empty ext/SpinalHDL) would
# NOT self-heal.  This separate guard keys on the nested build.sbt to catch that.
# Only ext/SpinalHDL is needed for netlist generation (ext/rvls, NaxSoftware,
# riscv-isa-sim are sim/verification-only), so init just that submodule.
$(VEXII_DIR)/ext/SpinalHDL/build.sbt: | $(VEXII_DIR)/build.sbt
	@printf "$(C_HEAD)[submodule]$(C_RESET) Checking out VexiiRiscv nested submodule (ext/SpinalHDL)...\n"
	@git -C $(VEXII_DIR) submodule update --init --recursive ext/SpinalHDL || { \
	    printf "$(C_ERR)[submodule] Failed to init ext/SpinalHDL — sbt needs its 'idslplugin' project.$(C_RESET)\n"; \
	    printf "$(C_DIM)  Retry manually: git -C $(VEXII_DIR) submodule update --init --recursive$(C_RESET)\n"; \
	    exit 1; \
	}

# Build the CPU-generation container image (one-time; vexii-container.sh also
# auto-builds it on first `make cpu`).  Mirrors `docker build -t openfpgaos-quartus`.
.PHONY: vexii-image
vexii-image:
	@docker build -t openfpgaos-vexii -f $(ROOT_DIR)/tools/docker/Dockerfile.vexii $(ROOT_DIR)/tools/docker/

# Bake Quartus into a local image (openfpgaos-quartus-full).  One-time setup
# per machine; subsequent `make build` calls reuse it.  Expects a tarball at:
#     tools/docker/quartus.tar.gz   (gitignored)
# Containing `altera_lite/25.1std/quartus/...` at the top level.  Image is NOT
# redistributable (Intel/Altera Quartus EULA) — stays on YOUR machine.  See
# tools/build-quartus-image.sh for the download URL and full instructions.
.PHONY: quartus-image
quartus-image:
	@bash $(ROOT_DIR)/tools/build-quartus-image.sh

# Regenerate when the configuration or generator changes. Removing the
# generated netlist also forces a rebuild.
cpu: $(PROJECT_CPU)

ifneq ($(CPU_TIMING_PATCH),)
# SpinalHDL's two git hashes in the preamble vary with the checkout.
# Verify every byte starting at the timescale directive.
bld/%/VexiiRiscv_$(VARIANT)_timing.v: $(VEXII_OUT) $(CPU_TIMING_PATCH) variants/$(VARIANT).mk
	@mkdir -p "$(@D)"
	@set -e; \
	 test "$$(sed -n '/^`timescale/,$$p' "$<" | sha256sum | cut -d' ' -f1)" = "$(TIMING_CPU_IN_SHA)" || { echo "Unexpected CPU RTL in $<" >&2; exit 1; }; \
	 patch -s -f -F0 -r - -o "$@.tmp" "$<" < "$(word 2,$^)"; \
	 test "$$(sed -n '/^`timescale/,$$p' "$@.tmp" | sha256sum | cut -d' ' -f1)" = "$(TIMING_CPU_OUT_SHA)" || { echo "Unexpected CPU RTL in $@.tmp" >&2; exit 1; }; \
	 mv "$@.tmp" "$@"
endif

# ── Build artifact installers ───────────────────────────────────────
#
# Each substantive build step (os/build/firmware) calls one of these to
# refresh its output in $(RELEASE_DIR) so build/ always matches the
# latest in-tree binary. The SDK / SD-card sync runs separately against
# build/.
install-os: $(FW_DIR)/bld/pocket/os.bin
	@mkdir -p $(RELEASE_DIR) $(ASSETS_DIR)
	@cp $(FW_DIR)/bld/pocket/os.bin $(RELEASE_DIR)/os.bin
	@cp $(FW_DIR)/bld/pocket/os.bin $(ASSETS_DIR)/os.bin
	@printf "  $(C_OK)os.bin$(C_RESET)     → $(RELEASE_DIR)/\n"

install-bitstream: $(REVERSE_BITS) $(QOUT)/$(PROJECT).rbf
	@mkdir -p $(RELEASE_DIR)
	@$(REVERSE_BITS) $(QOUT)/$(PROJECT).rbf $(RELEASE_DIR)/$(BITSTREAM).rbf_r > /dev/null
	@printf "  $(C_OK)$(BITSTREAM).rbf_r$(C_RESET)  → $(RELEASE_DIR)/\n"

# ── Bootloader / OS / Firmware ──────────────────────────────────────
#
# Two source artifacts:
#   - bootloader (firmware.mif): baked into the FPGA BRAM, runs at
#     reset, loads os.bin from CRAM/SD into SDRAM, jumps to it.
#   - os.bin: loaded by the bootloader; everything you actually run.
#
# Three targets:
#   `bootloader` — rebuild firmware.mif and copy into the pocket dir
#                  (where Quartus picks it up at the next compile).
#   `os`         — rebuild os.bin and install into build/.
#   `firmware`   — bootloader → os → MIF patch. The MIF patch updates
#                  any existing .sof in place so you don't need to
#                  re-run Quartus just to ship a new bootloader.
#
# KEEP_FIRMWARE_MIF=1 keeps the existing firmware.mif instead of relinking it.
# firmware.mif is the BRAM half (boot + .fasttext/.fastdata) of ONE firmware
# link whose other half is os.bin, so a build that pairs with an already
# published os.bin must keep the matching MIF byte-for-byte.  The optional
# FIRMWARE_MIF_SHA256=<sha256> then refuses any other MIF.  Unset (the
# default) rebuilds it as before.  A variant may default it (os30 Half-Life).
bootloader:
	@if [ "$(KEEP_FIRMWARE_MIF)" = 1 ]; then \
	    test -f firmware.mif || { printf "$(C_ERR)[boot] KEEP_FIRMWARE_MIF=1 but firmware.mif is missing$(C_RESET)\n"; exit 1; }; \
	    sum=$$(sha256sum firmware.mif | cut -d' ' -f1); \
	    if [ -n "$(FIRMWARE_MIF_SHA256)" ] && [ "$$sum" != "$(FIRMWARE_MIF_SHA256)" ]; then \
	        printf "$(C_ERR)[boot] firmware.mif sha256 $$sum != FIRMWARE_MIF_SHA256 $(FIRMWARE_MIF_SHA256)$(C_RESET)\n"; exit 1; \
	    fi; \
	    printf "$(C_HEAD)[boot]$(C_RESET) Keeping firmware.mif (KEEP_FIRMWARE_MIF=1), sha256 $$sum\n"; \
	else \
	    printf "$(C_HEAD)[boot]$(C_RESET) Building bootloader (firmware.mif)...\n" && \
	    $(FW_MAKE) install TARGET=$(TARGET) && \
	    printf "$(C_OK)[boot] Done$(C_RESET)\n"; \
	fi

# A build whose SDRAM does not run at the CPU clock (MEM_CLK_KHZ, fastpath/fastpath.mk) gets its own copy of the
# boot ROM image with that clock in it, for the boot screen. Quartus looks for firmware.mif in the job's folder first.
.PHONY: job-mif
job-mif: bootloader
	@mkdir -p $(BDIR)
	@rm -f $(BDIR)/firmware.mif
	$(if $(MEM_CLK_KHZ),@python3 $(ROOT_DIR)/tools/mif_memory_clock.py firmware.mif $(BDIR)/firmware.mif $(MEM_CLK_KHZ))

os:
	@printf "$(C_HEAD)[os]$(C_RESET) Building os.bin...\n"
	@$(FW_MAKE) os.bin TARGET=$(TARGET)
	@$(MAKE) --no-print-directory install-os
	@printf "$(C_OK)[os] Done$(C_RESET)\n"

# The MIF patch runs in the SAME containerized Quartus as the build (exec
# mode of quartus-container.sh) — patching a container-built .sof with a
# host Quartus is exactly the compiler mixing this Makefile forbids.
firmware: bootloader job-mif os
	@if [ -f $(QOUT)/$(PROJECT).sof ]; then \
		printf "$(C_HEAD)[fw]$(C_RESET) Patching .sof MIF with new bootloader ($(VARIANT))...\n"; \
		$(QRUN) bash -c 'quartus_cdb $(PROJECT) --update_mif && quartus_asm $(PROJECT)' > /dev/null 2>&1; \
		$(MAKE) --no-print-directory install-bitstream; \
	fi
	@printf "$(C_OK)[fw] Done$(C_RESET)\n"

# ── FPGA compile ─────────────────────────────────────────────────────

# ── Variant registry: variants/<name>.mk (auto-discovered) ───────────
# A variant is a feature profile of this target (os25 = 2.5D games,
# os30 = Quake2/SM64 3D triangles — the full story lives in each file).
# $(VARIANTS) was discovered near the top from variants/*.mk.
#
# Adding a variant is a FILE DROP — no edits to this Makefile or any script:
#   1. variants/<name>.mk                              its DEFS module list
#   2. ../../vendor/vexriscv/configs/<name>.cfg        its CPU config
#   3. seeds/<name>.seed                               its committed seed
# Then `make build VARIANT=<name>`, `make sweep VARIANT=<name>` and
# `make build-all` just work, shipping <name>.rbf_r.
#
# Module lists are ADDITIVE (docs/MODULES.md): a variant lists the INCLUDE_
# modules it wants; everything else is off (zero cost).  Each DEFS entry is
# forwarded to quartus_map as --verilog_macro=<NAME> via the generated
# per-job qsf.  Firmware is ONE caps-driven os.bin for every variant — the
# bitstream sets HW_FEATURES; no per-variant firmware flag.
# (variants/$(VARIANT).mk is included near the top, with the variant resolution.)
# Optional per-variant fitter settings and additional timing constraints.
# Include them in the seed fingerprint as well as the generated project.
# A variant profile (e.g. os30 OS30_HALFLIFE=1) may append its own settings file.
VARIANT_QSF := $(wildcard variants/$(VARIANT).qsf) $(PROFILE_QSF)
# Optional exact-source snapshots for one variant; other variants retain the master.
# A profile (fastpath/fastpath.mk) may add its own map.
VARIANT_SOURCE_MAP := $(wildcard variants/$(VARIANT).sources) $(PROFILE_SOURCE_MAP)
NETLIST_EXTRA_FILES := $(VARIANT_QSF) $(VARIANT_SOURCE_MAP) $(wildcard variants/$(VARIANT).sdc)
ifneq ($(filter INCLUDE_AUDIO_MIXER_BANK INCLUDE_AUDIO_MIXER_COMPACT,$(VARIANT_DEFS)),)
NETLIST_EXTRA_FILES += os30_audio_mixer_compact.vh
endif

# Variant-named bitstream.  Deployed cores ship os25.rbf_r / os30.rbf_r
# (the name IS the variant token, and the core.json "filename" matches),
# so an os25 and an os30 core coexist on one SD card / SDK runtime.  Kept
# short + lowercase: the Pocket caps the bitstream filename (~15 chars) —
# the old "bitstream.rbf_r" was exactly 15; longer names fail to load.
# A variant profile may name its own image (os30 Half-Life: halflife.rbf_r).
BITSTREAM ?= $(VARIANT)

# Fitter seed — STORED in the repo, per variant, as committed data in
# seeds/<variant>.seed (NOT a build parameter).  os25 and os30 are
# different netlists and close at different seeds, so each gets its own
# file.  `make build` reads it; `make sweep` searches and writes the
# winner back into it.  Set one by hand by editing the file.
# A variant profile with its own netlist names its own file.
SEED_FILE ?= seeds/$(VARIANT).seed
SEED_INPUT := $(or $(wildcard $(SEED_FILE)),$(AUDIO_PARENT_SEED),$(SEED_FILE))
SEED      := $(strip $(shell cat $(SEED_INPUT) 2>/dev/null))

# Generate the per-variant project: rewrite every source path in the master
# ap_core.qsf to absolute (so the deeper bld/ dir resolves them), append the
# variant CPU netlist + macros + seed, drop the master's fixed SEED.
# Regenerate when the source qsf, the stored seed, the variant's module list
# (variants/<v>.mk) or the build config (Makefile: QPROCS) change — so `make
# build` after a sweep or a variant edit actually picks up the new seed /
# macros and the pinned processor count instead of reusing a stale qsf.
$(BDIR)/ap_core.qsf: ap_core.qsf ap_core.qpf $(SEED_INPUT) variants/$(VARIANT).mk $(if $(filter 1,$(FASTPATH)),fastpath/fastpath.mk) $(VARIANT_QSF) $(VARIANT_SOURCE_MAP) Makefile | $(PROJECT_CPU)
	@mkdir -p $(QOUT)
	@awk -v base="$(CURDIR)" '\
	  FILENAME ~ /\.sources$$/ { \
	    if (!NF || $$1 ~ /^#/) next; \
	    if (NF != 2 || $$1 in overrides) { print "Invalid source override" > "/dev/stderr"; exit 1 } \
	    overrides[$$1] = $$2; next } \
	  $$1=="set_global_assignment" && $$2=="-name" && \
	  ($$3=="VERILOG_FILE"||$$3=="SYSTEMVERILOG_FILE"||$$3=="VHDL_FILE"||$$3=="QIP_FILE"||$$3=="SDC_FILE"||$$3=="MIF_FILE"||$$3=="SOURCE_FILE"||$$3=="SEARCH_PATH"||$$3=="QSYS_FILE") { \
	    if (($$3=="VERILOG_FILE"||$$3=="SYSTEMVERILOG_FILE") && $$4 in overrides) { \
	      used[$$4]++; $$4 = overrides[$$4] } \
	    if ($$4 !~ /^\//) $$4 = base "/" $$4; print; next } \
	  $$1=="set_global_assignment" && $$2=="-name" && ($$3=="SEED"||$$3=="NUM_PARALLEL_PROCESSORS") { next } \
	  { print } \
	  END { for (name in overrides) if (used[name] != 1) { \
	    print "Source override must match once: " name > "/dev/stderr"; exit 1 } }' \
	  $(VARIANT_SOURCE_MAP) ap_core.qsf $(VARIANT_QSF) > $(BDIR)/ap_core.qsf.tmp || \
	  { rm -f $(BDIR)/ap_core.qsf.tmp; exit 1; }
	@# Variant CPU netlist (VexiiRiscv_<variant>.v) — explicit per-job so
	@# `grep VERILOG_FILE bld/<job>/ap_core.qsf` shows exactly which CPU
	@# is being fit, with no preprocessor-macro indirection.  Mirrors how
	@# mister's qsf names its netlist directly.
	@echo "set_global_assignment -name VERILOG_FILE $(abspath $(PROJECT_CPU))" >> $(BDIR)/ap_core.qsf.tmp
	@for m in $(VARIANT_DEFS); do echo "set_global_assignment -name VERILOG_MACRO $$m" >> $(BDIR)/ap_core.qsf.tmp; done
	@echo "set_global_assignment -name SEED $(SEED)" >> $(BDIR)/ap_core.qsf.tmp
	@# Pin the fitter's processor count so a single build and every parallel sweep
	@# fit place IDENTICALLY and reproducibly (Quartus's parallel placement varies
	@# with processor count).  QPROCS x MAXJOBS should fit the host cores.
	@echo "set_global_assignment -name NUM_PARALLEL_PROCESSORS $(QPROCS)" >> $(BDIR)/ap_core.qsf.tmp
	@# The compile runs with CWD = $(BDIR), but some RTL init_file refs are BARE
	@# relative names resolved from the project dir — notably the boot-ROM
	@# "firmware.mif" (axi_periph_slave) and "./apf/build_id.mif".  Without the
	@# project dir on SEARCH_PATH, Quartus can't find them and inits the BRAM to
	@# all-zeros (Critical Warning 127003) → the boot ROM is dead and the core
	@# never starts.  This is the container-build "stopped booting" bug.
	@echo "set_global_assignment -name SEARCH_PATH $(CURDIR)" >> $(BDIR)/ap_core.qsf.tmp
	$(if $(MEM_CLK_KHZ),@sed -i.bak 's#$(CURDIR)/firmware.mif$$#$(CURDIR)/$(BDIR)/firmware.mif#' $(BDIR)/ap_core.qsf.tmp && rm -f $(BDIR)/ap_core.qsf.tmp.bak)
	@cp ap_core.qpf $(BDIR)/ap_core.qpf
	@mv $(BDIR)/ap_core.qsf.tmp $(BDIR)/ap_core.qsf
	@printf "  $(C_OK)qsf$(C_RESET) → $(BDIR)/ (abspath sources + $(VARIANT) macros + seed $(SEED))\n"

# The variant's VERILOG_MACRO list exactly as the generated qsf receives it,
# for test benches and tools: `make -s print-defs VARIANT=os30 [OS30_...=1]`.
.PHONY: print-defs
print-defs:
	@echo $(VARIANT_DEFS)

# Variant-named (non-reversed) copy: `make rbf-named VARIANT=os30`
# produces output_files/openfpgaOS30.rbf from the just-built core.
rbf-named: $(QOUT)/$(PROJECT).rbf
	@cp $(QOUT)/$(PROJECT).rbf output_files/$(BITSTREAM).rbf
	@printf "  $(C_OK)$(BITSTREAM).rbf$(C_RESET) → output_files/\n"

# `compile` is kept as an alias for `build` so old muscle memory and
# anything that calls `make compile` still works. Both run a clean
# Quartus full compile (rm -rf db incremental_db + quartus_sh --flow).
compile: build

# build: clean Quartus compile of ONE job, in an isolated Docker CONTAINER.
# Containers are the default build path: each gets a private $HOME
# (~/.altera.quartus) and /tmp — the shared state that makes concurrent host
# Quartus segfault — so any number of builds run at once (that is what lets
# build-all and sweep fan out).  Quartus itself is bind-mounted read-only, not
# baked into the image; build the image once:
#   docker build -t openfpgaos-quartus tools/docker/   (tools/docker/Dockerfile)
# Outputs land in $(BDIR) (its own db/ + output_files/), fully isolated per job,
# with the VERILOG_MACROs + SEED baked into $(BDIR)/ap_core.qsf.
build: $(PROJECT_CPU) bootloader job-mif $(BDIR)/ap_core.qsf
	@test -n "$(SEED)" || { printf "$(C_ERR)[fpga] No seed stored for VARIANT=$(VARIANT) — expected $(SEED_FILE)$(C_RESET)\n"; exit 1; }
	@# Seed/netlist pairing guard: a stored seed is only meaningful on the
	@# exact netlist it was swept on — ANY RTL delta reshuffles placement
	@# (a one-constant UART change turned a swept -0.156 into a shipped
	@# -1.083/-346 black-screen fit, 2026-08-02).  Warn, don't fail: a
	@# deliberate rebuild mid-work is fine, shipping one is not.
	@if [ -f "$(SEED_FILE).src" ] && [ -f $(ROOT_DIR)/tools/netlist_hash.sh ]; then \
		. $(ROOT_DIR)/tools/netlist_hash.sh; \
		now=$$(netlist_hash "$(BDIR)/ap_core.qsf" $(NETLIST_EXTRA_FILES)); \
		want=$$(cat "$(SEED_FILE).src"); \
		if [ "$$now" != "$$want" ]; then \
			printf "$(C_ERR)[fpga] WARNING: netlist changed since VARIANT=$(VARIANT) was swept —$(C_RESET)\n"; \
			printf "$(C_ERR)        seed $(SEED) is a placement lottery ticket on this netlist.$(C_RESET)\n"; \
			printf "$(C_ERR)        Re-run: make sweep VARIANT=$(VARIANT) (then build) before shipping.$(C_RESET)\n"; \
		fi; \
	fi
	@printf "$(C_HEAD)[fpga]$(C_RESET) Container compile (VARIANT=$(VARIANT), JOB=$(JOB), seed $(SEED), dir $(BDIR))...\n"
	@bash $(ROOT_DIR)/tools/quartus-container.sh "$(CURDIR)/$(BDIR)"
	@$(MAKE) --no-print-directory install-bitstream
	@printf "$(C_OK)[fpga] Done$(C_RESET)\n"

# Container runtime, mirroring tools/oci.sh's detection (prefer docker, else
# Apple `container`).  This decides the threading model on Apple Silicon below.
OCI ?= $(shell command -v docker >/dev/null 2>&1 && echo docker || { command -v container >/dev/null 2>&1 && echo container; })

# Apple Silicon hosts run Quartus inside a linux/amd64 container under Rosetta.
# Under DOCKER/OrbStack, Rosetta's thread allocation/locking overhead makes
# Quartus die with `Error (112002): Can not read any output from quartus_map`
# when too many threads are spawned (within a fit AND across parallel fits) —
# so we force single-threaded there.  Apple's `container` does NOT have this
# problem: multi-threaded x86 scales fine under its Rosetta (measured ~2x on the
# fitter, 5.7x on a pure-CPU bench) and each fit is its OWN VM, so concurrent
# fits are safe too.  So under Apple `container` we keep the same wide defaults
# as native x86_64 Linux — which also matches the processor count the committed
# seeds were tuned at on Linux.  Override with `QPROCS=N MAXJOBS=N make build`.
ifeq ($(shell uname -s)/$(shell uname -m),Darwin/arm64)
ifeq ($(OCI),container)
ROSETTA := 0
else
ROSETTA := 1
endif
else
ROSETTA := 0
endif

# Parallel-fit width for build-all and sweep.  Containers isolate the shared
# Quartus state (private $HOME + /tmp), so N fits run safely at once.
MAXJOBS ?= $(if $(filter 1,$(ROSETTA)),1,4)
# Fitter processor count, pinned into every generated qsf (NUM_PARALLEL_PROCESSORS)
# so builds are reproducible and a sweep fit matches the eventual production build
# (Quartus's parallel placement varies with processor count).  4 everywhere —
# including Docker-on-Apple-Silicon — so every host fits with the same processor
# count the committed seeds were tuned at.  QPROCS x MAXJOBS should fit the host
# cores (Docker-on-Apple-Silicon keeps MAXJOBS=1 against Rosetta's 112002).
QPROCS ?= 4

# ── Build ALL variants — concurrent isolated container fits ──────────
# Fans out over $(VARIANTS); each builds in its OWN container + dir (bld/<v>),
# so fits run AT THE SAME TIME with zero interference (the container isolation
# is what makes this safe — concurrent host fits segfault).  xargs -P caps
# concurrency at $(MAXJOBS), so adding variants past the host width queues
# instead of oversubscribing.  CPU netlists are generated sequentially first
# (the sbt generator can't run concurrently); logs go to bld/<v>-build.log.
.PHONY: build-all
build-all:
	@for v in $(VARIANTS); do $(MAKE) --no-print-directory cpu VARIANT=$$v || exit $$?; done
	@$(MAKE) --no-print-directory bootloader
	@for v in $(VARIANTS); do $(MAKE) --no-print-directory bld/$$v/ap_core.qsf VARIANT=$$v || exit $$?; done
	@printf "$(C_HEAD)[fpga]$(C_RESET) Parallel container build: $(VARIANTS) ($(MAXJOBS)-wide)...\n"
	@rm -f bld/.build-all-fail
	@printf "%s\n" $(VARIANTS) | xargs -P $(MAXJOBS) -I{} sh -c \
	  'bash $(ROOT_DIR)/tools/quartus-container.sh "$(CURDIR)/bld/{}" > bld/{}-build.log 2>&1 || echo {} >> bld/.build-all-fail'
	@for v in $(VARIANTS); do \
	  if grep -qx $$v bld/.build-all-fail 2>/dev/null; \
	  then printf "  $(C_ERR)%s FAILED$(C_RESET) (bld/%s-build.log)\n" "$$v" "$$v"; \
	  else printf "  $(C_OK)%s rc=0$(C_RESET) (bld/%s-build.log)\n" "$$v" "$$v"; fi; done
	@if [ -s bld/.build-all-fail ]; then exit 1; fi
	@for v in $(VARIANTS); do $(MAKE) --no-print-directory install-bitstream VARIANT=$$v || exit $$?; done
	@printf "$(C_OK)[fpga] Built all variants: $(VARIANTS)$(C_RESET)\n"

# ── Seed-sweep ALL variants (sequential; each sweep is itself MAXJOBS-wide) ──
.PHONY: sweep-all
sweep-all:
	@failed=0; for v in $(VARIANTS); do \
		$(MAKE) --no-print-directory sweep VARIANT=$$v || failed=1; \
	done; exit $$failed

# ── Test ─────────────────────────────────────────────────────────────
test:
	@printf "$(C_HEAD)[test]$(C_RESET) Running Verilator tests...\n"
	@$(MAKE) -C $(TEST_DIR) all
	@printf "$(C_OK)[test] Done$(C_RESET)\n"

# ── RTL check ────────────────────────────────────────────────────────
# Quick map-only sanity check (no fit / asm / sta).  Pairs with
# VARIANT_DEFS for optional build-flag checks.
check: $(BDIR)/ap_core.qsf
	@printf "$(C_HEAD)[check]$(C_RESET) Analysis & Synthesis (VARIANT=$(VARIANT), containerized)...\n"
	@$(QRUN) quartus_map $(PROJECT)
	@printf "$(C_OK)[check] Done$(C_RESET)\n"

# ── Deploy ───────────────────────────────────────────────────────────
# `deploy` is now an explicit no-op that just refreshes both artifacts
# in build/ from whatever is currently on disk. Mostly useful as a
# top-level "make sure build/ matches the source tree" command. The
# individual build targets (os, build, firmware) already install their
# own outputs as a post-step, so you only need this if you want to
# re-sync without rebuilding anything.
deploy: install-os install-bitstream
	@printf "$(C_OK)[deploy] Done$(C_RESET)\n"

# ── Package: APF SD-card tree → build/pocket/ ────────────────────────
# Assembles the Analogue Pocket SD-card layout (Cores/Assets/Platforms)
# from the on-disk build artifacts.  Invoked by the root `make package`,
# which delegates to whichever target is selected — the root names no
# target, so this layout is entirely the Pocket target's concern.
DIST_DIR      = $(ROOT_DIR)/dist/core
PLATFORM_DIST = $(ROOT_DIR)/dist/platforms
CHIP32_LOADER = $(ROOT_DIR)/src/fpga/targets/pocket/chip32/loader.bin
PKG_DIR       = $(ROOT_DIR)/build/pocket
JSON_FILES    = core.json video.json audio.json input.json data.json variants.json interact.json

define INSTALL_TEXT
openfpgaOS — Installation

1. Copy the contents of this folder to your SD card root (merge with existing)
2. Power on your Analogue Pocket → Cores → ThinkElastic.openfpgaOS

For game development, use the SDK: https://github.com/ThinkElastic/openfpgaOS-SDK
endef
export INSTALL_TEXT

package: $(REVERSE_BITS)
	@rm -rf $(PKG_DIR)
	@mkdir -p $(RELEASE_DIR) $(PKG_DIR)/Platforms/_images $(ASSETS_DIR)
	@$(REVERSE_BITS) $(QOUT)/$(PROJECT).rbf $(RELEASE_DIR)/$(BITSTREAM).rbf_r > /dev/null
	@# chip32 loader is a small assembled artifact.  Invoke its sub-make
	@# UNCONDITIONALLY so bass reassembles whenever loader.asm (or the .arch)
	@# changed: a `test -f` existence guard skips the prerequisite check and
	@# would ship a stale binary (e.g. a pre-`=os30`-scan loader.bin that
	@# always selects core 0 / os25).  The chip32 Makefile no-ops when fresh.
	@$(MAKE) -s -C $(ROOT_DIR)/src/fpga/targets/pocket/chip32
	@cp $(CHIP32_LOADER) $(RELEASE_DIR)/loader.bin
	@cp $(FW_DIR)/bld/pocket/os.bin $(RELEASE_DIR)/os.bin
	@cp $(FW_DIR)/bld/pocket/os.bin $(ASSETS_DIR)/os.bin
	@# core.json's bitstream "filename" must match the variant we just
	@# reversed; the rest of the manifests copy verbatim.
	@for f in $(JSON_FILES); do \
		if [ "$$f" = "core.json" ]; then \
			sed 's/\("filename":[[:space:]]*"\)[^"]*\(\.rbf_r"\)/\1$(BITSTREAM)\2/' \
				$(DIST_DIR)/$$f > $(RELEASE_DIR)/$$f; \
		else cp $(DIST_DIR)/$$f $(RELEASE_DIR)/; fi; \
	done
	@cp $(PLATFORM_DIST)/*.json $(PKG_DIR)/Platforms/
	@cp $(PLATFORM_DIST)/_images/*.bin $(PKG_DIR)/Platforms/_images/
	@test -f $(DIST_DIR)/icon.bin && cp $(DIST_DIR)/icon.bin $(RELEASE_DIR)/ || true
	@echo "$$INSTALL_TEXT" > $(PKG_DIR)/INSTALL.txt
	@echo ""
	@printf "  $(C_OK)Package ready$(C_RESET) → build/pocket/\n"
	@echo ""
	@tree -L 4 $(PKG_DIR) 2>/dev/null || find $(PKG_DIR) -type f | sort

# ── SDK sync (delegates to top-level Makefile) ───────────────────────
# Lets you run `make sdk DEST=path/to/sdk` from this directory and
# have it forward to the openfpgaOS root, where the actual sync logic
# lives (it copies of_*.h into <DEST>/src/sdk/include and the runtime
# files into <DEST>/runtime).
sdk:
	@$(MAKE) -C $(ROOT_DIR) sdk DEST="$(DEST)"

# ── JTAG program ─────────────────────────────────────────────────────
# The ONE deliberate host-Quartus step: quartus_pgm needs the USB Blaster,
# which a container can't own.  PATH is scoped to this recipe only.
program:
	@printf "$(C_HEAD)[jtag]$(C_RESET) Programming via USB Blaster (host quartus_pgm)...\n"
	@PATH="$(QUARTUS):$$PATH" quartus_pgm -m jtag -o "p;$(QOUT)/$(PROJECT).sof"
	@printf "$(C_OK)[jtag] Done$(C_RESET)\n"

# ── Resource / timing report ─────────────────────────────────────────
# Summary of resource usage; FULL=true adds the top ALM-consuming
# entities and the 25 worst setup paths (re-runs quartus_sta).
# QRUN sends the FULL-mode quartus_sta re-run through the same container
# as the build (empty with USE_QUARTUS_CONTAINER=0 → host PATH).
report:
	@chmod +x $(TOOLS_DIR)/report.sh 2>/dev/null || true
	@BLD_DIR="$(CURDIR)/$(BDIR)" VARIANT="$(VARIANT)" TARGET="$(TARGET)" JOB="$(JOB)" \
		QRUN='$(REPORT_QRUN)' \
		bash $(TOOLS_DIR)/report.sh $(PROJECT) $(if $(filter true,$(FULL)),full)

# ── Timing report ────────────────────────────────────────────────────
timing:
	@test -f $(QOUT)/$(PROJECT).sta.rpt || { printf "$(C_ERR)[timing] no STA report in $(QOUT) — run 'make build VARIANT=$(VARIANT)' first$(C_RESET)\n"; exit 1; }
	@printf "$(C_HEAD)Timing report$(C_RESET) $(C_DIM)(target=$(TARGET) variant=$(VARIANT) job=$(JOB) — $(QOUT))$(C_RESET)\n"
	@python3 $(TOOLS_DIR)/pocket_timing.py "$(QOUT)/$(PROJECT).sta.rpt"

# ── Build summary ────────────────────────────────────────────────────
summary:
	@echo ""
	@printf "$(C_HEAD)Build Summary$(C_RESET)\n"
	@test -f $(PROJECT_CPU) \
		&& printf "  $(C_OK)[x]$(C_RESET) CPU generated\n" \
		|| printf "  $(C_DIM)[ ] CPU$(C_RESET)\n"
	@test -f $(FW_DIR)/bld/pocket/firmware.mif \
		&& printf "  $(C_OK)[x]$(C_RESET) Firmware built\n" \
		|| printf "  $(C_DIM)[ ] Firmware$(C_RESET)\n"
	@test -f $(FW_DIR)/bld/pocket/os.bin \
		&& SIZE=$$(stat -c%s $(FW_DIR)/bld/pocket/os.bin 2>/dev/null || stat -f%z $(FW_DIR)/bld/pocket/os.bin 2>/dev/null) \
		&& printf "  $(C_OK)[x]$(C_RESET) OS built ($$SIZE bytes)\n" \
		|| printf "  $(C_DIM)[ ] OS$(C_RESET)\n"
	@if test -f $(QOUT)/$(PROJECT).rbf; then \
		FMAX=$$(grep -E "^\; [0-9]" $(QOUT)/$(PROJECT).sta.rpt 2>/dev/null \
			| grep "mp_ram.*general\[0\]" | head -1 \
			| awk -F';' '{print $$2}' | xargs); \
		if [ -n "$$FMAX" ]; then \
			printf "  $(C_OK)[x]$(C_RESET) FPGA compiled $(C_DIM)($$FMAX)$(C_RESET)\n"; \
		else \
			printf "  $(C_OK)[x]$(C_RESET) FPGA compiled\n"; \
		fi; \
	else \
		printf "  $(C_DIM)[ ] FPGA$(C_RESET)\n"; \
	fi
	@test -f $(RELEASE_DIR)/$(BITSTREAM).rbf_r \
		&& printf "  $(C_OK)[x]$(C_RESET) Deployed ($(BITSTREAM).rbf_r)\n" \
		|| printf "  $(C_DIM)[ ] Deploy$(C_RESET)\n"
	@echo ""

# ── Seed sweep ───────────────────────────────────────────────────────
SWEEP_MIN ?= 1
SWEEP_MAX ?= 30

# MAXJOBS-wide parallel container seed search for the selected VARIANT.  Each
# seed fits in its own isolated container + bld/<job>-s<seed>/ dir, so the
# sweep runs $(MAXJOBS) fits at once; the winner is written into the variant's
# stored seed file (seeds/<variant>.seed) so the next `make build VARIANT=<v>`
# uses it.  E.g. `make sweep VARIANT=os30 SWEEP_MIN=1 SWEEP_MAX=12 MAXJOBS=4`.
sweep:
	@MAXJOBS=$(MAXJOBS) VARIANT=$(VARIANT) SWEEP_JOB="$(JOB)" PROJECT=$(PROJECT) \
		CLOCK_RE='mp_ram.*general\[0\]' SEED_FILE="$(CURDIR)/$(SEED_FILE)" \
		TARGET_DIR="$(CURDIR)" \
		NETLIST_EXTRA_FILES='$(NETLIST_EXTRA_FILES)' \
		bash $(ROOT_DIR)/tools/sweep.sh $(SWEEP_MIN) $(SWEEP_MAX)

# ── Tools ────────────────────────────────────────────────────────────
$(REVERSE_BITS): $(TOOLS_DIR)/reverse_bits.c
	@gcc -O2 -o $@ $<

# ── Clean ────────────────────────────────────────────────────────────
clean:
	@printf "$(C_HEAD)[clean]$(C_RESET) Removing build artifacts...\n"
	@rm -rf bld
	@# Legacy in-place artifacts from the pre-bld/ build scheme, if any remain.
	@rm -rf db incremental_db output_files
	@rm -f sweep_s*.qsf
	@$(FW_MAKE) -s clean
	@rm -f $(VEXII_DIR)/VexiiRiscv_*.v

# Alias for root Makefile compatibility
clean-all: clean

.PHONY: all full help cpu bootloader firmware os compile build test check deploy sdk program report package
.PHONY: install-os install-bitstream timing summary sweep clean clean-all
