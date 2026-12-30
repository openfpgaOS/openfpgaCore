//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

//
// AXI4 Peripheral Slave (openfpgaOS)
// Handles all local/peripheral accesses from the CPU:
//   - BRAM (32KB, burst reads for I-cache line fills)
//   - System registers (cycle counter, display, palette, dataslot, controllers)
//   - Audio / Link register dispatch
//
// AXI4 slave (NOT AXI4-Lite) — iBus issues burst reads to BRAM for I-cache fills.
//

`default_nettype none


module axi_periph_slave #(
    // CPU/RAM clock frequency in Hz (CLK_FREQ_HZ register @ 0xD4, read-
    // only).  Set by the target's core_top to match its clk_cpu PLL so the
    // OS derives timers/pacing from the REAL frequency — one os.bin serves
    // 100 MHz and reduced-clock (90/96 MHz) bitstreams alike.  Older
    // bitstreams without this register read 0 → firmware falls back to its
    // compile-time OF_TARGET_CPU_FREQ_HZ.
    parameter CLK_HZ             = 32'd100_000_000,
    // Pocket freezes presentation for its system menu; MiSTer's OSD is an overlay.
    parameter FREEZE_VIDEO_IN_MENU = 1,
    // Hardware feature advertisement (HW_FEATURES register @ 0x98).
    // Per-feature switches so the shared capability bits live in exactly
    // one place (HW_FEATURES_RESOLVED below); a target without a given
    // peripheral overrides just its switch (MiSTer: INCLUDE_ANALOGIZER(0),
    // INCLUDE_LINK(0)).  Defaults = the Pocket feature set.
    parameter INCLUDE_ANALOGIZER = 1,
    parameter INCLUDE_LINK       = 1,
    // Mixer backend indicator (HW_FEATURES bit 1, OF_HW_MIXER_HW).  The
    // mixer-available bit 0 (OF_HW_MIXER) stays SET on every target — a
    // 32-voice mixer is always exposed to apps — but bit 1 advertises
    // whether that mixer is the hardware audio_mixer.v (MMIO @ 0x48000000)
    // or the CPU software mixer.  The OS reads this once at boot to choose
    // the backend, so ONE os.bin runs on both.  Default 1 (HW mixer
    // present); every current pocket variant and mister ship the HW mixer.
    parameter INCLUDE_HW_MIXER   = 1,
    // GPU param-triangle (CMD_DRAW_PARAM_TRI 0x49) + the shared edge walker.
    // Advertised in HW_FEATURES bit 19.  Must track gpu_core's
    // INCLUDE_PARAM_TRI on the same target so apps don't submit 0x49 to a
    // core that drains it as a no-op.  Pocket OS25 gates it out on ALM budget
    // (only Quake1 emits 0x49 → it falls back to SW alias rendering); Pocket
    // OS30 gates it out too (no param-tri path); MiSTer keeps the default 1.
    parameter INCLUDE_PARAM_TRI  = 1,
    // GPU hardware vertex-triangle plane derivation (CMD_SET_TRI_STATE 0x4A +
    // CMD_DRAW_VERT_TRI 0x4B).  Advertised in HW_FEATURES bit 20.  Must track
    // gpu_core's INCLUDE_VERT_TRI parameter on the same target so apps don't
    // submit 0x4A/0x4B to a core that drains them as no-ops.  Pocket OS25
    // gates this out on ALM budget (INCLUDE_VERT_TRI(0)); MiSTer/OS30 keep 1.
    parameter INCLUDE_VERT_TRI   = 1,
    // Records-only param-tri (CMD_DRAW_PARAM_TRI_RECS 0x4D): per-triangle
    // attr/light planes + q29 + vertices, reusing the 0x4A sticky
    // surface/control/clamp/z/clip staging — the CPU stops re-sending the
    // ~21 constant header words per triangle.  HW_FEATURES bit 22.  Must
    // track gpu_core's INCLUDE_PARAM_TRI_RECS parameter on the same target
    // so apps don't submit 0x4D to a core that drains it as a no-op.
    // Both pocket variants gate it out on ALM budget; MiSTer keeps the
    // default 1.
    parameter INCLUDE_PARAM_TRI_RECS = 1,
    // CMD_DRAW_COLUMN_LIST (0x4C) decode.  HW_FEATURES bit 21.  Must track
    // gpu_core's INCLUDE_COLUMN_LIST on the same target.  Default 1 (the
    // historic unconditional value); Pocket OS30 (Quake2-only, lean GPU)
    // passes 0 — Quake2 never emits columns (Doom does, on OS25).
    parameter INCLUDE_COLUMN_LIST = 1,
    // 0x48 compact-direct lane form ("span groups": the SDK's
    // of_gpu_draw_affine_span_group / 0x4C fallback shape).  NEW
    // HW_FEATURES bit 23, claimed 2026-06-10: the compact form previously
    // had no caps bit of its own (bit 15 covers the long-form record-style
    // command). Must track gpu_core's
    // INCLUDE_COMPACT_SPAN.  Default 1; Pocket OS30 passes 0, so SDK
    // emitters can self-gate instead of silently draining.
    parameter INCLUDE_COMPACT_SPAN = 1,
    // Dedicated fast texture memory present.  HW_FEATURES bit 25
    // (OF_HW_GPU_FAST_TEX).  The OS resolves caps->tex_fast_size from this
    // bit: set → 16 MB (of_texture.h uploads to fast tex); clear → 0
    // (textures stay in SDRAM).  Pocket OS30 keeps fast tex (default 1);
    // Pocket OS25 and MiSTer pass 0 — no fast-texture chip is wired, and
    // textures + colormap render from SDRAM.
    parameter INCLUDE_TEX_MEM = 1,
    // GPU direct-color (truecolor RGB565) path.  Advertised in HW_FEATURES
    // bit 10 (OF_HW_GPU_VCOLOR) so apps gate the truecolor renderer.  Must
    // track gpu_core's INCLUDE_DIRECT_COLOR on the same target (Pocket OS30).
    parameter INCLUDE_DIRECT_COLOR = 0,
    // GPU transform front-end truecolor + vertex cache + lighting (HW_FEATURES
    // bit 26, OF_HW_GPU_XFORM_RGB).  Must track gpu_core's INCLUDE_XFORM_RGB on
    // the same target (Pocket os30/SM64).
    parameter INCLUDE_XFORM_RGB = 0,
    // bit 29, OF_HW_GPU_CLIP_LOAD: 0x56 clip-space cache load + 0x54.  Tracks
    // gpu_core INCLUDE_VTX_CACHE && INCLUDE_XFORM_RGB; independent of the MAC.
    parameter INCLUDE_GPU_CLIP_LOAD = 0,
    // bit 30, OF_HW_GPU_LIGHT: 0x55/0x57 lighting cone.  Carved out of bit 26
    // before it ever shipped (os30 excludes lighting, keeps the rest).
    parameter INCLUDE_GPU_LIGHT = 0,
    // GPU full texel*C+D color combiner (HILITE/specular class).  Advertised in
    // HW_FEATURES bit 27 (OF_HW_GPU_COMBINE), gated AND with INCLUDE_DIRECT_COLOR
    // (combine only exists on the truecolor path).  Must track gpu_core's
    // INCLUDE_COMBINE on the same target: a variant that gates the combiner
    // must clear the caps bit too, or the app emits biased-C/D payload words a
    // gated GPU would mis-read.  os30 currently KEEPS the combiner.
    parameter INCLUDE_COMBINE = 1,
    // Param-span/tri Q29 dynamic-scale caps (bit 18, OF_HW_GPU_PARAM_SPAN_Q29_SCALE).
    // Tracks gpu_core's INCLUDE_PARAM_SPAN_Q29; os30/SM64 clears it (Q29 cone folded).
    parameter INCLUDE_PARAM_SPAN_Q29 = 1,
    // Long-form 0x48 command; os30 uses the triangle frontends instead.
    parameter INCLUDE_PARAM_SPAN_LIST = 1,
    // Match gpu_core: os20 keeps affine spans while pruning these modes.
    parameter INCLUDE_PERSPECTIVE = 1,
    parameter INCLUDE_DEPTH = 1
) (
    input wire clk,
    input wire reset_n,

    // AXI4 slave interface (from cpu_system m_local)
    input  wire        s_axi_arvalid,
    output reg         s_axi_arready,
    input  wire [31:0] s_axi_araddr,
    input  wire [7:0]  s_axi_arlen,

    output reg         s_axi_rvalid,
    input  wire        s_axi_rready,
    output reg  [31:0] s_axi_rdata,
    output reg  [1:0]  s_axi_rresp,
    output reg         s_axi_rlast,

    input  wire        s_axi_awvalid,
    output reg         s_axi_awready,
    input  wire [31:0] s_axi_awaddr,
    input  wire [7:0]  s_axi_awlen,
    // awburst[1:0]: 00 = FIXED (req_addr stays put for repeated writes
    // to one MMIO register, such as LUT uploads), 01 = INCR (default).
    input  wire [1:0]  s_axi_awburst,

    input  wire        s_axi_wvalid,
    output reg         s_axi_wready,
    input  wire [31:0] s_axi_wdata,
    input  wire [3:0]  s_axi_wstrb,
    input  wire        s_axi_wlast,

    output reg         s_axi_bvalid,
    input  wire        s_axi_bready,
    output reg  [1:0]  s_axi_bresp,

    // Private native LOAD control; result reads use the cacheable BRAM alias.
    output wire        geometry_reg_wr,
    output wire [9:0]  geometry_reg_addr,
    output wire [31:0] geometry_reg_wdata,
    output wire [3:0]  geometry_reg_wstrb,
    input wire [31:0] geometry_reg_rdata,
    // CDC inputs
    input wire         dataslot_allcomplete,
    input wire         vsync,
    input wire         early_vblank,
    input wire         os_inmenu,
    input wire [31:0]  cont1_key,
    input wire [31:0]  cont1_joy,
    input wire [15:0]  cont1_trig,
    input wire [31:0]  cont2_key,
    input wire [31:0]  cont2_joy,
    input wire [15:0]  cont2_trig,
    input wire [31:0]  cont3_key,
    input wire [31:0]  cont3_joy,
    input wire [15:0]  cont3_trig,
    input wire [31:0]  cont4_key,
    input wire [31:0]  cont4_joy,
    input wire [15:0]  cont4_trig,
`ifdef INCLUDE_PAD_MEM
    output wire [3:0]  pad_addr,        // needs INCLUDE_LEAN_INPUT: its scanner reads the controllers here, not at cont1 to cont4
    input  wire [31:0] pad_word,
`endif
    // RTC from the APF bridge (clk_74a domain).  Latched once shortly after
    // boot when the host sends the RTC command and quasi-static afterwards;
    // the read mux gates the raw value on a 2FF-synced valid so the CPU can
    // never observe it mid-update.
    input wire [31:0]  rtc_epoch_seconds,
    input wire         rtc_valid,
    input wire         target_dataslot_ack,
    input wire         target_dataslot_done,
    input wire [2:0]   target_dataslot_err,

    // HPS bridge status block (REGION_HPS @ 0x49000000, read-only).
    // MiSTer: driven by hps_bridge.v (boot.rom delivery + per-disk
    // image mount state, VDNUM=3).  Pocket / testbenches: tie all five
    // to 0 — the region reads as zeros and firmware never touches it
    // there.
    input wire [31:0]  hps_status,
    input wire [63:0]  hps_img_size,     // disk 0 (S0) — legacy view
    input wire [31:0]  hps_boot_len,
    input wire [63:0]  hps_img1_size,    // disk 1 (S1)
    input wire [63:0]  hps_img2_size,    // disk 2 (S2)
    input wire [31:0]  hps_ini_len,      // instance-ini (F-load) byte count
    input wire [31:0]  hps_elf_len,      // app.elf (F-load) byte count

    // Self-tuning clock (MiSTer INCLUDE_CLK_AUTOTUNE; tie the inputs to
    // 0 elsewhere — 0x28 reading 0 = "no autotune HW", firmware skips).
    // HPS_CLK_CTRL (0x28) read: {..., failed[3], is90[2], attempted[1],
    // present[0]}; write: strobed out for emu.sv to magic-check.
    // HPS_CLK_FREQ (0x2C) read: measured clk_sys Hz (read twice until
    // equal — the meter updates it asynchronously every 1 ms).
    input wire [31:0]  hps_clk_ctrl,
    input wire [31:0]  hps_clk_freq,
    output reg         hps_clkreq_wr,    // one-cycle: CPU wrote 0x28
    output reg  [31:0] hps_clkreq_wdata,

    // Bridge write drain status (for pacing DMA reads)
    input wire         bridge_wr_idle,

    // F2i bridge word counters (clk_74a domain, see core_top.v).
    // Packed {sdram_overrun_drop, sdram_wcnt[14:0],
    //         cram0_drop_cpu_owned, cram0_wcnt[14:0]}; cleared on each
    // DS command issue.  Synced below with a plain 2FF-per-bit bank:
    // QUASI-STATIC USE ONLY — firmware must sample it after DS_STATUS
    // reports DONE+WR_IDLE (counters stopped) or individual bits may be
    // from different source cycles.  Targets without the counters tie 0.
    input wire [31:0]  bridge_dbg_wcnt,

    // Display control outputs
    output wire [2:0]  color_mode,      // 0=8bit, 1=4bit, 2=2bit, 3=RGB565, 4=RGB555, 5=RGBA5551
    output wire [24:0] fb_display_addr,
    output wire [9:0]  fb_width,
    output wire [9:0]  fb_height,
    output wire [15:0] fb_stride,

    // Independent analog-output framebuffer (Pocket LCD = Terminal: console on
    // the LCD, app on the analog DAC).  Base tracks the app's current display
    // buffer (fb_app_addr); geometry is held in its own registers so it
    // survives the LCD switching to the 320x240 terminal framebuffer.
    output wire [24:0] analog_fb_addr,
    output wire [2:0]  analog_color_mode,
    output wire [9:0]  analog_fb_width,
    output wire [9:0]  analog_fb_height,
    output wire [15:0] analog_fb_stride,
    output wire [2:0]  video_scaler_slot,

    // Palette write interface
    output reg         pal_wr,
    output reg  [7:0]  pal_addr,
    output reg  [23:0] pal_data,
    output reg         pal_commit,
    input  wire        pal_busy,

    // Target dataslot interface
    output reg         target_dataslot_read,
    output reg         target_dataslot_write,
    output reg         target_dataslot_openfile,
    output reg         target_dataslot_getfile,
    output wire        ds_par_we,
    output wire [2:0]  ds_par_wa,
    output wire [31:0] ds_par_wd,
    output reg         ds_par_far,

    // Audio FIFO status.  v2 routes the HW mixer directly into
    // audio_output, so the slave no longer drives sample writes — it
    // only exposes fifo_level/full for readback (largely informational
    // now; mixer manages its own rate-limiting).
    input wire  [9:0]  audio_fifo_level,
    input wire         audio_fifo_full,

    // CPU PCM sample push (AUDIO_PCM_SAMPLE @ 0x4C + 0x04).
    // A SW mixer running on the CPU produces finished stereo samples and
    // writes them here; this drives audio_output's sample_wr/sample_data
    // FIFO push directly.  audio_sample_wr is a one-cycle clk_cpu strobe.
    // Always present (not macro-gated): a harmless additive MMIO that
    // no-ops if nothing consumes the strobe.
    output reg         audio_sample_wr,
    output wire [31:0] audio_sample_data,

    // CRAM0 ownership mode register (0x4E000000 bit 0):
    //   0 = bridge owns CRAM0 (APF load/save transfers drive the chip)
    //   1 = CPU owns CRAM0 (AXI accesses go through cram0_cdc)
    // Firmware flips this around explicit quiescent periods — see
    // docs/memory-arch-v2.md §4 for the protocol.
    output reg         cram0_mode,

    // Hardware audio mixer control (see audio_mixer.v v3, MMIO at 0x48000000).
    // Flat addressing — MMIO address encodes voice and field directly:
    //   addr[10:6] = voice index, addr[5:2] = vtbl field for per-voice writes
    //   addr[11]=1, [7]=0      = control region (group/master/ctrl/irq)
    //   addr[11]=1, [7]=1      = per-voice POS_INT readback
    output reg         mix_enable,
    output reg         mix_voice_wr,
    input  wire        mix_voice_ready,
    output reg  [4:0]  mix_voice_sel,    // derived per-write from addr[10:6]
    output reg  [3:0]  mix_voice_field,  // derived per-write from addr[5:2]
    output wire [31:0] mix_voice_wdata,
    output reg         mix_irq_clear_wr,
    output wire [31:0] mix_irq_clear,
    output reg  [7:0]  mix_master_vol,
    output reg  [7:0]  mix_group_vol_0,
    output reg  [7:0]  mix_group_vol_1,
    output reg  [7:0]  mix_group_vol_2,
    output reg  [7:0]  mix_group_vol_3,
    output reg [63:0]  mix_voice_group_packed,  // 32 voices × 2 bits LSB-first
    output wire [4:0]  mix_voice_sel_rd,        // combinational from read addr (POS readback)
    input  wire [31:0] mix_active_mask,     // 32-bit active voice bitmap
    input  wire [21:0] mix_pos_readback,
    input  wire [31:0] mix_voice_end_pending,

    // Link MMIO interface
    output reg         link_reg_wr,
    output reg         link_reg_rd,
    output reg  [4:0]  link_reg_addr,
    output reg  [31:0] link_reg_wdata,
    input wire  [31:0] link_reg_rdata,

    // Save datatable update interface (CPU -> datatable via core_top CDC)
    // save_dt_slot: 0-9 = save slots, 0xF = pre-save config/settings slot.
    output reg  [3:0]  save_dt_slot,
    output reg  [31:0] save_dt_size,    // size to write
    output reg         save_dt_commit,  // toggle: write save_dt_size to datatable
    // Entry-resolved nonvolatile size commits (SAVE_DT_WORD @ 0xC8,
    // advertised by HW_FEATURES bit 24).  The legacy save_dt_slot mapping
    // assumes the fixed "entry 8 = pre-save, entries 9-18 = saves 0-9"
    // datatable layout; the Pocket populates entries ONLY for slots whose
    // files actually loaded, compacted in order, so cores with a different
    // slot population (Diablo) get every size commit landed on the WRONG
    // entry (ini flushed at the save archive's size, saves never created).
    // save_dt_word carries a raw datatable WORD address resolved by the OS
    // (entry*2+1, found by scanning entry id words); writing it ARMS
    // word-addressed routing for the next SAVE_DT_SIZE commit, and a
    // SAVE_DT_SLOT write re-arms the legacy mapping — so an old OS that
    // never touches 0xC8 behaves bit-identically to before.
    output reg  [9:0]  save_dt_word,
    output reg         save_dt_word_mode,

    // UART interface
    output reg         uart_tx_dv,      // TX data valid (1 cycle pulse)
    output reg  [7:0]  uart_tx_byte,    // TX data byte
    input wire         uart_tx_active,  // TX busy
    input wire         uart_rx_dv,      // RX data valid (1 cycle pulse)
    input wire  [7:0]  uart_rx_byte,    // RX data byte

    // App ID from instance JSON memory_writes
    input wire  [31:0] app_id,

    // Analogizer settings mirror. The Pocket bridge writes these through
    // interact.json. Writes cross to clk_74a in core_top.
    input  wire [31:0] analogizer_settings,
    input  wire [31:0] analogizer_hoffset,
    input  wire [31:0] analogizer_voffset,
    // "Mouse Speed %" interact slider (bridge 0xF700000C, latched in
    // core_top).  Read-only at sysreg 0x6C; 0 = unset/legacy core, apps
    // fall back to their default.  MiSTer ties this to 0.
    input  wire [31:0] mouse_speed_pct,
    // Count of refused (SLVERR) SDRAM write bursts -- the WLAST-desync
    // containment tripwire.  Nonzero = the write-path elastic replayed a
    // beat pair and the slave refused the commit (would have been the
    // +8-shift field corruption).  Read-only at sysreg 0xCC.
    input  wire [31:0] sdram_wlast_err,
    // Scanout line-fetch diagnostics (0xD0): [15:0] fetches completing with
    // wrong word count, [31:16] words received on the last mismatch.  The
    // periodic-shear forensics instrument (2026-08-04).
    input  wire [31:0] scanout_fetch_diag,
    output reg  [2:0]  analogizer_cpu_wr_toggle,
    output reg  [31:0] analogizer_cpu_wr_settings,
    output reg  [31:0] analogizer_cpu_wr_hoffset,
    output reg  [31:0] analogizer_cpu_wr_voffset,

    // Shutdown handshake
    input wire         shutdown_pending,
    output reg         shutdown_ack,

    // Hardware timer interrupt
    output wire        timer_irq,
    output wire        uart_rx_irq,

    // External IRQ masking
    input  wire        link_irq,
    output wire        ext_irq,

    // Datatable slot size query (toggle-based CDC to clk_74a)
    output reg  [9:0]  dt_query_addr,
    output reg         dt_query_toggle,   // toggles on each new query
    input  wire [31:0] dt_query_data,
    input  wire        dt_query_valid,

    // Display V_TOTAL — output drives scaler timing.
    // Firmware owns the adaptive refresh policy and writes the desired
    // line count through SYSREG word 55. When Analogizer video or SNAC owns
    // the adapter path, the output is locked to fixed NTSC/PAL timing so
    // external hardware does not see adaptive refresh changes.
    output wire [9:0]  vrr_v_total,
    input  wire        analogizer_enabled,

    // SNAC shifter / GPIO interface to cart pins
    // Pin mapping: [0]=OUT1/bank1[6], [1]=OUT2/bank1[7],
    //   [2]=IO3/bank0[4], [3]=IN7/bank0[5], [4]=bank0[6],
    //   [5]=IN4/bank0[7], [6]=IO5/pin30, [7]=IO6/pin31
    output wire [7:0]  snac_pin_out,      // output values to cart pins
    output wire [7:0]  snac_pin_dir,      // direction: 1=output, 0=input
    input  wire [7:0]  snac_pin_in,       // input values from cart pins
    output wire        snac_enable,        // 1=SNAC mode (cart pins from CPU), 0=UART mode

    // GPU register interface
`ifdef INCLUDE_RING_PUSH
    input  wire        ring_push,        // from cpu_system's posted-write queue: one word for the GPU command ring
    input  wire [31:0] ring_push_data,
`endif
    output reg         gpu_reg_wr,
    output reg  [3:0]  gpu_reg_addr,
    output reg  [31:0] gpu_reg_wdata,
    input  wire [31:0] gpu_reg_rdata,

    // CMD_FLIP side-port — single-cycle pulse from gpu_core when its
    // command processor reaches a CMD_FLIP and m_wr_* has drained.
    // Latched into the same fb_ready_idx / fb_swap_pending state the
    // kernel writes via sysreg 0x18; GPU has priority on conflicting
    // same-cycle writes (rare since the kernel only writes during
    // init / fallback path).  See docs/cr-gpu-triggered-flip.md.
    input  wire        gpu_swap_req,
    input  wire [1:0]  gpu_swap_idx,

    // CMD_FLIP backpressure — exposes the live fb_swap_pending bit so
    // gpu_core can stall its CMD_FLIP execution until vsync has
    // consumed the previous swap.  This moves the swap-serialization
    // wait out of the CPU (kernel acquire_next) and into the GPU
    // pipeline, letting old SDK binaries run with a non-blocking
    // kernel without losing frames to gpu_swap_req-vs-pending races.
    output wire        fb_swap_pending_o
);

wire reset = ~reset_n;

// ============================================
// Address decode (combinatorial, on AXI address channels)
// ============================================
wire [31:0] ar_addr = s_axi_araddr;
wire [31:0] aw_addr = s_axi_awaddr;

// ============================================
// SNAC raw shifter/GPIO plus optional PSX poller.
// The RndMnkIII Analogizer/SNAC pinout stays as the physical layer; firmware
// can either drive the raw pins through SNAC_CTRL/SNAC_GPIO or let the PSX
// poller own the same pins and expose decoded state/edges.
// ============================================
// SNAC_CTRL (0xA0): [0]=start, [5:1]=bit_count-1, [6]=latch_en, [7]=snac_en, [9:8]=mode
// SNAC_DIV  (0xA4): [15:0]=clock divider half-period
// SNAC_DATA (0xA8): write=TX data, read=RX data
// SNAC_GPIO (0xAC): write=[7:0]=pin out, [15:8]=pin dir; read=[7:0]=pin in
reg        snac_en_reg;
reg [1:0]  snac_mode_reg;
reg [15:0] snac_div_reg;
reg [31:0] snac_tx_reg;
reg [7:0]  snac_gpio_out_reg;
reg [7:0]  snac_gpio_dir_reg;   // 0=input, 1=output; bits [1:0] always output
reg        snac_start_pulse;
reg        snac_hw_enable_reg;
// (SNAC_HW_CTRL bit 1 reserved — was the analog enable; analogizer_psx
// auto-detects analog pads from the reported mode ID, digital pads center)
reg        snac_hw_fast_reg;
reg        snac_hw_clear_edges_pulse;

wire        snac_busy;
wire        snac_done;
wire [31:0] snac_rx_data;
wire        snac_shift_clk;
wire        snac_shift_mosi;
wire        snac_shift_latch;
wire [7:0]  snac_hw_pin_out;
wire [7:0]  snac_hw_pin_dir;
wire        snac_hw_valid;
wire        snac_hw_irq_pending;
wire [15:0] snac_hw_buttons;
wire [15:0] snac_hw_pressed;
wire [15:0] snac_hw_released;
wire [15:0] snac_hw_raw_buttons;
wire [15:0] snac_hw_lx;
wire [15:0] snac_hw_ly;
wire [15:0] snac_hw_rx;
wire [15:0] snac_hw_ry;
wire [7:0]  snac_hw_debug_status;
reg  [7:0]  snac_pin_in_meta;
reg  [7:0]  snac_pin_in_sync;

always @(posedge clk) begin
    if (reset) begin
        snac_pin_in_meta <= 8'h00;
        snac_pin_in_sync <= 8'h00;
    end else begin
`ifdef INCLUDE_ANALOGIZER_PS2
        snac_pin_in_meta <= snac_pin_in & 8'hE8;                     // the pad's data line, clocks and data of keyboard and mouse
`elsif INCLUDE_ANALOGIZER_VGA
        snac_pin_in_meta <= {2'b00, snac_pin_in[5], 5'b00000};       // the pad's data line is the only input
`else
        snac_pin_in_meta <= snac_pin_in;
`endif
        snac_pin_in_sync <= snac_pin_in_meta;
    end
end

// Shifter MISO inputs — synchronized from cart pins
wire snac_miso_a = snac_pin_in_sync[2];  // IO3/bank0[4] (Config A: DATA)
wire snac_miso_b = snac_pin_in_sync[5];  // IN4/bank0[7] (Config B: DAT)

// Shift parameters latched from SNAC_CTRL write
reg [4:0] snac_bit_count_reg;
reg       snac_latch_en_reg;

`ifndef INCLUDE_ANALOGIZER
// Targets without analogizer (Pocket OS30 / MiSTer): prune the SNAC poller
// path.  The snac_shifter (bit-bang adapter) and the analogizer_psx wrapper
// (DualShock controller poller) are removed; all of their outputs that the
// rest of this module consumes are tied to constant 0 so they constant-fold
// away.  snac_pin_out/snac_pin_dir/snac_enable then collapse to inert pins.
// ~144 ALM, confirmed prunable.  INCLUDE_ANALOGIZER (OS25) keeps the full SNAC.
assign snac_rx_data         = 32'h0000_0000;
assign snac_busy            = 1'b0;
assign snac_done            = 1'b0;
assign snac_shift_clk       = 1'b0;
assign snac_shift_mosi      = 1'b0;
assign snac_shift_latch     = 1'b0;
`ifdef INCLUDE_ANALOGIZER_VGA
// One PlayStation pad, small. The firmware finds presses itself from one read to the next, so PRESSED and RELEASED read 0.
wire        pad_clk, pad_cmd, pad_att_n;
wire [31:0] pad_sticks;
psx_pad pad (
    .clk(clk), .ena(snac_hw_enable_reg), .fast(snac_hw_fast_reg),
    .pad_clk(pad_clk), .pad_cmd(pad_cmd), .pad_att_n(pad_att_n), .pad_dat(snac_pin_in_sync[5]),
    .buttons(snac_hw_buttons), .sticks(pad_sticks)
);
`ifdef INCLUDE_ANALOGIZER_PS2
// Or a PS/2 keyboard and mouse: keyboard clock pin30, data bank0[7]; mouse clock pin31, data bank0[5]. The OS reads whole
// frames at SNAC_HW_RAW_BUTTONS (0x180) and gets an input interrupt while there are any.
wire        ps2_on, ps2_kclk_low, ps2_mclk_low, ps2_dat_low;
wire [15:0] ps2_q;
ps2_port ps2 (
    .clk(clk), .reset(reset), .tick(cycle_counter[14:0]), .port_free(state == S_IDLE),
    .wr_ctrl(sysreg_wr_fire && req_addr[8] && req_addr[7:2] == 6'd24), .wr_frame(sysreg_wr_fire && req_addr[8] && req_addr[7:2] == 6'd33),
    .wdata(req_wdata[10:0]),
    .pop((state == S_PERIPH_RD) && can_push_beat && req_is_sysreg && req_addr[8] && (req_addr[7:2] == 6'd32)),
    .q(ps2_q), .on(ps2_on),
    .kclk(snac_pin_in_sync[6]), .kdat(snac_pin_in_sync[5]), .mclk(snac_pin_in_sync[7]), .mdat(snac_pin_in_sync[3]),
    .kclk_low(ps2_kclk_low), .mclk_low(ps2_mclk_low), .dat_low(ps2_dat_low)
);
assign snac_hw_pin_out = ps2_on ? 8'h03 : {pad_cmd, pad_clk, 5'b00001, pad_att_n};
assign snac_hw_pin_dir = ps2_on ? {ps2_mclk_low, ps2_kclk_low, 2'b00, ps2_dat_low, 3'b011} : 8'hC3;
`else
assign snac_hw_pin_out = {pad_cmd, pad_clk, 5'b00001, pad_att_n};     // [1]: the second pad is never asked
assign snac_hw_pin_dir = 8'hC3;
`endif
assign snac_hw_lx = {~pad_sticks[7],  pad_sticks[6:0],   8'h00};
assign snac_hw_ly = {~pad_sticks[15], pad_sticks[14:8],  8'h00};
assign snac_hw_rx = {~pad_sticks[23], pad_sticks[22:16], 8'h00};
assign snac_hw_ry = {~pad_sticks[31], pad_sticks[30:24], 8'h00};
`else
assign snac_hw_pin_out      = 8'h00;
assign snac_hw_pin_dir      = 8'h00;
assign snac_hw_buttons      = 16'h0000;
`endif
`ifdef INCLUDE_ANALOGIZER_PS2
assign snac_hw_raw_buttons  = ps2_q;
assign snac_hw_valid        = 1'b0;
assign snac_hw_irq_pending  = ps2_q[15];
`else
assign snac_hw_raw_buttons  = 16'h0000;
assign snac_hw_valid        = 1'b0;
assign snac_hw_irq_pending  = 1'b0;
`endif
assign snac_hw_debug_status = 8'h00;
assign snac_hw_pressed      = 16'h0000;
assign snac_hw_released     = 16'h0000;
`ifndef INCLUDE_ANALOGIZER_VGA
assign snac_hw_rx           = 16'h0000;
assign snac_hw_ry           = 16'h0000;
assign snac_hw_lx           = 16'h0000;
assign snac_hw_ly           = 16'h0000;
`endif
`else
snac_shifter snac_shift (
    .clk(clk),
    .reset_n(reset_n),
    .start(snac_start_pulse),
    .bit_count(snac_bit_count_reg),
    .latch_en(snac_latch_en_reg),
    .mode(snac_mode_reg),
    .clk_div(snac_div_reg),
    .tx_data(snac_tx_reg),
    .rx_data(snac_rx_data),
    .busy(snac_busy),
    .done(snac_done),
    .shift_clk(snac_shift_clk),
    .shift_mosi(snac_shift_mosi),
    .shift_latch(snac_shift_latch),
    .miso_a(snac_miso_a),
    .miso_b(snac_miso_b)
);

// ===== PSX SNAC via the upstream analogizer_psx (proven protocol) =========
// Replaces the hand-rolled snac_psx_poller, whose PSX protocol did not read a
// real DualShock.  Pin mapping confirmed against the upstream SNAC wrapper:
//   CLK=pin30(bit6), CMD=pin31(bit7), ATT1=bank1[6](bit0), ATT2=bank1[7](bit1),
//   DAT=bank0[7](bit5,in), ACK=bank0[6](bit4,in).
// ~250 kHz PSX strobe (500 kHz fast) from the 100 MHz periph clk.
reg  [8:0] psx_stb_cnt;
reg        psx_stb;
wire [8:0] psx_stb_top = snac_hw_fast_reg ? 9'd199 : 9'd399;
always @(posedge clk) begin
    if (reset) begin
        psx_stb_cnt <= 9'd0;
        psx_stb     <= 1'b0;
    end else if (psx_stb_cnt >= psx_stb_top) begin
        psx_stb_cnt <= 9'd0;
        psx_stb     <= 1'b1;
    end else begin
        psx_stb_cnt <= psx_stb_cnt + 9'd1;
        psx_stb     <= 1'b0;
    end
end

wire [15:0] psx_key1, psx_key2;
wire [31:0] psx_joy1, psx_joy2;
wire        psx_clk_o, psx_cmd_o, psx_att1_o, psx_att2_o;

analogizer_psx #(.MASTER_CLK_FREQ(100_000_000)) snac_hw_psx (
    .i_clk     (clk),
    .i_rst     (reset),
    .i_ena     (snac_hw_enable_reg),
    .i_stb     (psx_stb),
    .key1      (psx_key1),
    .joy1      (psx_joy1),
    .key2      (psx_key2),
    .joy2      (psx_joy2),
    .i_VIB_SW1 (2'b00), .i_VIB_DAT1 (8'h00),
    .i_VIB_SW2 (2'b00), .i_VIB_DAT2 (8'h00),
    .PSX_CLK   (psx_clk_o),
    .PSX_DAT   (snac_pin_in_sync[5]),
    .PSX_CMD   (psx_cmd_o),
    .PSX_ATT1  (psx_att1_o),
    .PSX_ATT2  (psx_att2_o),
    .PSX_ACK   (snac_pin_in_sync[4]),
    .DBG_TX    ()
);

// Drive the SNAC cart pins: ATT1/ATT2/CLK/CMD outputs (dir bits 0,1,6,7); the
// DAT/ACK bits (4,5) stay inputs so the pad can drive them.
assign snac_hw_pin_out = {psx_cmd_o, psx_clk_o, 4'b0000, psx_att2_o, psx_att1_o};
assign snac_hw_pin_dir = 8'hC3;

// analogizer_psx already emits the Pocket key format.
assign snac_hw_buttons      = psx_key1;
assign snac_hw_raw_buttons  = psx_key1;
assign snac_hw_valid        = snac_hw_enable_reg;
assign snac_hw_irq_pending  = 1'b0;
assign snac_hw_debug_status = 8'h00;

// Pressed/released edges, accumulated until SNAC_HW_CLEAR_EDGES.
reg [15:0] psx_prev_key1, psx_pressed_acc, psx_released_acc;
always @(posedge clk) begin
    if (reset || !snac_hw_enable_reg) begin
        psx_prev_key1    <= 16'h0000;
        psx_pressed_acc  <= 16'h0000;
        psx_released_acc <= 16'h0000;
    end else begin
        if (snac_hw_clear_edges_pulse) begin
            psx_pressed_acc  <= 16'h0000;
            psx_released_acc <= 16'h0000;
        end else begin
            psx_pressed_acc  <= psx_pressed_acc  | ( psx_key1 & ~psx_prev_key1);
            psx_released_acc <= psx_released_acc | (~psx_key1 &  psx_prev_key1);
        end
        psx_prev_key1 <= psx_key1;
    end
end
assign snac_hw_pressed  = psx_pressed_acc;
assign snac_hw_released = psx_released_acc;

// Analog sticks: joy1 raw bytes (0x80=center) -> (value-128) in the high byte
// (= the firmware's (value-128)<<8).  Byte->axis order is best-effort and may
// need a swap after a hardware check; digital pads center these.
assign snac_hw_rx = {(psx_joy1[23:16] - 8'h80), 8'h00};
assign snac_hw_ry = {(psx_joy1[31:24] - 8'h80), 8'h00};
assign snac_hw_lx = {(psx_joy1[7:0]   - 8'h80), 8'h00};
assign snac_hw_ly = {(psx_joy1[15:8]  - 8'h80), 8'h00};

// (void unused controller-2 outputs from analogizer_psx)
wire [47:0] psx_p2_unused = {psx_key2, psx_joy2};
`endif // INCLUDE_ANALOGIZER

// SNAC pin output mux: shifter overrides GPIO when busy
// Config A: shifter drives [0]=CLK, [1]=LATCH
// Config B: shifter drives [6]=CLK/pin30, [7]=CMD(MOSI).  Bank0 stays input
// in PSX mode because the Pocket exposes one direction bit for bank0[7:4].
reg [7:0] snac_pin_out_mux;
reg [7:0] snac_pin_dir_mux;

always @(*) begin
    snac_pin_out_mux = snac_gpio_out_reg;
    snac_pin_dir_mux = snac_gpio_dir_reg | 8'b00000011; // bits [1:0] always output
    if (snac_busy) begin
        if (snac_mode_reg == 2'b00) begin
            // Config A: CLK on [0], LATCH on [1]
            snac_pin_out_mux[0] = snac_shift_clk;
            snac_pin_out_mux[1] = snac_shift_latch;
            snac_pin_dir_mux[0] = 1'b1;
            snac_pin_dir_mux[1] = 1'b1;
        end else begin
            // Config B: CLK on [6](pin30), MOSI on [7](IO6/pin31)
            snac_pin_out_mux[6] = snac_shift_clk;
            snac_pin_out_mux[7] = snac_shift_mosi;
            snac_pin_dir_mux[6] = 1'b1;
            snac_pin_dir_mux[7] = 1'b1;
        end
    end
end

`ifdef INCLUDE_ANALOGIZER_PS2
assign snac_pin_out = snac_hw_pin_out;                                // counts with snac_enable only
assign snac_pin_dir = snac_hw_pin_dir;
assign snac_enable  = snac_hw_enable_reg | ps2_on;
`else
assign snac_pin_out = snac_hw_enable_reg ? snac_hw_pin_out : snac_pin_out_mux;
assign snac_pin_dir = snac_hw_enable_reg ? snac_hw_pin_dir : snac_pin_dir_mux;
assign snac_enable  = snac_en_reg | snac_hw_enable_reg;
`endif

// ============================================
// BRAM (32KB = 8192 x 32-bit words)
// ============================================
wire [31:0] ram_rdata;
reg  [12:0] ram_addr_mux;
wire ram_wren;

altsyncram #(
    .operation_mode("SINGLE_PORT"),
    .width_a(32),
    .widthad_a(13),
    .numwords_a(8192),
    .width_byteena_a(4),
    .lpm_type("altsyncram"),
    .outdata_reg_a("UNREGISTERED"),
    .init_file("firmware.mif"),
    .intended_device_family("Cyclone V"),
    .read_during_write_mode_port_a("NEW_DATA_NO_NBE_READ")
) ram (
    .clock0(clk),
    .address_a(ram_addr_mux),
    .data_a(req_wdata),
    .wren_a(ram_wren),
    .byteena_a(req_wstrb),
    .q_a(ram_rdata),
    .aclr0(1'b0),
    .aclr1(1'b0),
    .address_b(1'b0),
    .addressstall_a(1'b0),
    .addressstall_b(1'b0),
    .byteena_b(1'b1),
    .clock1(1'b1),
    .clocken0(1'b1),
    .clocken1(1'b1),
    .clocken2(1'b1),
    .clocken3(1'b1),
    .data_b({32{1'b0}}),
    .eccstatus(),
    .q_b(),
    .rden_a(1'b1),
    .rden_b(1'b0),
    .wren_b(1'b0)
);

// ============================================
// System registers
// ============================================
reg [31:0] sysreg_rdata;
reg [63:0] cycle_counter;
reg [2:0] color_mode_reg;
reg [9:0] fb_width_reg;
reg [9:0] fb_height_reg;
reg [15:0] fb_stride_reg;
// Analog-output framebuffer geometry (firmware keeps these = the app's geometry
// even while the LCD shows the terminal). Base is fb_app_addr (below).
reg [2:0]  analog_color_mode_reg;
reg [9:0]  analog_fb_width_reg;
reg [9:0]  analog_fb_height_reg;
reg [15:0] analog_fb_stride_reg;
reg [2:0] video_scaler_slot_reg;


reg [7:0] pal_index_reg;

// Hardware timer — countdown with auto-reload
(* ramstyle = "MLAB, no_rw_check" *) reg [31:0] ds_mem [0:7];
reg ds_copy; reg [2:0] ds_copy_at; reg [2:0] ds_copy_cmd;
wire [2:0] ds_ra = ds_copy ? ds_copy_at : req_addr[4:2];
wire [31:0] ds_word = ds_mem[ds_ra];
wire ds_wr = sysreg_wr_fire && !req_addr[8] && req_addr[7:5]==3'b001 && req_addr[4:2]<3'd6;
always @(posedge clk) if (ds_wr) ds_mem[req_addr[4:2]] <= {req_addr[4:2]==3'd0 ? 16'd0 : req_wdata[31:16], req_wdata[15:0]};
assign ds_par_we = ds_copy; assign ds_par_wa = ds_copy_at; assign ds_par_wd = ds_word;
reg [31:0] timer_period;
reg [31:0] timer_counter;
reg        timer_enable;
reg        timer_irq_pending;
assign timer_irq = timer_irq_pending & timer_enable;
assign uart_rx_irq = !uart_rx_empty;  // IRQ when UART RX FIFO has data

// External IRQ mask — bit 5=data-slot completion, bit 4=input,
// bit 3=vsync, bit 2=reserved, bit 1=link, bit 0=uart_rx.
// Bit 2 was the hardware-mixer voice-end IRQ; that IRQ is no longer routed
// into ext_irq (firmware polls mixer reg 0x824 / VOICE_END_PENDING instead).
// Bit kept reserved so firmware IRQ_MASK_* positions stay stable.
reg [5:0] irq_mask;
reg vsync_irq_pending;
reg dataslot_irq_pending;
wire input_irq_pending;
assign ext_irq = (uart_rx_irq & irq_mask[0]) |
                 (link_irq & irq_mask[1]) |
                 (vsync_irq_pending & irq_mask[3]) |
                 (input_irq_pending & irq_mask[4]) |
                 (dataslot_irq_pending & irq_mask[5]);

// Triple-buffered framebuffer
// 25-bit SDRAM half-word addresses (16-bit bus, byte addr = word addr × 2)
// Hardware feature flags — read-only, derived from variant defines at synthesis time
// Bit  0: Audio (stereo FIFO + CPU mixer)  Bit  8: FPU (RISC-V F ext)
// Bit  1: HW mixer present (OF_HW_MIXER_HW) Bit  9: Save slots
// Bit  2: Link cable                       Bit 10: GPU vertex color
// Bit  3: Analogizer                       Bit 11: GPU bilinear (alloc, not adv)
// Bit  4: GPU span renderer (always)       Bit 12: GPU alpha    (alloc, not adv)
// Bit  5: (reserved/unused)                Bit 13: GPU perspective spans
// Bit  6: MIDI (sample-based synth)        Bit 14: GPU pipelined fragments
// Bit  7: WiFi (reserved)                  Bit 15: GPU param span-list
//                                          Bit 16: GPU param span z-write
//                                          Bit 17: GPU param span z-test/write
//                                          Bit 18: GPU param span Q29 scale
//                                          Bit 19: GPU param-tri edge walker
//                                                  (CMD_DRAW_PARAM_TRI 0x49);
//                                                  gated by INCLUDE_PARAM_TRI
//                                          Bit 20: GPU vertex-triangle
//                                                  (CMD_SET_TRI_STATE 0x4A +
//                                                   CMD_DRAW_VERT_TRI 0x4B);
//                                                  gated by INCLUDE_VERT_TRI
//                                          Bit 21: GPU column list (0x4C);
//                                                  gated by INCLUDE_COLUMN_LIST
//                                          Bit 22: GPU records-only param-tri
//                                                  (0x4D); INCLUDE_PARAM_TRI_RECS
//                                          Bit 23: GPU 0x48 compact-direct
//                                                  span groups; gated by
//                                                  INCLUDE_COMPACT_SPAN
//
// Perspective and parametric span commands are implemented and covered by
// the GPU acceptance tests. Keep the caps exposed so renderers can select
// these paths without local force-enable hacks.
//
// Composed from the INCLUDE_* parameters so each target advertises what it
// actually has (apps gate on these bits via of_has_feature) while the
// shared bits are spelled exactly once.
`ifdef INCLUDE_LINK
localparam [31:0] FEAT_LINK = INCLUDE_LINK ? 32'h0000_0004 : 32'h0000_0000;
`else
localparam [31:0] FEAT_LINK = 32'h0000_0000;
`endif
// Firmware/bitstream register-contract revision, read back at sysreg
// word 35 (0x8C).  Bump TOGETHER with OS_EXPECTED_HW_CONTRACT in
// src/firmware/os/hal/regs.h whenever a register's address or semantics
// changes incompatibly; the firmware halts with a readable banner on a
// mismatch instead of booting into undefined behaviour.  Pre-versioning
// bitstreams fall through to the sysreg default read (0).
// rev 2 (2026-08-10): MiSTer F-load staging windows moved/resized so an
// engine larger than Doom's fits (app.elf -> 0x13540000/5.5 MB, os.ini ->
// 0x13AC0000/256 KB).  Pocket's map is unchanged; the rev is shared, so
// pocket bitstreams need a rebuild from this tree before shipping with the
// matching os.bin.
localparam [31:0] HW_CONTRACT_REV = 32'd2;

localparam [31:0] HW_FEATURES_RESOLVED =
    32'h0000_0001      // bit 0  OF_HW_MIXER: a 32-voice mixer is available (SET on
                       //        every target; SW-backed when bit 1 is clear)
    | 32'h0000_0010    // GPU span renderer
    | 32'h0000_4000    // GPU fragment pipeline (bit 14)
    | (INCLUDE_PARAM_SPAN_LIST ? 32'h0000_8000 : 32'h0000_0000) // bit 15
    | (INCLUDE_PERSPECTIVE ? 32'h0000_2000 : 32'h0000_0000) // bit 13
    | (INCLUDE_DEPTH ? 32'h0003_0000 : 32'h0000_0000) // bits 16..17
    | ((INCLUDE_PARAM_SPAN_Q29 != 0) ? 32'h0004_0000 : 32'h0000_0000) // bit 18 Q29 dynamic scale (os30 clears)
    | 32'h0000_0340    // MIDI(6) + FPU(8) + Save slots(9)
    | FEAT_LINK
    | (INCLUDE_ANALOGIZER ? 32'h0000_0008 : 32'h0000_0000)
    | (INCLUDE_HW_MIXER   ? 32'h0000_0002 : 32'h0000_0000)  // bit 1  OF_HW_MIXER_HW: HW
                       //        audio_mixer.v present (clear when SW mixer / OS30)
    | (INCLUDE_PARAM_TRI  ? 32'h0008_0000 : 32'h0000_0000)  // bit 19: GPU param-tri
                       //        edge walker (CMD_DRAW_PARAM_TRI 0x49).  Split
                       //        out of the bits-13..19 constant 2026-06: OS25
                       //        clears it (only Quake1 emits 0x49 → SW alias).
    | (INCLUDE_VERT_TRI   ? 32'h0010_0000 : 32'h0000_0000)  // bit 20: GPU vertex-triangle (0x4A/0x4B)
    | (INCLUDE_DIRECT_COLOR ? 32'h0000_0400 : 32'h0000_0000) // bit 10: OF_HW_GPU_VCOLOR —
                       //        truecolor RGB565 path (per-surface OF_GPU_SPAN_TRUECOLOR
                       //        flag; texel x interpolated brightness, direct framebuffer)
    | (INCLUDE_XFORM_RGB  ? 32'h0400_0000 : 32'h0000_0000)  // bit 26: OF_HW_GPU_XFORM_RGB —
                       //        GPU transform front-end truecolor + vertex cache +
                       //        per-vertex lighting (0x52/0x53/0x54/0x55/0x57).
                       //        Must track gpu_core's INCLUDE_XFORM_RGB (Pocket os30/SM64).
    | (INCLUDE_COLUMN_LIST ? 32'h0020_0000 : 32'h0000_0000) // bit 21
                       //        OF_HW_GPU_COLUMN_LIST: CMD_DRAW_COLUMN_LIST
                       //        (0x4C) 5-word column records, byte-identical
                       //        to a 0x48 column.  Parameterized 2026-06-10
                       //        (was unconditional): the lean OS30 GPU
                       //        drains 0x4C, so it must not advertise it.
    | (INCLUDE_PARAM_TRI_RECS ? 32'h0040_0000 : 32'h0000_0000) // bit 22
                       //        OF_HW_GPU_PARAM_TRI_RECS: records-only
                       //        param-tri (CMD_DRAW_PARAM_TRI_RECS 0x4D) —
                       //        per-triangle planes + verts reusing the 0x4A
                       //        sticky surface state.  The 0x4A sticky decode
                       //        is ungated in gpu_core; only the 0x4B
                       //        derivation needs INCLUDE_VERT_TRI.  OS25
                       //        clears it (ALM); OS30 keeps it — it is the
                       //        Quake2 world-pass header-dedup opcode.
                       // bit 28 OF_HW_GPU_SPAN_CONT: DO NOT ADVERTISE.  The
                       //        records-only 0x58 continuation of a long-form
                       //        0x48 was never implemented in gpu_core --
                       //        `grep "8'h58" src/fpga/` returns nothing, so
                       //        0x58 falls through the cmd_type case to
                       //        `default: cmd_class <= CMDCLS_NONE`, whose
                       //        payload drains word-by-word with NO
                       //        destination writes.  Silently dropped: the
                       //        ring stays in sync, but the spans are never
                       //        rasterised.
                       //        The caps bit shipped in fd8d626 (2026-07-27)
                       //        WITHOUT its RTL half (Verilator artifacts from
                       //        2026-07-25 reference a CMD_PARAM_SPAN_CONT
                       //        parameter and a span_header_valid reg, but
                       //        `git log -S` finds them on no ref -- the
                       //        implementation was written and lost).
                       //        SDK emitters self-gate on this bit
                       //        (of_gpu.h:1551), so with it CLEAR every list
                       //        re-sends its full 29-word header, which is the
                       //        pre-fd8d626 behaviour.
                       //        HW SYMPTOM this caused, both targets: Doom
                       //        drops whole visplanes whenever R_CheckPlane
                       //        mints adjacent visplanes with an identical
                       //        (height, picnum, lightlevel) key -- a floor
                       //        seen through two openings, or split by a
                       //        pillar -- because their 29-word headers are
                       //        byte-identical and the second is sent as
                       //        0x58.  Doom never clears the acquired buffer,
                       //        so the hole shows that buffer's content from
                       //        several presents ago (black on a fresh boot,
                       //        the intermission screen after one).
                       //        Re-advertise ONLY together with a gpu_core
                       //        0x58 implementation.
                       //        Unconditional: the long-form machinery it
                       //        rides is part of the base GPU span support.
    | (INCLUDE_COMPACT_SPAN ? 32'h0080_0000 : 32'h0000_0000)  // bit 23
                       //        OF_HW_GPU_SPAN_GROUP: 0x48 compact-direct
                       //        lane form (SDK span-group emitters).  NEW
                       //        2026-06-10 — previously implied by bit 15;
                       //        bit 15 now strictly means the long-form
                       //        record-style 0x48, which every target keeps.
    | (INCLUDE_TEX_MEM ? 32'h0200_0000 : 32'h0000_0000)       // bit 25
                       //        OF_HW_GPU_FAST_TEX: dedicated fast texture
                       //        memory present.  OS25 + MiSTer clear it (no
                       //        fast-tex chip) → caps->tex_fast_size 0 →
                       //        SDRAM textures.  OS30 keeps it.
    | ((INCLUDE_DIRECT_COLOR && INCLUDE_COMBINE) ? 32'h0800_0000 : 32'h0000_0000) // bit 27
                       //        OF_HW_GPU_COMBINE: full texel*C+D combiner
                       //        (HILITE/specular).  Gated AND with DIRECT_COLOR
                       //        (combine is truecolor-only).  A variant that
                       //        gates the combiner must clear this bit so the
                       //        app emits plain texel*shade — otherwise a gated
                       //        GPU mis-reads the biased-C/D payload words.
    | (INCLUDE_GPU_CLIP_LOAD ? 32'h2000_0000 : 32'h0000_0000)  // bit 29: OF_HW_GPU_CLIP_LOAD (0x56+0x54)
    | (INCLUDE_GPU_LIGHT     ? 32'h4000_0000 : 32'h0000_0000)  // bit 30: OF_HW_GPU_LIGHT (0x55/0x57)
    | 32'h0100_0000;   // bit 24 OF_HW_SAVE_DT_WORD: SAVE_DT_WORD (0xC8)
                       //        entry-resolved nonvolatile size commits.
                       //        UNCONDITIONAL on new bitstreams; a new OS
                       //        probes this bit and falls back to the
                       //        legacy SAVE_DT_SLOT fixed mapping when it
                       //        is absent (old bitstream) — so every
                       //        {old,new} OS x bitstream pairing behaves
                       //        no worse than before.

localparam FB_ADDR_0 = 25'h0000000;     // byte 0x000000 → CPU 0x10000000
localparam FB_ADDR_1 = 25'h0080000;     // byte 0x100000 → CPU 0x10100000
localparam FB_ADDR_2 = 25'h0100000;     // byte 0x200000 → CPU 0x10200000
localparam TERM_FB_ADDR = 25'h0180000;  // byte 0x300000 → CPU 0x10300000
reg [1:0] fb_display_idx;
reg [1:0] fb_ready_idx;
reg fb_swap_pending;
reg fb_swap_consumed_this_frame;
assign fb_swap_pending_o = fb_swap_pending;
reg term_fb_active;  // 1=scanout reads terminal FB, 0=app triple-buffered FB
reg analog_keep_app; // 1=analog output keeps the app FB while the LCD shows
                     // the terminal (Pocket LCD = Terminal); 0=analog mirrors
                     // the LCD selection (terminal included)

// V_TOTAL split: fixed NTSC/PAL value for Analogizer/SNAC adapter mode,
// firmware-computed value for normal Pocket LCD mode.  The fixed adapter
// value is derived directly from the current Analogizer settings so
// SNAC-only configurations also lock to a stable rate.
reg  [9:0] vrr_v_total_reg;
wire       analogizer_video_enabled = analogizer_settings[15];
wire [3:0] analogizer_video_mode    = analogizer_settings[13:10];
wire       analogizer_pal_mode      =
    (analogizer_video_mode == 4'h4) || (analogizer_video_mode == 4'hC);
wire       snac_configured          = (analogizer_settings[4:0] != 5'd0);
wire       vrr_fixed_rate_mode      =
    analogizer_enabled || analogizer_video_enabled || snac_configured || snac_en_reg;
wire [9:0] vrr_fixed_v_total        =
    (analogizer_video_enabled && analogizer_pal_mode) ? 10'd630 : 10'd525;
assign vrr_v_total = vrr_fixed_rate_mode ? vrr_fixed_v_total
                                         : vrr_v_total_reg;

wire [24:0] fb_app_addr = (fb_display_idx == 2'd0) ? FB_ADDR_0 :
                           (fb_display_idx == 2'd1) ? FB_ADDR_1 :
                                                      FB_ADDR_2;
wire [24:0] fb_display_addr_reg = term_fb_active ? TERM_FB_ADDR : fb_app_addr;

assign color_mode = color_mode_reg;
assign fb_display_addr = fb_display_addr_reg;
assign fb_width = fb_width_reg;
assign fb_height = fb_height_reg;
assign fb_stride = fb_stride_reg;

// Analog output framebuffer: by default MIRROR the LCD's source selection —
// terminal FB + the LCD geometry while the terminal is displayed (boot
// console, OS terminal, trap screens), app FB + ANALOG_FB_* geometry once an
// app owns the display.  Only when firmware engages Pocket LCD = Terminal
// (analog_keep_app, TERM_FB_CTRL bit 1) does the analog diverge: it keeps the
// app's triple-buffered FB while the LCD switches to the console.  The base
// follows fb_app_addr so it tracks triple-buffer flips.
wire analog_show_term = term_fb_active && !analog_keep_app;
assign analog_fb_addr    = analog_show_term ? TERM_FB_ADDR : fb_app_addr;
assign analog_color_mode = analog_show_term ? color_mode_reg : analog_color_mode_reg;
assign analog_fb_width   = analog_show_term ? fb_width_reg : analog_fb_width_reg;
assign analog_fb_height  = analog_show_term ? fb_height_reg : analog_fb_height_reg;
assign analog_fb_stride  = analog_show_term ? fb_stride_reg : analog_fb_stride_reg;
assign video_scaler_slot = video_scaler_slot_reg;

// ============================================
// CDC synchronizers
// ============================================
reg [2:0] dataslot_allcomplete_sync;
always @(posedge clk) begin
    dataslot_allcomplete_sync <= {dataslot_allcomplete_sync[1:0], dataslot_allcomplete};
end
wire dataslot_allcomplete_s = dataslot_allcomplete_sync[2];

// F2i bridge word counters: plain 2FF-per-bit bank from clk_74a.
// Stale-tolerant by contract — the value is only meaningful once the
// data-slot command has reported DONE+WR_IDLE and the source counters
// are static; a read taken mid-transfer may mix source cycles per bit.
reg [31:0] bridge_dbg_wcnt_meta, bridge_dbg_wcnt_s;
always @(posedge clk) begin
    bridge_dbg_wcnt_meta <= bridge_dbg_wcnt;
    bridge_dbg_wcnt_s    <= bridge_dbg_wcnt_meta;
end

reg [2:0] vsync_sync;
always @(posedge clk) begin
    vsync_sync <= {vsync_sync[1:0], vsync};
end
wire vsync_rising = vsync_sync[1] && !vsync_sync[2];

reg [2:0] early_vblank_sync;
always @(posedge clk) begin
    early_vblank_sync <= {early_vblank_sync[1:0], early_vblank};
end
wire early_vblank_s = early_vblank_sync[2];

reg [2:0] os_inmenu_sync;
always @(posedge clk) begin
    os_inmenu_sync <= {os_inmenu_sync[1:0], os_inmenu};
end
wire os_inmenu_s = os_inmenu_sync[2];
wire video_frozen = FREEZE_VIDEO_IN_MENU && os_inmenu_s;

function [9:0] clamp_v_total;
    input [9:0] vt;
    begin
        if (vt < 10'd514)
            clamp_v_total = 10'd514;
        else if (vt > 10'd750)
            clamp_v_total = 10'd750;
        else
            clamp_v_total = vt;
    end
endfunction

function [9:0] clamp_fb_width;
    input [15:0] w;
    begin
        if (w < 16'd1)
            clamp_fb_width = 10'd1;
        else if (w > 16'd800)
            clamp_fb_width = 10'd800;
        else
            clamp_fb_width = w[9:0];
    end
endfunction

function [9:0] clamp_fb_height;
    input [15:0] h;
    begin
        if (h < 16'd1)
            clamp_fb_height = 10'd1;
        else if (h > 16'd600)
            clamp_fb_height = 10'd600;
        else
            clamp_fb_height = h[9:0];
    end
endfunction

function [15:0] clamp_fb_stride;
    input [15:0] stride;
    reg [15:0] even_stride;
    begin
        even_stride = {stride[15:1], 1'b0};
        if (even_stride < 16'd2)
            clamp_fb_stride = 16'd2;
        else if (even_stride > 16'd2048)
            clamp_fb_stride = 16'd2048;
        else
            clamp_fb_stride = even_stride;
    end
endfunction

reg [2:0] target_ack_sync;
reg [2:0] target_done_sync;
reg [2:0] target_err_sync [2:0];
always @(posedge clk or posedge reset) begin
    if (reset) begin
        target_ack_sync <= 3'b0;
        target_done_sync <= 3'b0;
        target_err_sync[0] <= 3'b0;
        target_err_sync[1] <= 3'b0;
        target_err_sync[2] <= 3'b0;
    end else begin
        target_ack_sync <= {target_ack_sync[1:0], target_dataslot_ack};
        target_done_sync <= {target_done_sync[1:0], target_dataslot_done};
        target_err_sync[0] <= {target_err_sync[0][1:0], target_dataslot_err[0]};
        target_err_sync[1] <= {target_err_sync[1][1:0], target_dataslot_err[1]};
        target_err_sync[2] <= {target_err_sync[2][1:0], target_dataslot_err[2]};
    end
end
wire target_ack_s = target_ack_sync[2];
wire target_done_s = target_done_sync[2];
wire [2:0] target_err_s = {target_err_sync[2][2], target_err_sync[1][2], target_err_sync[0][2]};

reg rtc_valid_meta, rtc_valid_s;

`ifndef INCLUDE_LEAN_INPUT
reg [31:0] cont1_key_meta, cont1_key_s;
reg [31:0] cont1_joy_meta, cont1_joy_s;
reg [15:0] cont1_trig_meta, cont1_trig_s;
reg [31:0] cont2_key_meta, cont2_key_s;
reg [31:0] cont2_joy_meta, cont2_joy_s;
reg [15:0] cont2_trig_meta, cont2_trig_s;
reg [31:0] cont3_key_meta, cont3_key_s;
reg [31:0] cont3_joy_meta, cont3_joy_s;
reg [15:0] cont3_trig_meta, cont3_trig_s;
reg [31:0] cont4_key_meta, cont4_key_s;
reg [31:0] cont4_joy_meta, cont4_joy_s;
reg [15:0] cont4_trig_meta, cont4_trig_s;
`endif

// Controller buses are sampled state, not edge pulses.  Keep only the two
// synchronizer flops needed by this clock domain; the APF synch_2 helper also
// carries edge-detect history that these vector buses never use.
always @(posedge clk) begin
    rtc_valid_meta  <= rtc_valid;
    rtc_valid_s     <= rtc_valid_meta;

`ifndef INCLUDE_LEAN_INPUT
    cont1_key_meta  <= cont1_key;
    cont1_key_s     <= cont1_key_meta;
    cont1_joy_meta  <= cont1_joy;
    cont1_joy_s     <= cont1_joy_meta;
    cont1_trig_meta <= cont1_trig;
    cont1_trig_s    <= cont1_trig_meta;

    cont2_key_meta  <= cont2_key;
    cont2_key_s     <= cont2_key_meta;
    cont2_joy_meta  <= cont2_joy;
    cont2_joy_s     <= cont2_joy_meta;
    cont2_trig_meta <= cont2_trig;
    cont2_trig_s    <= cont2_trig_meta;

    cont3_key_meta  <= cont3_key;
    cont3_key_s     <= cont3_key_meta;
    cont3_joy_meta  <= cont3_joy;
    cont3_joy_s     <= cont3_joy_meta;
    cont3_trig_meta <= cont3_trig;
    cont3_trig_s    <= cont3_trig_meta;

    cont4_key_meta  <= cont4_key;
    cont4_key_s     <= cont4_key_meta;
    cont4_joy_meta  <= cont4_joy;
    cont4_joy_s     <= cont4_joy_meta;
    cont4_trig_meta <= cont4_trig;
    cont4_trig_s    <= cont4_trig_meta;
`endif
end

// ============================================
// Input hub: raw APF slots + compact change FIFO
// ============================================
localparam [7:0] INPUT_EVENT_SLOT_CHANGE = 8'h01;

reg [3:0] input_irq_mask;
reg       input_overflow;
reg [15:0] input_seq;

`ifdef INCLUDE_LEAN_INPUT
// One shared synchroniser: two samples of a word, two clocks apart, must agree
// before the word is stored, so it is never stored half changed. A stored
// change sets the flag for the event FIFO.
reg  [3:0]  iscan_word;      // {slot, field}: slot 1, 2, 3, 0 = pad 1 to 4; field 1 key, 2 joystick, 3 trigger
reg  [2:0]  iscan_phase;
reg  [31:0] iscan_a, iscan_b, iscan_src;
reg         iscan_same, iscan_diff;
reg  [11:0] input_chg;       // {trigger, joystick, key} of pad 4, 3, 2, 1
(* ramstyle = "MLAB, no_rw_check" *) reg [31:0] input_mem [0:15];
wire        iscan_port = (state == S_IDLE);          // the CPU reads in other states only
wire [31:0] input_mem_q = input_mem[iscan_port ? iscan_word : {input_slot_sel[1:0], input_field_sel}];
wire        iscan_store = (iscan_phase == 3'd7) && iscan_port && iscan_same && iscan_diff && (iscan_word[1:0] != 2'd0);
`ifdef INCLUDE_PAD_MEM
assign pad_addr = iscan_word;
always @(*) iscan_src = pad_word;
`else
always @(*) begin
    case (iscan_word)
        {2'd1, 2'd1}: iscan_src = cont1_key;
        {2'd1, 2'd2}: iscan_src = cont1_joy;
        {2'd1, 2'd3}: iscan_src = {16'b0, cont1_trig};
        {2'd2, 2'd1}: iscan_src = cont2_key;
        {2'd2, 2'd2}: iscan_src = cont2_joy;
        {2'd2, 2'd3}: iscan_src = {16'b0, cont2_trig};
        {2'd3, 2'd1}: iscan_src = cont3_key;
        {2'd3, 2'd2}: iscan_src = cont3_joy;
        {2'd3, 2'd3}: iscan_src = {16'b0, cont3_trig};
        {2'd0, 2'd1}: iscan_src = cont4_key;
        {2'd0, 2'd2}: iscan_src = cont4_joy;
        default:      iscan_src = {16'b0, cont4_trig};
    endcase
end
`endif
always @(posedge clk) begin
    if (reset) begin
        iscan_word  <= 4'd0;
        iscan_phase <= 3'd0;
    end else if (iscan_port || (iscan_phase < 3'd6)) begin
        iscan_phase <= iscan_phase + 3'd1;
        if (iscan_phase == 3'd7) iscan_word <= iscan_word + 4'd1;
    end
    if (iscan_phase == 3'd1 || iscan_phase == 3'd3) iscan_a <= iscan_src;
    if (iscan_phase == 3'd2) iscan_b <= iscan_a;
    if (iscan_phase == 3'd5) iscan_same <= (iscan_a == iscan_b);
    if (iscan_phase == 3'd6) iscan_diff <= (input_mem_q != iscan_b);
    if (iscan_store) input_mem[iscan_word] <= iscan_b;
end
// synthesis translate_off
integer iscan_i;
initial for (iscan_i = 0; iscan_i < 16; iscan_i = iscan_i + 1) input_mem[iscan_i] = 32'd0;
// synthesis translate_on
`else
reg [31:0] input_prev_key0, input_prev_key1, input_prev_key2, input_prev_key3;
reg [31:0] input_prev_joy0, input_prev_joy1, input_prev_joy2, input_prev_joy3;
reg [15:0] input_prev_trig0, input_prev_trig1, input_prev_trig2, input_prev_trig3;
`endif
reg [1:0]  input_scan_slot;

// Compare-before-mux: the old 80-bit cur/prev 4:1 mux pair fed ONLY the
// three != comparators below, so the mux/compare order is swappable.
// Twelve fixed per-slot comparators plus one 3-bit 4:1 result mux replace
// two 80-bit 4:1 mux banks + three comparators — same values on the same
// cycle, materially fewer ALUTs.
`ifdef INCLUDE_LEAN_INPUT
wire [2:0] input_chg_slot0 = input_chg[2:0];
wire [2:0] input_chg_slot1 = input_chg[5:3];
wire [2:0] input_chg_slot2 = input_chg[8:6];
wire [2:0] input_chg_slot3 = input_chg[11:9];
`else
wire [2:0] input_chg_slot0 = {cont1_trig_s != input_prev_trig0,
                              cont1_joy_s  != input_prev_joy0,
                              cont1_key_s  != input_prev_key0};
wire [2:0] input_chg_slot1 = {cont2_trig_s != input_prev_trig1,
                              cont2_joy_s  != input_prev_joy1,
                              cont2_key_s  != input_prev_key1};
wire [2:0] input_chg_slot2 = {cont3_trig_s != input_prev_trig2,
                              cont3_joy_s  != input_prev_joy2,
                              cont3_key_s  != input_prev_key2};
wire [2:0] input_chg_slot3 = {cont4_trig_s != input_prev_trig3,
                              cont4_joy_s  != input_prev_joy3,
                              cont4_key_s  != input_prev_key3};
`endif

reg [2:0] input_event_fields;
always @(*) begin
    case (input_scan_slot)
        2'd0:    input_event_fields = input_chg_slot0;
        2'd1:    input_event_fields = input_chg_slot1;
        2'd2:    input_event_fields = input_chg_slot2;
        default: input_event_fields = input_chg_slot3;
    endcase
end
wire [1:0] input_event_slot = input_scan_slot;
`ifdef INCLUDE_LEAN_INPUT
// The three words of a pad are visited one after the other. Its event waits
// until the scanner has moved on, so changes that arrive together stay one event.
wire       input_event_valid = input_irq_mask[input_scan_slot] && (|input_event_fields)
                            && (iscan_word[3:2] != input_scan_slot + 2'd1);
`else
wire       input_event_valid = input_irq_mask[input_scan_slot] && (|input_event_fields);
`endif

wire        input_fifo_empty;
wire        input_fifo_full;
wire [4:0]  input_fifo_count;
wire [63:0] input_fifo_dout;
wire [63:0] input_fifo_din = {
    INPUT_EVENT_SLOT_CHANGE,
    6'b0, input_event_slot,
    5'b0, input_event_fields,
    8'h00,
    16'b0, input_seq
};
wire input_fifo_pop  = (state == S_PERIPH_RD) && can_push_beat && req_is_sysreg &&
                       req_addr[8] && (req_addr[7:2] == 6'd21) && !input_fifo_empty; // INPUT_FIFO_DATA1 (0x154)
wire input_fifo_push = input_event_valid && !input_fifo_full;
reg  input_fifo_clear;

sync_fifo #(
    .WIDTH(64),
    .DEPTH(16),
    .ADDR_WIDTH(4),
    .RAMSTYLE("MLAB, no_rw_check")
) input_event_fifo (
    .clk(clk),
    .reset(reset),
    .clear(input_fifo_clear),
    .push(input_fifo_push),
    .din(input_fifo_din),
    .pop(input_fifo_pop),
    .dout(input_fifo_dout),
    .empty(input_fifo_empty),
    .full(input_fifo_full),
    .count(input_fifo_count)
);

assign input_irq_pending = !input_fifo_empty || input_overflow || snac_hw_irq_pending;

always @(posedge clk) begin
    if (reset) begin
        input_irq_mask <= 4'b0;
        input_overflow <= 1'b0;
`ifdef INCLUDE_LEAN_INPUT
        input_chg <= 12'd0;
`endif
        input_seq <= 16'd0;
        input_scan_slot <= 2'd0;
        input_fifo_clear <= 1'b1;
    end else begin
        input_fifo_clear <= 1'b0;
        input_scan_slot <= input_scan_slot + 2'd1;

        if (sysreg_wr_fire && req_addr[8] && req_addr[7:2] == 6'd1) begin // INPUT_IRQ_MASK (0x104)
            input_irq_mask <= req_wdata[3:0];
`ifdef INCLUDE_LEAN_INPUT
            input_chg <= 12'd0;
`else
            input_prev_key0 <= cont1_key_s;
            input_prev_key1 <= cont2_key_s;
            input_prev_key2 <= cont3_key_s;
            input_prev_key3 <= cont4_key_s;
            input_prev_joy0 <= cont1_joy_s;
            input_prev_joy1 <= cont2_joy_s;
            input_prev_joy2 <= cont3_joy_s;
            input_prev_joy3 <= cont4_joy_s;
            input_prev_trig0 <= cont1_trig_s;
            input_prev_trig1 <= cont2_trig_s;
            input_prev_trig2 <= cont3_trig_s;
            input_prev_trig3 <= cont4_trig_s;
`endif
        end

        if (sysreg_wr_fire && req_addr[8] && req_addr[7:2] == 6'd2) begin // INPUT_IRQ_CLEAR (0x108)
            if (req_wdata[0]) begin
                input_fifo_clear <= 1'b1;
`ifdef INCLUDE_LEAN_INPUT
                input_chg <= 12'd0;
`else
                input_prev_key0 <= cont1_key_s;
                input_prev_key1 <= cont2_key_s;
                input_prev_key2 <= cont3_key_s;
                input_prev_key3 <= cont4_key_s;
                input_prev_joy0 <= cont1_joy_s;
                input_prev_joy1 <= cont2_joy_s;
                input_prev_joy2 <= cont3_joy_s;
                input_prev_joy3 <= cont4_joy_s;
                input_prev_trig0 <= cont1_trig_s;
                input_prev_trig1 <= cont2_trig_s;
                input_prev_trig2 <= cont3_trig_s;
                input_prev_trig3 <= cont4_trig_s;
`endif
            end
            if (req_wdata[3])
                input_overflow <= 1'b0;
        end else if (input_event_valid) begin
            if (input_fifo_full) begin
                input_overflow <= 1'b1;
            end else begin
                input_seq <= input_seq + 16'd1;
                case (input_event_slot)
                    2'd0: begin
`ifdef INCLUDE_LEAN_INPUT
                        input_chg[2:0] <= 3'd0;
`else
                        input_prev_key0 <= cont1_key_s;
                        input_prev_joy0 <= cont1_joy_s;
                        input_prev_trig0 <= cont1_trig_s;
`endif
                    end
                    2'd1: begin
`ifdef INCLUDE_LEAN_INPUT
                        input_chg[5:3] <= 3'd0;
`else
                        input_prev_key1 <= cont2_key_s;
                        input_prev_joy1 <= cont2_joy_s;
                        input_prev_trig1 <= cont2_trig_s;
`endif
                    end
                    2'd2: begin
`ifdef INCLUDE_LEAN_INPUT
                        input_chg[8:6] <= 3'd0;
`else
                        input_prev_key2 <= cont3_key_s;
                        input_prev_joy2 <= cont3_joy_s;
                        input_prev_trig2 <= cont3_trig_s;
`endif
                    end
                    default: begin
`ifdef INCLUDE_LEAN_INPUT
                        input_chg[11:9] <= 3'd0;
`else
                        input_prev_key3 <= cont4_key_s;
                        input_prev_joy3 <= cont4_joy_s;
                        input_prev_trig3 <= cont4_trig_s;
`endif
                    end
                endcase
            end
        end

        if (!input_irq_mask[0]) begin
`ifdef INCLUDE_LEAN_INPUT
            input_chg[2:0] <= 3'd0;
`else
            input_prev_key0 <= cont1_key_s;
            input_prev_joy0 <= cont1_joy_s;
            input_prev_trig0 <= cont1_trig_s;
`endif
        end
        if (!input_irq_mask[1]) begin
`ifdef INCLUDE_LEAN_INPUT
            input_chg[5:3] <= 3'd0;
`else
            input_prev_key1 <= cont2_key_s;
            input_prev_joy1 <= cont2_joy_s;
            input_prev_trig1 <= cont2_trig_s;
`endif
        end
        if (!input_irq_mask[2]) begin
`ifdef INCLUDE_LEAN_INPUT
            input_chg[8:6] <= 3'd0;
`else
            input_prev_key2 <= cont3_key_s;
            input_prev_joy2 <= cont3_joy_s;
            input_prev_trig2 <= cont3_trig_s;
`endif
        end
        if (!input_irq_mask[3]) begin
`ifdef INCLUDE_LEAN_INPUT
            input_chg[11:9] <= 3'd0;
`else
            input_prev_key3 <= cont4_key_s;
            input_prev_joy3 <= cont4_joy_s;
            input_prev_trig3 <= cont4_trig_s;
`endif
        end
`ifdef INCLUDE_LEAN_INPUT
        // Last, so that a new change wins over a clear in the same clock.
        if (iscan_store) begin
            case (iscan_word[3:2])
                2'd1:    input_chg[2:0]  <= input_chg[2:0]  | (3'd1 << (iscan_word[1:0] - 2'd1));
                2'd2:    input_chg[5:3]  <= input_chg[5:3]  | (3'd1 << (iscan_word[1:0] - 2'd1));
                2'd3:    input_chg[8:6]  <= input_chg[8:6]  | (3'd1 << (iscan_word[1:0] - 2'd1));
                default: input_chg[11:9] <= input_chg[11:9] | (3'd1 << (iscan_word[1:0] - 2'd1));
            endcase
        end
`endif
    end
end

// ============================================
// System register write logic
// ============================================
reg sysreg_wr_fire;

// Command state tracking: latch ACK/DONE per-command so firmware
// never sees stale status from a previous command.
// ds_cmd_active: set when DS_COMMAND fires, cleared when DONE is captured.
// ds_ack_latched/ds_done_latched: captured from CDC'd bridge signals
//   only during the active command window.
reg ds_cmd_active;
reg ds_ack_latched;
reg ds_done_latched;
reg ds_ack_seen_low;    // Must see ACK go low before accepting new ACK (prevents stale capture)
reg ds_done_seen_low;   // Must see DONE go low before accepting new DONE (prevents stale capture)
reg [2:0] ds_err_latched;

always @(posedge clk) begin
    if (reset) begin
        cycle_counter <= 0;
        color_mode_reg <= 0;
        fb_width_reg <= 10'd320;
        fb_height_reg <= 10'd240;
        fb_stride_reg <= 16'd320;
        analog_color_mode_reg <= 3'd0;
        analog_fb_width_reg <= 10'd320;
        analog_fb_height_reg <= 10'd240;
        analog_fb_stride_reg <= 16'd320;
        video_scaler_slot_reg <= 3'd0;
        fb_display_idx <= 2'd0;
        fb_ready_idx <= 2'd0;
        fb_swap_pending <= 1'b0;
        fb_swap_consumed_this_frame <= 1'b0;
        term_fb_active <= 1'b1;  // terminal FB visible by default at boot
        analog_keep_app <= 1'b0; // analog mirrors the LCD (terminal incl.)
        vrr_v_total_reg <= 10'd525;
        pal_wr <= 0;
        pal_addr <= 0;
        pal_data <= 0;
        pal_commit <= 0;
        pal_index_reg <= 0;
        target_dataslot_read <= 0;
        target_dataslot_write <= 0;
        target_dataslot_openfile <= 0;
        target_dataslot_getfile <= 0;
        ds_cmd_active <= 0;
        ds_ack_latched <= 0;
        ds_done_latched <= 0;
        ds_ack_seen_low <= 1;
        ds_done_seen_low <= 1;
        ds_err_latched <= 0;
        shutdown_ack <= 0;
        timer_period <= 0; ds_copy <= 0; ds_copy_at <= 0; ds_copy_cmd <= 0; ds_par_far <= 0;
        timer_counter <= 0;
        timer_enable <= 0;
        timer_irq_pending <= 0;
        irq_mask <= 6'b0;
        vsync_irq_pending <= 0;
        dataslot_irq_pending <= 0;
        save_dt_slot <= 0;
        save_dt_size <= 0;
        save_dt_commit <= 0;
        save_dt_word <= 0;
        save_dt_word_mode <= 0;
        analogizer_cpu_wr_toggle <= 0;
        analogizer_cpu_wr_settings <= 0;
        analogizer_cpu_wr_hoffset <= 0;
        analogizer_cpu_wr_voffset <= 0;
        dt_query_addr <= 0;
        dt_query_toggle <= 0;
        snac_en_reg <= 0;
        snac_mode_reg <= 0;
        snac_div_reg <= 16'd499;  // default: 100KHz at 100MHz
        snac_tx_reg <= 0;
        snac_gpio_out_reg <= 8'hFF; // idle high
        snac_gpio_dir_reg <= 8'h03; // bits [1:0] output by default (OUT1, OUT2)
        snac_start_pulse <= 0;
        snac_bit_count_reg <= 0;
        snac_latch_en_reg <= 0;
        snac_hw_enable_reg <= 1'b0;
        snac_hw_fast_reg <= 1'b0;
        snac_hw_clear_edges_pulse <= 1'b0;
        /* mix_* reset lives in the main FSM always block
         * to avoid Quartus multi-driver errors (10028).  Verilator
         * tolerates split drivers if the conflict is provably
         * non-overlapping; Quartus does not. */
    end else begin
        cycle_counter <= cycle_counter + 1;
        pal_wr <= 0;
        pal_commit <= 0;
        snac_start_pulse <= 0;
        snac_hw_clear_edges_pulse <= 1'b0;

        // Hardware timer countdown
        if (timer_enable && timer_period != 0) begin
            if (timer_counter == 1) begin
                timer_counter <= timer_period;
                timer_irq_pending <= 1;
            end else begin
                timer_counter <= timer_counter - 1;
            end
        end

        if (ds_copy) begin
            ds_copy_at <= ds_copy_at + 1'b1;
            if (ds_copy_at == 3'd1) ds_par_far <= ds_word[31];
            if (ds_copy_at == 3'd6) begin
                ds_copy <= 0;
                target_dataslot_read <= ds_copy_cmd==3'd1; target_dataslot_write <= ds_copy_cmd==3'd2;
                target_dataslot_openfile <= ds_copy_cmd==3'd3; target_dataslot_getfile <= ds_copy_cmd==3'd4;
            end
        end else if (target_ack_s) begin
            target_dataslot_read <= 0;
            target_dataslot_write <= 0;
            target_dataslot_openfile <= 0;
            target_dataslot_getfile <= 0;
        end

        // Latch ACK/DONE from bridge only during active command.
        // Guard: must see signal LOW before accepting HIGH, to prevent
        // capturing stale ACK/DONE from the previous command that
        // hasn't fully deasserted through the CDC yet.
        //
        // Note: ds_done_seen_low is NOT gated on ds_ack_latched.
        // The bridge clears done (DATASLOTOP) before the host ACKs.
        // If the bridge completes fast, done goes LOW→HIGH before
        // ACK arrives. Gating on ds_ack_latched would miss the LOW
        // transition and hang forever waiting for DONE.
        if (ds_cmd_active) begin
            if (!target_ack_s && !ds_ack_latched)
                ds_ack_seen_low <= 1;
            if (ds_ack_seen_low && target_ack_s && !ds_ack_latched)
                ds_ack_latched <= 1;
            if (!target_done_s && !ds_done_latched)
                ds_done_seen_low <= 1;
            if (ds_done_seen_low && target_done_s && ds_ack_latched && !ds_done_latched) begin
                ds_done_latched <= 1;
                ds_err_latched <= target_err_s;
                ds_cmd_active <= 0;
                dataslot_irq_pending <= 1'b1;
                /* Deassert the command-type trigger once the bridge
                 * says DONE, so the next DS_COMMAND write generates a
                 * fresh 0→1 edge for core_bridge_cmd.v's edge detector.
                 * Without this, back-to-back same-type commands
                 * (e.g. two GETFILEs) never fire the second queue and
                 * time out waiting for ACK. */
                target_dataslot_read     <= 0;
                target_dataslot_write    <= 0;
                target_dataslot_openfile <= 0;
                target_dataslot_getfile  <= 0;
            end
        end

        if (sysreg_wr_fire && !req_addr[8]) begin
            case (req_addr[7:2])
                6'd3: begin  // TERM_FB_CTRL
                    term_fb_active <= req_wdata[0];
                    // Bit 1: Pocket LCD = Terminal — analog keeps the app FB
                    // while the LCD shows the console.
                    analog_keep_app <= req_wdata[1];
                end
                6'd28: color_mode_reg <= req_wdata[2:0];  // offset 0x70
                6'd6: if (req_wdata[0]) begin
                    fb_ready_idx <= req_wdata[2:1];
                    fb_swap_pending <= 1'b1;
                end
                6'd14: begin
                    if (!(ds_copy || target_dataslot_read || target_dataslot_write || target_dataslot_openfile || target_ack_s)) begin
                        ds_copy <= 1; ds_copy_at <= 0; ds_copy_cmd <= req_wdata[2:0];
                        target_dataslot_read <= 0;
                        target_dataslot_write <= 0;
                        target_dataslot_openfile <= 0;
                        target_dataslot_getfile <= 0;
                        // Reset status latches for new command
                        ds_cmd_active <= 1;
                        ds_ack_latched <= 0;
                        ds_done_latched <= 0;
                        ds_ack_seen_low <= 0;
                        ds_done_seen_low <= 0;
                        ds_err_latched <= 0;
                        dataslot_irq_pending <= 1'b0;
                    end
                end
                6'd15: begin  // DS_STATUS (0x3C) bit 7 W1C clears data-slot IRQ pending
                    if (req_wdata[7])
                        dataslot_irq_pending <= 1'b0;
                end
                6'd16: begin
                    pal_index_reg <= req_wdata[7:0];
                    pal_commit <= req_wdata[31];
                end
                6'd17: begin
                    pal_wr <= 1;
                    pal_addr <= pal_index_reg;
                    pal_data <= req_wdata[23:0];
                    pal_index_reg <= pal_index_reg + 1;
                end

                6'd18: begin                            // SAVE_DT_SLOT (0x48)
                    save_dt_slot <= req_wdata[3:0];
                    // Selecting by slot re-arms the legacy fixed mapping.
                    save_dt_word_mode <= 1'b0;
                end
                6'd19: begin                               // SAVE_DT_SIZE (0x4C) — write triggers commit
                    save_dt_size <= req_wdata;
                    save_dt_commit <= ~save_dt_commit;
                end
                6'd50: begin                               // SAVE_DT_WORD (0xC8)
                    // Latch a raw datatable word address and ARM
                    // word-addressed routing for the next SAVE_DT_SIZE
                    // commit (entry-resolved nonvolatile sizes; see the
                    // port comment).  SAVE_DT_SLOT re-arms legacy mode.
                    save_dt_word <= req_wdata[9:0];
                    save_dt_word_mode <= 1'b1;
                end

`ifdef INCLUDE_ANALOGIZER
                6'd32: begin  // ANALOGIZER_SETTINGS (0x80)
                    analogizer_cpu_wr_settings <= req_wdata;
                    analogizer_cpu_wr_toggle[0] <= ~analogizer_cpu_wr_toggle[0];
                end
                6'd33: begin  // ANALOGIZER_H_OFFSET (0x84)
                    analogizer_cpu_wr_hoffset <= req_wdata;
                    analogizer_cpu_wr_toggle[1] <= ~analogizer_cpu_wr_toggle[1];
                end
                6'd34: begin  // ANALOGIZER_V_OFFSET (0x88)
                    analogizer_cpu_wr_voffset <= req_wdata;
                    analogizer_cpu_wr_toggle[2] <= ~analogizer_cpu_wr_toggle[2];
                end
`endif

`ifdef INCLUDE_ANALOGIZER
                // SNAC Shifter + GPIO registers (0xA0-0xAC).  Gated on
                // INCLUDE_ANALOGIZER: targets without it (Pocket OS30) never
                // write the snac_*_reg file, so it folds to constant 0 (the
                // ~77 register FFs prune) and snac_enable -> 0 (UART mode).
                6'd40: begin  // SNAC_CTRL (0xA0)
                    snac_en_reg   <= req_wdata[7];
                    snac_mode_reg <= req_wdata[9:8];
                    if (req_wdata[7])
                        snac_hw_enable_reg <= 1'b0;
                    // Start a shift if bit[0] set and shifter not busy
                    if (req_wdata[0] && !snac_busy) begin
                        snac_start_pulse  <= 1;
                        snac_bit_count_reg <= req_wdata[5:1];
                        snac_latch_en_reg  <= req_wdata[6];
                    end
                end
                6'd41: snac_div_reg <= req_wdata[15:0];   // SNAC_DIV (0xA4)
                6'd42: snac_tx_reg  <= req_wdata;          // SNAC_DATA (0xA8)
                6'd43: begin                                // SNAC_GPIO (0xAC)
                    snac_gpio_out_reg <= req_wdata[7:0];
                    snac_gpio_dir_reg <= req_wdata[15:8];
                end
`endif

                6'd44: begin  // SYS_SHUTDOWN (0xB0)
                    shutdown_ack <= req_wdata[0];
                end

                // Hardware timer (0xB4-0xB8)
                6'd45: begin  // TIMER_PERIOD (0xB4)
                    timer_period <= req_wdata;
                    timer_counter <= req_wdata;
                end
                6'd46: begin  // TIMER_CTRL (0xB8)
                    timer_enable <= req_wdata[0];
                    if (req_wdata[1]) timer_irq_pending <= 0;
                end

                // Datatable slot size query (0x90)
                6'd36: begin
                    dt_query_addr <= req_wdata[9:0];
                    dt_query_toggle <= ~dt_query_toggle;
                end


                6'd39: vsync_irq_pending <= 0;                    // VSYNC_IRQ_CLEAR (0x9C) W1C
                6'd55: vrr_v_total_reg <= clamp_v_total(req_wdata[9:0]); // VIDEO_VTOTAL (0xDC)
                6'd57: begin                                      // FB_MODE_SIZE (0xE4)
                    fb_width_reg <= clamp_fb_width(req_wdata[15:0]);
                    fb_height_reg <= clamp_fb_height(req_wdata[31:16]);
                end
                6'd58: fb_stride_reg <= clamp_fb_stride(req_wdata[15:0]); // FB_MODE_STRIDE (0xE8)
                6'd59: video_scaler_slot_reg <= req_wdata[2:0];   // VIDEO_SCALER_MODE (0xEC)
                6'd60: begin                                      // ANALOG_FB_SIZE (0xF0)
                    analog_fb_width_reg  <= clamp_fb_width(req_wdata[15:0]);
                    analog_fb_height_reg <= clamp_fb_height(req_wdata[31:16]);
                end
                6'd61: analog_fb_stride_reg <= clamp_fb_stride(req_wdata[15:0]); // ANALOG_FB_STRIDE (0xF4)
                6'd62: analog_color_mode_reg <= req_wdata[2:0];   // ANALOG_COLOR_MODE (0xF8)
                6'd63: irq_mask <= req_wdata[5:0];             // IRQ_MASK (0xFC)

                default: ;
            endcase
        end

        if (sysreg_wr_fire && req_addr[8]) begin
            case (req_addr[7:2])
`ifdef INCLUDE_ANALOGIZER_VGA
                6'd24: {snac_hw_fast_reg, snac_hw_enable_reg} <= {req_wdata[2], req_wdata[0]}; // SNAC_HW_CTRL (0x160)
`endif
`ifdef INCLUDE_ANALOGIZER
                6'd24: begin  // SNAC_HW_CTRL (0x160) — bit 1 reserved
                    snac_hw_enable_reg <= req_wdata[0];
                    snac_hw_fast_reg   <= req_wdata[2];
                    if (req_wdata[0])
                        snac_en_reg <= 1'b0;
                end
                6'd31: begin  // SNAC_HW_CLEAR (0x17C)
                    // bit 0 (irq-clear) retired: snac_hw_irq_pending is hardwired 0
                    snac_hw_clear_edges_pulse <= req_wdata[1];
                end
`endif
                default: ;
            endcase
        end

        // Vsync IRQ — set on every vsync rising edge, cleared by W1C at 0x9C
        if (vsync_rising && !video_frozen)
            vsync_irq_pending <= 1'b1;

        // Triple buffer swap. Vsync is the normal consume point; the early
        // vblank level lets a just-late frame catch the same refresh before
        // visible scanout starts.  Only one pending swap may be consumed per
        // display frame, so a new GPU CMD_FLIP arriving after a real vsync
        // consume waits for the next frame instead of skipping a frame that
        // was already presented.
        if (vsync_rising && !video_frozen)
            fb_swap_consumed_this_frame <= 1'b0;
        if (!video_frozen && fb_swap_pending && vsync_rising) begin
            fb_display_idx <= fb_ready_idx;
            fb_swap_pending <= 1'b0;
            fb_swap_consumed_this_frame <= 1'b1;
        end else if (!video_frozen && fb_swap_pending && early_vblank_s &&
                     !fb_swap_consumed_this_frame) begin
            fb_display_idx <= fb_ready_idx;
            fb_swap_pending <= 1'b0;
            fb_swap_consumed_this_frame <= 1'b1;
        end

        // CMD_FLIP side-port — single-cycle pulse from gpu_core after
        // its m_wr_* drain completes. Placed LAST so its assignments
        // override the sysreg-path kernel write and consume path above
        // (later non-blocking wins on same-cycle conflicts).
        if (gpu_swap_req) begin
            fb_ready_idx    <= gpu_swap_idx;
            fb_swap_pending <= 1'b1;
        end

    end
end

wire        sysreg_input_page  = req_addr[8];
wire [5:0]  sysreg_word        = req_addr[7:2];
wire        input_slot_read    = sysreg_input_page
                               && (req_addr[7:4] >= 4'h1)
                               && (req_addr[7:4] <= 4'h4);
`ifndef INCLUDE_LEAN_INPUT
reg [31:0] input_slot_key_rdata;
reg [31:0] input_slot_joy_rdata;
reg [15:0] input_slot_trig_rdata;
`endif
reg        input_slot_irq_en_rdata;
reg [31:0] input_slot_rdata;

// Shared input-slot read mux selects.  On the input page (0x110-0x14C) the
// slot/field decode straight from the address.  Low-page sysreg words
// 6'd20..25 (legacy cont1/cont2 key/joy/trig readback) carry the SAME data
// the slot mux already selects, so remap them onto it instead of keeping
// six duplicate 32-bit sources alive in the sysreg_rdata tree.  Both paths
// are combinational into sysreg_rdata, so the S_PERIPH_RD_LATCH capture
// sees identical values at identical times.
wire low_page_cont_read = !sysreg_input_page &&
                          (sysreg_word >= 6'd20) && (sysreg_word <= 6'd25);
reg [3:0] input_slot_sel;
reg [1:0] input_field_sel;
always @(*) begin
    if (low_page_cont_read) begin
        // words 20/21/22 -> cont1 (slot 1) key/joy/trig
        // words 23/24/25 -> cont2 (slot 2) key/joy/trig
        input_slot_sel = (sysreg_word <= 6'd22) ? 4'h1 : 4'h2;
        case (sysreg_word)
            6'd20, 6'd23: input_field_sel = 2'd1; // key
            6'd21, 6'd24: input_field_sel = 2'd2; // joy
            default:      input_field_sel = 2'd3; // trig
        endcase
    end else begin
        input_slot_sel  = req_addr[7:4];
        input_field_sel = req_addr[3:2];
    end
end

`ifdef INCLUDE_LEAN_INPUT
always @(*) begin
    case (input_slot_sel)
        4'h1:    input_slot_irq_en_rdata = input_irq_mask[0];
        4'h2:    input_slot_irq_en_rdata = input_irq_mask[1];
        4'h3:    input_slot_irq_en_rdata = input_irq_mask[2];
        default: input_slot_irq_en_rdata = input_irq_mask[3];
    endcase
    input_slot_rdata = (input_field_sel == 2'd0) ? {23'b0, input_slot_irq_en_rdata, 7'b0, 1'b1} : input_mem_q;
end
`else
always @(*) begin
    case (input_slot_sel)
        4'h1: begin
            input_slot_key_rdata    = cont1_key_s;
            input_slot_joy_rdata    = cont1_joy_s;
            input_slot_trig_rdata   = cont1_trig_s;
            input_slot_irq_en_rdata = input_irq_mask[0];
        end
        4'h2: begin
            input_slot_key_rdata    = cont2_key_s;
            input_slot_joy_rdata    = cont2_joy_s;
            input_slot_trig_rdata   = cont2_trig_s;
            input_slot_irq_en_rdata = input_irq_mask[1];
        end
        4'h3: begin
            input_slot_key_rdata    = cont3_key_s;
            input_slot_joy_rdata    = cont3_joy_s;
            input_slot_trig_rdata   = cont3_trig_s;
            input_slot_irq_en_rdata = input_irq_mask[2];
        end
        default: begin
            input_slot_key_rdata    = cont4_key_s;
            input_slot_joy_rdata    = cont4_joy_s;
            input_slot_trig_rdata   = cont4_trig_s;
            input_slot_irq_en_rdata = input_irq_mask[3];
        end
    endcase

    case (input_field_sel)
        2'd0: input_slot_rdata = {23'b0, input_slot_irq_en_rdata, 7'b0, 1'b1};
        2'd1: input_slot_rdata = input_slot_key_rdata;
        2'd2: input_slot_rdata = input_slot_joy_rdata;
        default: input_slot_rdata = {16'b0, input_slot_trig_rdata};
    endcase
end
`endif

// System register read mux
always @(*) begin
    sysreg_rdata = 32'h0;
    if (sysreg_input_page) begin
        // Input hub (0x100-0x158): raw APF slots + compact event FIFO.
        if (input_slot_read) begin
            sysreg_rdata = input_slot_rdata;
        end else begin
            case (sysreg_word)
                6'd0:  sysreg_rdata = {19'b0, input_fifo_count, 4'b0,
                                        input_overflow, input_fifo_full,
                                        input_fifo_empty, input_irq_pending}; // INPUT_STATUS
                6'd1:  sysreg_rdata = {28'b0, input_irq_mask};         // INPUT_IRQ_MASK
                6'd3:  sysreg_rdata = {16'b0, input_seq};              // INPUT_SEQ
                6'd20: sysreg_rdata = input_fifo_dout[31:0];           // INPUT_FIFO_DATA0
                6'd21: sysreg_rdata = input_fifo_dout[63:32];          // INPUT_FIFO_DATA1
                6'd22: sysreg_rdata = {27'b0, input_fifo_count};       // INPUT_FIFO_COUNT
                6'd24: sysreg_rdata = {snac_hw_debug_status, 14'b0,
                                        snac_hw_irq_pending,
                                        snac_hw_valid,
                                        5'b0,
                                        snac_hw_fast_reg,
                                        1'b0,  /* bit 1 reserved (was analog) */
                                        snac_hw_enable_reg};             // SNAC_HW_CTRL
                6'd25: sysreg_rdata = {16'b0, snac_hw_buttons};         // SNAC_HW_BUTTONS
                6'd26: sysreg_rdata = {16'b0, snac_hw_pressed};         // SNAC_HW_PRESSED
                6'd27: sysreg_rdata = {16'b0, snac_hw_released};        // SNAC_HW_RELEASED
                6'd28: sysreg_rdata = {snac_hw_ly, snac_hw_lx};         // SNAC_HW_JOY_L
                6'd29: sysreg_rdata = {snac_hw_ry, snac_hw_rx};         // SNAC_HW_JOY_R
                6'd30: sysreg_rdata = {snac_hw_debug_status, 8'b0,
                                        snac_hw_released[3:0],
                                        snac_hw_pressed[3:0],
                                        snac_hw_buttons[7:0]};           // SNAC_HW_DEBUG
                6'd32: sysreg_rdata = {16'b0, snac_hw_raw_buttons};     // SNAC_HW_RAW_BUTTONS
                default: ;
            endcase
        end
    end else begin
        case (sysreg_word)
            6'd0:  sysreg_rdata = {30'b0, dataslot_allcomplete_s, 1'b1};
            6'd1:  sysreg_rdata = cycle_counter[31:0];
            6'd2:  sysreg_rdata = cycle_counter[63:32];
            6'd3:  sysreg_rdata = {30'b0, analog_keep_app, term_fb_active};  // TERM_FB_CTRL
            6'd28: sysreg_rdata = {29'b0, color_mode_reg};
            6'd4:  sysreg_rdata = {7'b0, fb_display_addr_reg};
            6'd5:  sysreg_rdata = {30'b0, fb_display_idx};
            6'd6:  sysreg_rdata = {29'b0, fb_display_idx, fb_swap_pending};
            // DS_BRIDGE_WCNT (0x1C): F2i per-DS-command bridge word
            // counters + drop stickies (see port comment).  Read-only;
            // quasi-static after DS_STATUS DONE+WR_IDLE.
`ifdef EXCLUDE_SYSREG_DIAG_READBACK
            // Lean readback (os30): only the CRAM0-overrun sticky that
            // file.c checks; the word counters and the write-only data-slot
            // staging words (8-13, written by boot.c, never read) prune.
            6'd7:  sysreg_rdata = {bridge_dbg_wcnt_s[31], 31'b0};
`else
            6'd7:  sysreg_rdata = bridge_dbg_wcnt_s;
            6'd8:  sysreg_rdata = ds_word;
            6'd9:  sysreg_rdata = ds_word;
            6'd10: sysreg_rdata = ds_word;
            6'd11: sysreg_rdata = ds_word;
            6'd12: sysreg_rdata = ds_word;
            6'd13: sysreg_rdata = ds_word;
`endif
            6'd15: sysreg_rdata = {24'b0, dataslot_irq_pending, bridge_wr_idle,
                                    ~target_ack_s, ds_err_latched,
                                    ds_done_latched, ds_ack_latched};
            6'd16: sysreg_rdata = {pal_busy, 23'b0, pal_index_reg};
            // 0x44 (PAL_DATA write) has no meaningful read-back.
            // Legacy cont1/cont2 key/joy/trig: aliased onto the shared
            // input-slot read mux (see low_page_cont_read above) so the six
            // duplicate 32-bit sources collapse into one.
            6'd20, 6'd21, 6'd22,
            6'd23, 6'd24, 6'd25:
                   sysreg_rdata = input_slot_rdata;
            6'd26: sysreg_rdata = app_id;
            6'd32: sysreg_rdata = analogizer_settings;             // ANALOGIZER_SETTINGS
            6'd35: sysreg_rdata = HW_CONTRACT_REV;                 // HW_CONTRACT_REV
`ifndef EXCLUDE_SYSREG_DIAG_READBACK
            // Read 0 in lean builds: mouse speed and the Analogizer offsets
            // have no reader without INCLUDE_ANALOGIZER, and video.c's
            // write-refusal / short-fetch watchdog is inert at 0.
            6'd27: sysreg_rdata = mouse_speed_pct;                 // MOUSE_SPEED_PCT (0x6C)
            6'd33: sysreg_rdata = analogizer_hoffset;              // ANALOGIZER_H_OFFSET
            6'd34: sysreg_rdata = analogizer_voffset;              // ANALOGIZER_V_OFFSET
            6'd51: sysreg_rdata = sdram_wlast_err;                // SDRAM_WLAST_ERR (0xCC)
            6'd52: sysreg_rdata = scanout_fetch_diag;             // SCANOUT_FETCH_DIAG (0xD0)
`endif
            6'd36: sysreg_rdata = {dt_query_valid, dt_query_data[30:0]};
            6'd37: sysreg_rdata = dt_query_data;                    // DT_QUERY_DATA full 32-bit result
            6'd38: sysreg_rdata = HW_FEATURES_RESOLVED;                     // HW_FEATURES
            6'd39: sysreg_rdata = {31'b0, vsync_irq_pending};      // VSYNC_IRQ_PENDING
            // SNAC Shifter + GPIO registers (0xA0-0xAC)
            6'd40: sysreg_rdata = {22'b0, snac_mode_reg, snac_en_reg, 6'b0, snac_busy};
            6'd41: sysreg_rdata = {16'b0, snac_div_reg};
            6'd42: sysreg_rdata = snac_rx_data;
            6'd43: sysreg_rdata = {16'b0, snac_pin_dir, snac_pin_in_sync};
            // Shutdown handshake
            6'd44: sysreg_rdata = {31'b0, shutdown_pending};
            // Hardware timer (period/counter are write-only to firmware)
`ifndef EXCLUDE_SYSREG_DIAG_READBACK
            6'd45: sysreg_rdata = timer_period;
            6'd47: sysreg_rdata = timer_counter;
`endif
            6'd46: sysreg_rdata = {30'b0, timer_irq_pending, timer_enable};
            // Live swap state. Legacy event counters read as zero.
            6'd48: sysreg_rdata = {12'b0,
                                    term_fb_active,
                                    2'b0,
                                    8'b0,
                                    4'b0,
                                    fb_ready_idx,
                                    fb_display_idx,
                                    fb_swap_pending};
            // RTC epoch seconds from the APF host (0xC4).  Reads 0 until the
            // bridge has latched the host RTC command; the value itself is
            // quasi-static after rtc_valid rises, so sampling it raw behind
            // the synced valid is safe.
            6'd49: sysreg_rdata = rtc_valid_s ? rtc_epoch_seconds : 32'b0;
`ifndef EXCLUDE_SYSREG_DIAG_READBACK
            6'd50: sysreg_rdata = {21'b0, save_dt_word_mode, save_dt_word};  // SAVE_DT_WORD + armed flag (diagnostic)
`endif
            // Display timing live readback.
            6'd55: sysreg_rdata = {22'b0, vrr_v_total};
`ifdef INCLUDE_CLK_AUTOTUNE
            // CLK_FREQ_HZ (0xD4), self-tuning build: runtime-selected.
            // hps_clk_ctrl[2] = "running at 90 MHz" from clk_autotune
            // (quasi-static long before os.bin reads this).
            6'd53: sysreg_rdata = hps_clk_ctrl[2] ? 32'd90_000_000 : CLK_HZ;
`elsif INCLUDE_OS30_SDRAM166
            6'd53: sysreg_rdata = CLK_HZ; // 83 MHz CPU/peripheral counters
`elsif INCLUDE_CLK90
            6'd53: sysreg_rdata = CLK_HZ;   // CLK_FREQ_HZ (0xD4), 90 MHz build
`elsif INCLUDE_CLK95
            6'd53: sysreg_rdata = CLK_HZ;   // CLK_FREQ_HZ (0xD4), 95 MHz build
`elsif INCLUDE_CLK96
            // CLK_FREQ_HZ (0xD4).  Emitted ONLY for reduced-clock builds so
            // every existing 100 MHz variant keeps a bit-identical netlist;
            // on those, 0xD4 falls through to the default read value and
            // firmware falls back to its compile-time frequency.
            6'd53: sysreg_rdata = CLK_HZ;
`endif
            6'd56: sysreg_rdata = 32'b0;  // swap hold retired
`ifndef EXCLUDE_SYSREG_DIAG_READBACK
            6'd57: sysreg_rdata = {6'b0, fb_height_reg, 6'b0, fb_width_reg};
            6'd58: sysreg_rdata = {16'b0, fb_stride_reg};
            6'd59: sysreg_rdata = {29'b0, video_scaler_slot_reg};
`endif
            6'd63: sysreg_rdata = {26'b0, irq_mask};
            default: ;
        endcase
    end
end

// ============================================
// Peripheral read data mux
// ============================================
// ============================================
// UART RX FIFO — 1024-byte buffer so CPU doesn't have to read every byte within 10μs.
// Pin to M10K: without the hint Quartus can fall back to MLAB under ALM pressure
// (each MLAB burns an ALM pair), so at 82% ALM util this 8 Kb array adds ~20-30
// ALMs needlessly.  One M10K block is trivially cheap here.
// ============================================
(* ramstyle = "M10K" *)
reg [7:0]  uart_rx_fifo [0:1023];
reg [9:0]  uart_rx_wr_ptr;
reg [9:0]  uart_rx_rd_ptr;
wire [9:0] uart_rx_count = uart_rx_wr_ptr - uart_rx_rd_ptr;
wire       uart_rx_empty = (uart_rx_wr_ptr == uart_rx_rd_ptr);
wire       uart_rx_full  = (uart_rx_count == 10'd1023);

// CPU reads the byte at rd_ptr
wire [7:0] uart_rx_data  = uart_rx_fifo[uart_rx_rd_ptr];
wire       uart_rx_valid = !uart_rx_empty;

always @(posedge clk) begin
    if (reset) begin
        uart_rx_wr_ptr <= 0;
        uart_rx_rd_ptr <= 0;
    end else begin
        // Write: new byte from UART RX module
        if (uart_rx_dv && !uart_rx_full) begin
            uart_rx_fifo[uart_rx_wr_ptr[9:0]] <= uart_rx_byte;
            uart_rx_wr_ptr <= uart_rx_wr_ptr + 10'd1;
        end
        // Read: CPU reads the RX register → advance rd_ptr
        if (state == S_PERIPH_RD && can_push_beat && req_is_uart && req_addr[3:2] == 2'b10 && !uart_rx_empty)
            uart_rx_rd_ptr <= uart_rx_rd_ptr + 10'd1;
    end
end

// ============================================
// UART TX — single-byte passthrough.  The kernel maintains its own
// software TX ring (terminal.c uart_tx_ring) and polls UART_TX_RDY
// before each write, so the FPGA-side FIFO would just duplicate
// that buffering for ~50 ALMs.  Drop it: pulse uart_tx_dv with the
// CPU's write data when uart_tx is idle, drop the byte if not.
// ============================================
reg uart_tx_fifo_we;       // pulse from FSM on UART_TX_DATA write
reg [7:0] uart_tx_fifo_din; // CPU's write data, latched

wire uart_tx_idle = !uart_tx_active;
wire uart_tx_rdy  = !uart_tx_active;

always @(posedge clk) begin
    if (reset) begin
        uart_tx_dv   <= 0;
        uart_tx_byte <= 0;
    end else begin
        uart_tx_dv <= 0;
        if (uart_tx_fifo_we && !uart_tx_active) begin
            uart_tx_byte <= uart_tx_fifo_din;
            uart_tx_dv   <= 1'b1;
        end
    end
end

// UART read data mux:
//   0x4F000000 (offset 0x00): status
//     bit 0  = 1               (UART present marker)
//     bit 1  = uart_tx_rdy     (TX accepts a byte right now)
//     bit 2  = uart_rx_valid   (RX has data)
//     bit 3  = uart_tx_idle    (uart_tx not shifting; same as TX_RDY now
//                               that the FPGA TX FIFO is gone)
//     bits [17:8] = uart_rx_count (RX FIFO depth, 10 bits)
//   0x4F000004 (offset 0x04): TX data (write-only, reads as 0)
//   0x4F000008 (offset 0x08): RX data (read pops from FIFO)
wire [31:0] uart_rdata = (req_addr[3:2] == 2'b00) ?
        {14'b0, uart_rx_count, 4'b0,
         uart_tx_idle, uart_rx_valid, uart_tx_rdy, 1'b1}
    : (req_addr[3:2] == 2'b10) ? {24'b0, uart_rx_data}
    : 32'h0;

/* Audio region read decode:
 *   0x00: {21'b0, fifo_full, fifo_level[9:0]}
 *   all other offsets: read as 0 (retired audio_dma ring registers) */
wire [31:0] audio_rdata = (req_addr[4:2] == 3'd0) ? {21'b0, audio_fifo_full, audio_fifo_level} :
                          32'h0;

/* CRAM0 ownership mode read decode:
 *   0x00: {31'b0, cram0_mode} — current owner (0=bridge, 1=CPU). */
wire [31:0] cram0_mode_rdata = (req_addr[3:2] == 2'd0) ? {31'b0, cram0_mode} :
                               32'h0;

/* Mixer (0x4B) read decode.  The read mux fans in
 *   - control regs (group/master/voice_group/ctrl/irq)
 *   - per-voice POS readback
 * The per-voice POS path needs voice_sel_rd driven combinationally to
 * audio_mixer.v from the registered req_addr.  audio_mixer's pos_latch
 * is a synchronous MLAB read registered ONCE inside the mixer; the
 * S_PERIPH_RD_WAIT -> S_PERIPH_RD_LATCH sequence budgets exactly that
 * one stage.  The integration must NOT add another register between
 * audio_mixer.pos_readback and mix_pos_readback (core_top/emu connect
 * it directly) or the latch captures the previous transaction's voice. */
assign mix_voice_sel_rd = req_addr[6:2];

wire mixer_per_voice_rd = (req_addr[11] == 1'b1) && (req_addr[7] == 1'b1);

reg [31:0] mixer_ctrl_rdata;
always @(*) begin
    case (req_addr[6:2])
        5'h00: mixer_ctrl_rdata = {24'b0, mix_master_vol};        // 0x800
        5'h01: mixer_ctrl_rdata = {24'b0, mix_group_vol_0};       // 0x804
        5'h02: mixer_ctrl_rdata = {24'b0, mix_group_vol_1};       // 0x808
        5'h03: mixer_ctrl_rdata = {24'b0, mix_group_vol_2};       // 0x80C
        5'h04: mixer_ctrl_rdata = {24'b0, mix_group_vol_3};       // 0x810
        5'h05: mixer_ctrl_rdata = mix_voice_group_packed[31:0];   // 0x814
        5'h06: mixer_ctrl_rdata = mix_voice_group_packed[63:32];  // 0x818
        5'h08: mixer_ctrl_rdata = {31'b0, mix_enable};            // 0x820
        5'h09: mixer_ctrl_rdata = mix_voice_end_pending;          // 0x824
        5'h0C: mixer_ctrl_rdata = mix_active_mask;                // 0x830
        default: mixer_ctrl_rdata = 32'h0;
    endcase
end

wire [31:0] mixer_rdata = mixer_per_voice_rd ? {10'b0, mix_pos_readback}
                                             : mixer_ctrl_rdata;

reg [31:0] periph_rd_data_r;

// ============================================
// FSM
// ============================================
localparam S_IDLE           = 3'd0;
localparam S_BRAM_RD        = 3'd1;
localparam S_PERIPH_RD      = 3'd2;
localparam S_PERIPH_WR      = 3'd3;
localparam S_PERIPH_RD_LATCH = 3'd4;
localparam S_WR_NEXT        = 3'd5;
localparam S_BRAM_WR        = 3'd6;
localparam S_PERIPH_RD_WAIT = 3'd7;

reg [2:0] state;

// Latched request fields
reg [31:0] req_addr;
reg [31:0] req_wdata;
reg [3:0]  req_wstrb;
reg [7:0]  burst_len;
reg [7:0]  burst_count;
// Only writes support FIXED bursts. Reads on this interface are always
// INCR and must not inherit the preceding write's burst type.
reg burst_is_fixed;

// Region ID latched on accept.  A single decoded field keeps the read/write
// FSM from carrying a bank of parallel one-hot region registers through every
// MMIO path.
localparam [3:0] REGION_NONE   = 4'd0;
localparam [3:0] REGION_RAM    = 4'd1;
localparam [3:0] REGION_SYSREG = 4'd2;
localparam [3:0] REGION_AUDIO  = 4'd3;
localparam [3:0] REGION_CRAM0  = 4'd4;
localparam [3:0] REGION_LINK   = 4'd5;
localparam [3:0] REGION_UART   = 4'd6;
localparam [3:0] REGION_GPU    = 4'd7;
localparam [3:0] REGION_MIXER  = 4'd8;
localparam [3:0] REGION_HPS    = 4'd9;
localparam [3:0] REGION_GEOMETRY = 4'd10;

reg [3:0] req_region;
assign geometry_reg_wr=(state==S_PERIPH_WR) && (req_region==REGION_GEOMETRY);
assign geometry_reg_addr=req_addr[11:2];
assign geometry_reg_wdata=req_wdata;
assign mix_irq_clear=req_wdata; assign mix_voice_wdata=req_wdata; assign audio_sample_data=req_wdata;
assign geometry_reg_wstrb=req_wstrb;

wire req_is_ram    = (req_region == REGION_RAM);
wire req_is_sysreg = (req_region == REGION_SYSREG);
wire req_is_audio  = (req_region == REGION_AUDIO);
wire req_is_cram0  = (req_region == REGION_CRAM0);
wire req_is_link   = (req_region == REGION_LINK);
wire req_is_uart   = (req_region == REGION_UART);
wire req_is_gpu    = (req_region == REGION_GPU);
wire req_is_mixer  = (req_region == REGION_MIXER);
wire req_is_hps    = (req_region == REGION_HPS);

/* HPS status block read mux (read-only; writes are ignored):
 *   0x00 HPS_STATUS    0x04 IMG0_SIZE_LO  0x08 IMG0_SIZE_HI  0x0C BOOT_LEN
 *   0x10 IMG1_SIZE_LO  0x14 IMG1_SIZE_HI  0x18 IMG2_SIZE_LO  0x1C IMG2_SIZE_HI
 *   0x20 INI_LEN       (instance-ini F-load byte count)
 *   0x24 ELF_LEN       (app.elf F-load byte count)
 * 0x00-0x0C keep their legacy decode exactly (old firmware reads only
 * those); 0x28-0x3C read as zero.  All sources are quasi-static
 * registers in hps_bridge; the mux stays combinational into the
 * two-stage S_PERIPH_RD_WAIT -> S_PERIPH_RD_LATCH capture. */
wire [31:0] hps_rdata = (req_addr[5:2] == 4'd0) ? hps_status :
                        (req_addr[5:2] == 4'd1) ? hps_img_size[31:0] :
                        (req_addr[5:2] == 4'd2) ? hps_img_size[63:32] :
                        (req_addr[5:2] == 4'd3) ? hps_boot_len :
                        (req_addr[5:2] == 4'd4) ? hps_img1_size[31:0] :
                        (req_addr[5:2] == 4'd5) ? hps_img1_size[63:32] :
                        (req_addr[5:2] == 4'd6) ? hps_img2_size[31:0] :
                        (req_addr[5:2] == 4'd7) ? hps_img2_size[63:32] :
                        (req_addr[5:2] == 4'd8) ? hps_ini_len :
                        (req_addr[5:2] == 4'd9) ? hps_elf_len :
                        (req_addr[5:2] == 4'd10) ? hps_clk_ctrl :
                        (req_addr[5:2] == 4'd11) ? hps_clk_freq :
                                                  32'd0;

wire beat_is_last = (burst_count == burst_len);
/* Beat-to-beat address increment.  AXI4 forbids any burst from crossing a
 * 4KB boundary, and every in-repo master (VexiiRiscv I$/D$ fills, the LSU
 * shim) issues <=16-beat bursts, so only bits [11:2] can change between
 * beats of one burst: ride a 10-bit adder and pass the upper 20 bits
 * through instead of carrying a full 30-bit increment. */
wire [31:0] req_addr_plus4 = {req_addr[31:12], req_addr[11:2] + 10'd1, req_addr[1:0]};
wire [31:0] periph_next_addr = burst_is_fixed ? req_addr : req_addr_plus4;

// Terminal moved to software; state 4 is reused as a peripheral read latch.

// BRAM address mux (32KB: 13-bit word address = [14:2])
wire [12:0] bram_next_word = req_addr[14:2] + 13'd1;

// Forward declare can_push_beat / bram_hold so the ram_addr_mux
// combinational block below can use them.  bram_hold freezes the
// BRAM pre-fetch optimisation when we can't accept a new beat.
wire can_push_beat = !s_axi_rvalid || (s_axi_rvalid && s_axi_rready);
wire bram_hold     = !can_push_beat;

always @(*) begin
    case (state)
        S_IDLE: begin
            // Priority matches the FSM's AR-before-AW arbitration below.
            // A mismatch here would mis-prefetch when both AR and AW are
            // valid simultaneously.
            if (s_axi_arvalid)
                ram_addr_mux = ar_addr[14:2];
            else if (s_axi_awvalid)
                ram_addr_mux = aw_addr[14:2];
            else
                ram_addr_mux = 13'd0;
        end
        S_BRAM_RD: begin
            if (bram_hold || beat_is_last)
                ram_addr_mux = req_addr[14:2];     // freeze on current beat
            else
                ram_addr_mux = bram_next_word;     // pre-fetch next
        end
        default: ram_addr_mux = req_addr[14:2];
    endcase
end

assign ram_wren = (state == S_BRAM_WR) && (|req_wstrb);

// ============================================
// Region decode helpers
// ============================================
function [3:0] decode_region;
    input [31:0] addr;
    begin
        // BRAM: 32KB, 0x00000-0x07FFF.
        if (addr[31:15] == 17'b0) begin
            decode_region = REGION_RAM;
        // SYSREG: 0x40000000-0x400001FF.  The low page is the legacy
        // control block; bit 8 selects the input-hub page.
        end else if (addr[31:9] == 23'h200000) begin
            decode_region = REGION_SYSREG;
        end else begin
            case (addr[31:24])
                8'h48: decode_region = REGION_MIXER;
                8'h4A: decode_region = REGION_GPU;
                8'h4B: decode_region = REGION_GEOMETRY;
                8'h4C: decode_region = REGION_AUDIO;
                8'h4D: decode_region = REGION_LINK;
                8'h49: decode_region = REGION_HPS;
                8'h4E: decode_region = REGION_CRAM0;
                8'h4F: decode_region = REGION_UART;
                default: decode_region = REGION_NONE;
            endcase
        end
    end
endfunction

wire [3:0] ar_region = decode_region(ar_addr);
wire [3:0] aw_region = decode_region(aw_addr);

// ============================================
// R channel hold-until-rready (proper AXI)
// ============================================
// axi_periph_slave covers BRAM + UART + system registers — the boot
// stub runs entirely out of BRAM via this slave.  The old 1-cycle
// pulse rvalid pattern dropped L1 refill beats whenever
// cpu_target_port's 1-entry registered response slot was holding
// the previous beat.  Fix: hold rvalid until rready fires, and
// only advance req_addr / latch new ram_rdata when the slot is
// draining or empty.  can_push_beat / bram_hold are declared
// earlier (just above the ram_addr_mux block) so the mux can freeze
// the pre-fetch in the same combinational window.

// ============================================
// Main FSM
// ============================================
always @(posedge clk or posedge reset) begin
    if (reset) begin
        state <= S_IDLE;
        s_axi_arready <= 0;
        s_axi_rvalid <= 0;
        s_axi_rdata <= 0;
        s_axi_rresp <= 0;
        s_axi_rlast <= 0;
        periph_rd_data_r <= 32'h0;
        s_axi_awready <= 0;
        s_axi_wready <= 0;
        s_axi_bvalid <= 0;
        s_axi_bresp <= 0;

        req_addr <= 0;
        req_wdata <= 0;
        req_wstrb <= 0;
        burst_len <= 0;
        burst_count <= 0;
        burst_is_fixed <= 1'b0;

        req_region <= REGION_NONE;
        gpu_reg_wr <= 0;

        sysreg_wr_fire <= 0;
        cram0_mode <= 1'b0;     // bridge owns CRAM0 at reset
        uart_tx_fifo_we  <= 0;
        uart_tx_fifo_din <= 0;
        link_reg_wr <= 0;
        link_reg_rd <= 0;
        link_reg_addr <= 0;
        link_reg_wdata <= 0;

        /* Mixer (0x48) state — kept in this always block so all the
         * mix_* drivers live in one process (Quartus 10028). */
        mix_enable             <= 1'b0;
        mix_voice_wr           <= 1'b0;
        mix_voice_sel          <= 5'd0;
        mix_voice_field        <= 4'd0;
        mix_irq_clear_wr       <= 1'b0;
        mix_master_vol         <= 8'hFF;
        mix_group_vol_0        <= 8'hFF;
        mix_group_vol_1        <= 8'hFF;
        mix_group_vol_2        <= 8'hFF;
        mix_group_vol_3        <= 8'hFF;
        mix_voice_group_packed <= 64'd0;

        // CPU PCM sample push strobe (AUDIO_PCM_SAMPLE)
        audio_sample_wr   <= 1'b0;

        // Self-tuning clock request strobe (HPS_CLK_CTRL write)
        hps_clkreq_wr    <= 1'b0;
        hps_clkreq_wdata <= 32'd0;

    end else begin
        // Defaults: deassert single-cycle pulses.  rvalid and bvalid
        // are NOT here — they are held until their corresponding
        // ready fires.  The drop-on-handshake block below clears
        // them on the cycle the master accepts the response.
        s_axi_arready <= 0;
        s_axi_awready <= 0;
        s_axi_wready <= 0;

        if (s_axi_rvalid && s_axi_rready) s_axi_rvalid <= 1'b0;
        if (s_axi_bvalid && s_axi_bready) s_axi_bvalid <= 1'b0;
        sysreg_wr_fire <= 0;
        uart_tx_fifo_we <= 0;
        link_reg_wr <= 0;
        link_reg_rd <= 0;
        gpu_reg_wr <= 0;
        mix_voice_wr     <= 1'b0;   // one-cycle pulse
        mix_irq_clear_wr <= 1'b0;   // one-cycle pulse
        audio_sample_wr  <= 1'b0;   // one-cycle pulse (CPU PCM push)
        hps_clkreq_wr    <= 1'b0;   // one-cycle pulse (HPS_CLK_CTRL write)

`ifdef INCLUDE_RING_PUSH
        // The queue holds back other register accesses until this word has left it, so no GPU access of the FSM below
        // can fall into the same cycle.
        if (ring_push) begin
            gpu_reg_wr    <= 1'b1;
            gpu_reg_addr  <= 4'd1;
            gpu_reg_wdata <= ring_push_data;
        end
`endif

        case (state)

        // ============================================
        // IDLE: Accept AR (read) or AW+W (write)
        // ============================================
        S_IDLE: begin
            // Don't accept a new AR while the previous burst's last
            // beat is still draining — would smash held rvalid/rdata.
            if (s_axi_arvalid && !s_axi_rvalid) begin
                s_axi_arready <= 1;
                req_addr <= ar_addr;
                burst_len <= s_axi_arlen;
                burst_count <= 0;
                burst_is_fixed <= 1'b0;

                req_region <= ar_region;

                if (ar_region == REGION_RAM)
                    state <= S_BRAM_RD;
                else begin
                    /* All peripheral reads now stage through a local data
                     * register before driving AXI RDATA.  That breaks the
                     * large final periph read mux out of the AXI response
                     * path.  Mixer/sysreg reads take one extra latch cycle
                     * (S_PERIPH_RD_LATCH) so registered readback paths —
                     * e.g. the mixer's synchronous pos_latch MLAB read —
                     * settle before periph_rd_data_r captures. */
                    state <= S_PERIPH_RD_WAIT;
                    if (ar_region == REGION_LINK) begin
                        link_reg_addr <= ar_addr[6:2];
                        link_reg_rd <= 1;
                    end
                    if (ar_region == REGION_GPU) begin
                        gpu_reg_addr <= ar_addr[5:2];
                    end
                end

            end else if (s_axi_awvalid && (!s_axi_bvalid || s_axi_bready)) begin
                s_axi_awready <= 1;
                req_addr <= aw_addr;
                burst_len <= s_axi_awlen;
                burst_count <= 0;
                burst_is_fixed <= (s_axi_awburst == 2'b00);

                req_region <= aw_region;

                if (s_axi_wvalid) begin
                    s_axi_wready <= 1;
                    req_wdata <= s_axi_wdata;
                    req_wstrb <= s_axi_wstrb;

                    if (aw_region == REGION_RAM)
                        state <= S_BRAM_WR;
                    else begin
                        state <= S_PERIPH_WR;
                        /* Peripheral side effects are applied centrally in
                         * S_PERIPH_WR.  This keeps the bundled AW+W path and
                         * later W-beat path from synthesizing duplicate
                         * decode/control cones. */
                    end
                end else begin
                    state <= S_WR_NEXT;
                end
            end
        end

        // ============================================
        // BRAM read — only advance when the output slot is empty
        // or draining this cycle.  bram_hold freezes the BRAM
        // pre-fetch when holding so ram_rdata stays stable.
        // ============================================
        S_BRAM_RD: begin
            if (can_push_beat) begin
                s_axi_rvalid <= 1'b1;
                s_axi_rdata  <= ram_rdata;
                s_axi_rresp  <= 2'b00;
                s_axi_rlast  <= beat_is_last;
                burst_count  <= burst_count + 1;
                if (beat_is_last) state <= S_IDLE;
                else req_addr <= req_addr_plus4;
            end
            // else: hold (bram_hold freezes BRAM read)
        end

        // ============================================
        // BRAM write
        // ============================================
        S_BRAM_WR: begin
            burst_count <= burst_count + 1;
            if (beat_is_last) begin
                s_axi_bvalid <= 1;
                s_axi_bresp <= 2'b00;
                state <= S_IDLE;
            end else begin
                if (!burst_is_fixed) req_addr <= req_addr_plus4;
                state <= S_WR_NEXT;
            end
        end

        // ============================================
        // Peripheral read — same hold-until-drain pattern
        // ============================================
        S_PERIPH_RD_WAIT: begin
            /* Every region takes the two-stage WAIT -> LATCH path so that
             * ONE region-indexed 8:1 mux (in S_PERIPH_RD_LATCH) feeds
             * periph_rd_data_r, instead of two parallel mux trees (the old
             * 7-way priority chain here plus a 3-way mux in LATCH).
             * Cost: +1 cycle on audio/cram0/hps/link/uart/gpu MMIO reads
             * (sysreg/mixer latency is unchanged).  All peripheral rdata
             * inputs remain combinational into this module and now get
             * MORE settle margin before capture, and the mixer one-stage
             * pos_readback budget (see the comment above mix_voice_sel_rd)
             * is untouched: the mixer is still captured at LATCH. */
            state <= S_PERIPH_RD_LATCH;
        end

        S_PERIPH_RD_LATCH: begin
            case (req_region)
                REGION_SYSREG: periph_rd_data_r <= sysreg_rdata;
                REGION_AUDIO:  periph_rd_data_r <= audio_rdata;
                REGION_CRAM0:  periph_rd_data_r <= cram0_mode_rdata;
                REGION_LINK:   periph_rd_data_r <= link_reg_rdata;
                REGION_UART:   periph_rd_data_r <= uart_rdata;
                REGION_GPU:    periph_rd_data_r <= gpu_reg_rdata;
                REGION_GEOMETRY: periph_rd_data_r <= geometry_reg_rdata;
                REGION_MIXER:  periph_rd_data_r <= mixer_rdata;
                REGION_HPS:    periph_rd_data_r <= hps_rdata;
                default:       periph_rd_data_r <= 32'h0;
            endcase
            state <= S_PERIPH_RD;
        end

        S_PERIPH_RD: begin
            if (can_push_beat) begin
                s_axi_rvalid <= 1'b1;
                s_axi_rdata  <= periph_rd_data_r;
                s_axi_rresp  <= 2'b00;
                s_axi_rlast  <= beat_is_last;
                burst_count  <= burst_count + 1;
                if (beat_is_last) state <= S_IDLE;
                else begin
                    if (!burst_is_fixed)
                        req_addr <= periph_next_addr;
                    if (req_is_link)
                        link_reg_addr <= periph_next_addr[6:2];
                    if (req_is_gpu)
                        gpu_reg_addr <= periph_next_addr[5:2];
                    state <= S_PERIPH_RD_WAIT;
                end
                /* Pop-pulse side effects on specific read addresses. */
                // cram0_mode is a simple read-mirror; no pop needed.
            end
        end

        // ============================================
        // Peripheral write
        // ============================================
        S_PERIPH_WR: begin
            // POS_INT and VOL_LR share the mixer's deferred-write queue.
            // Reserve a slot before issuing the registered one-cycle pulse.
            // This FSM issues at most one write every three clocks, so no
            // second pulse can consume the reserved slot in between.
            if (!(INCLUDE_HW_MIXER && req_is_mixer && !req_addr[11]
                  && (req_addr[5:2] == 4'd4 || req_addr[5:2] == 4'd6)
                  && (|req_wstrb) && !mix_voice_ready)) begin
                if (|req_wstrb) begin
                    if (req_is_sysreg)
                        sysreg_wr_fire <= 1'b1;
                    /* AUDIO_PCM_SAMPLE @ 0x4C + 0x04 (req_addr[4:2]==3'd1):
                     * a SW mixer on the CPU pushes one finished stereo sample
                     * {left[31:16], right[15:0]} into audio_output's FIFO.
                     * One-cycle strobe; req_wdata holds this beat's data.
                     * 0x00 (status) and other offsets remain read-only / no-op,
                     * so legacy probes don't raise a bus fault. */
                    if (req_is_audio && req_addr[4:2] == 3'd1) begin
                        audio_sample_wr   <= 1'b1;
                    end
                    if (req_is_cram0 && req_addr[3:2] == 2'd0)
                        cram0_mode <= req_wdata[0];
                    if (req_is_link) begin
                        link_reg_wr    <= 1'b1;
                        link_reg_addr  <= req_addr[6:2];
                        link_reg_wdata <= req_wdata;
                    end
                    if (req_is_uart && req_addr[3:2] == 2'b01) begin
                        uart_tx_fifo_din <= req_wdata[7:0];
                        uart_tx_fifo_we  <= 1'b1;
                    end
                    if (req_is_gpu) begin
                        gpu_reg_wr    <= 1'b1;
                        gpu_reg_addr  <= req_addr[5:2];
                        gpu_reg_wdata <= req_wdata;
                    end
                    /* HPS_CLK_CTRL @ 0x49000028: strobe the write out for the
                     * target glue to magic-check (self-tuning clock request).
                     * The rest of REGION_HPS stays read-only / write-no-op. */
                    if (req_is_hps && req_addr[5:2] == 4'd10) begin
                        hps_clkreq_wr    <= 1'b1;
                        hps_clkreq_wdata <= req_wdata;
                    end
                    if (req_is_mixer) begin
                        if (req_addr[11] == 1'b0) begin
                            mix_voice_wr    <= 1'b1;
                            mix_voice_sel   <= req_addr[10:6];
                            mix_voice_field <= req_addr[5:2];
                        end else if (req_addr[7] == 1'b0) begin
                            case (req_addr[6:2])
                                5'h00: mix_master_vol         <= req_wdata[7:0];
                                5'h01: mix_group_vol_0        <= req_wdata[7:0];
                                5'h02: mix_group_vol_1        <= req_wdata[7:0];
                                5'h03: mix_group_vol_2        <= req_wdata[7:0];
                                5'h04: mix_group_vol_3        <= req_wdata[7:0];
                                5'h05: mix_voice_group_packed[31:0]  <= req_wdata;
                                5'h06: mix_voice_group_packed[63:32] <= req_wdata;
                                5'h08: mix_enable             <= req_wdata[0];
                                5'h09: begin
                                    mix_irq_clear_wr <= 1'b1;
                                end
                                default: ;
                            endcase
                        end
                    end
                end

                burst_count <= burst_count + 1;
                if (beat_is_last) begin
                    s_axi_bvalid <= 1;
                    s_axi_bresp <= 2'b00;
                    state <= S_IDLE;
                end else begin
                    // Keep req_addr stable through the next cycle so the delayed
                    // sysreg_wr_fire pulse is observed with the address/data for
                    // this beat.  S_WR_NEXT advances req_addr when it accepts the
                    // following W beat.
                    state <= S_WR_NEXT;
                end
            end
        end

        // S_TERM removed — terminal now rendered in software

        // ============================================
        // WR_NEXT: Accept next W beat
        // ============================================
        S_WR_NEXT: begin
            if (s_axi_wvalid) begin
                s_axi_wready <= 1;
                req_wdata <= s_axi_wdata;
                req_wstrb <= s_axi_wstrb;

                if (req_is_ram) begin
                    state <= S_BRAM_WR;
                end else begin
                    state <= S_PERIPH_WR;
                    // AW may arrive before the first W beat. Advance only
                    // after a preceding beat has actually been written.
                    if (!burst_is_fixed && (burst_count != 8'd0))
                        req_addr <= req_addr_plus4;
                end
            end
        end

        endcase
    end
end

endmodule
