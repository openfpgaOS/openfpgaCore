//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

//
// VexiiRiscv CPU System — 3-master × 3-target AXI4 router (v2).
//
// Three CPU AXI4 master inputs fan out to three downstream slaves.
// Each target is handled by an independent `cpu_target_port` with its
// own read and write sub-FSMs, so many transactions can overlap as
// long as they hit distinct target ports:
//
//   i_axi   (L1 I$ refills, read-only)    ───┐
//   mem_axi (L1 D$ + cbo.*)                  │
//   p_axi   (uncached LSU IO)                ├──→  3 target ports
//                                            │     (SDRAM / CRAM0 /
//                                            │      LOCAL)
//                                            │
//
// Address decode → target:
//    0x10000000–0x13FFFFFF, 0x50000000–0x53FFFFFF → SDRAM
//    0x30000000 / 0x38000000                      → CRAM0
//    everything else                              → LOCAL
//
// v2 changes vs the previous iteration:
//   - CRAM1 target port removed: CRAM1 is now GPU-private (texture store
//     via gpu_cram1_tex_adapter) and off the CPU fabric.
//   - SRAM target port removed: SRAM is GPU-private and off the fabric.
//

`default_nettype none

module cpu_system (
    input wire clk,
    input wire reset_n,

    // ---- SDRAM AXI4 master ---------------------------------------
    output wire        m_sdram_arvalid,
    input  wire        m_sdram_arready,
    output wire [31:0] m_sdram_araddr,
    output wire [7:0]  m_sdram_arlen,

    input  wire        m_sdram_rvalid,
    output wire        m_sdram_rready,
    input  wire [31:0] m_sdram_rdata,
    input  wire [1:0]  m_sdram_rresp,
    input  wire        m_sdram_rlast,

    output wire        m_sdram_awvalid,
    input  wire        m_sdram_awready,
    output wire [31:0] m_sdram_awaddr,
    output wire [7:0]  m_sdram_awlen,

    output wire        m_sdram_wvalid,
    input  wire        m_sdram_wready,
    output wire [31:0] m_sdram_wdata,
    output wire [3:0]  m_sdram_wstrb,
    output wire        m_sdram_wlast,

    input  wire        m_sdram_bvalid,
    input  wire [1:0]  m_sdram_bresp,

    // ---- CRAM0 AXI4 master ---------------------------------------
    output wire        m_cram0_arvalid,
    input  wire        m_cram0_arready,
    output wire [31:0] m_cram0_araddr,
    output wire [7:0]  m_cram0_arlen,
    input  wire        m_cram0_rvalid,
    output wire        m_cram0_rready,
    input  wire [31:0] m_cram0_rdata,
    input  wire [1:0]  m_cram0_rresp,
    input  wire        m_cram0_rlast,
    output wire        m_cram0_awvalid,
    input  wire        m_cram0_awready,
    output wire [31:0] m_cram0_awaddr,
    output wire [7:0]  m_cram0_awlen,
    output wire        m_cram0_wvalid,
    input  wire        m_cram0_wready,
    output wire [31:0] m_cram0_wdata,
    output wire [3:0]  m_cram0_wstrb,
    output wire        m_cram0_wlast,
    input  wire        m_cram0_bvalid,
    input  wire [1:0]  m_cram0_bresp,

    // ---- Local peripheral AXI4 master ----------------------------
    output wire        m_local_arvalid,
    input  wire        m_local_arready,
    output wire [31:0] m_local_araddr,
    output wire [7:0]  m_local_arlen,

    input  wire        m_local_rvalid,
    output wire        m_local_rready,
    input  wire [31:0] m_local_rdata,
    input  wire [1:0]  m_local_rresp,
    input  wire        m_local_rlast,

    output wire        m_local_awvalid,
    input  wire        m_local_awready,
    output wire [31:0] m_local_awaddr,
    output wire [7:0]  m_local_awlen,
    output wire [1:0]  m_local_awburst,

    output wire        m_local_wvalid,
    input  wire        m_local_wready,
    output wire [31:0] m_local_wdata,
    output wire [3:0]  m_local_wstrb,
    output wire        m_local_wlast,

    input  wire        m_local_bvalid,
    input  wire [1:0]  m_local_bresp,

    // ---- Interrupts ---------------------------------------------
    input  wire        int_m_external,
`ifdef INCLUDE_RING_PUSH
    // GPU ring append, straight from the posted-write queue (to axi_periph_slave)
    output wire        ring_push,
    output wire [31:0] ring_push_data,
`endif
    input  wire        int_m_timer
);

wire reset = ~reset_n;

// ============================================================
// CPU bus signals — maps the stock VexiiRiscv's three bus interfaces
// onto our internal three-master router.
//   i_axi   : FetchL1Axi4Plugin (read-only, I$ refills, 1-bit id)
//   mem_axi : LsuL1Axi4Plugin   (full R/W, D$ refills/writebacks + cbo.*)
//   p_axi   : LsuPlugin native cmd/rsp converted to single-beat AXI4
//             (uncached LSU IO — MMIO, framebuffer writes, etc.)
// ============================================================

// ============================================================
// Phase 2 — AXI register slices on each VexiiRiscv master.
//
// VexiiRiscv's pins were the dominant placement-pressure source on
// the 100 MHz CPU domain: each master fans out to all three
// cpu_target_ports (sdram, cram0, local), so without a slice the
// fitter has to keep VexiiRiscv physically close to whichever target
// owns the worst route — stretching VexiiRiscv across a wide region
// and exposing internal feedback paths (exe3→fetch1, FPU→I-cache RE)
// to long routing.  See openfpgaOS/docs/cr-* timing analysis.
//
// With the slice, VexiiRiscv's pins reach a register inside its own
// placement region and the long crossings to target ports become
// register-to-register transfers the placer can route freely.
// VexiiRiscv contracts; internal cones get short routes.
//
// Latency cost: +1 cycle each direction per AXI handshake.
// Cached inner loops are unaffected (no AXI traffic).  D$ refills
// pay +2 cycles amortised over an 8-beat burst.  Uncached LSU
// (per_axi) pays +2 per single-beat MMIO — recovered by the
// multi-outstanding LSU shim (M1) and burst-mode ring writes (M2).
//
// One slice per AXI channel.  The cpu-side wires (`*_cpu`) connect
// to VexiiRiscv directly; slice outputs drive the existing wire
// names that the cpu_target_ports already use, so target-port
// instantiations are unchanged.
// ============================================================

// i_axi
wire        i_arvalid;  wire        i_arready;
wire [31:0] i_araddr;
wire [0:0]  i_arid;
wire [7:0]  i_arlen;
wire        i_rvalid;   wire        i_rready;
wire [31:0] i_rdata;
wire [0:0]  i_rid;      wire [1:0]  i_rresp;
wire        i_rlast;

// i_axi cpu-side (between VexiiRiscv and slice)
wire        i_arvalid_cpu, i_arready_cpu;
wire [31:0] i_araddr_cpu;
wire [0:0]  i_arid_cpu;
wire [7:0]  i_arlen_cpu;
wire        i_rvalid_cpu, i_rready_cpu;
wire [31:0] i_rdata_cpu;
wire [0:0]  i_rid_cpu;
wire [1:0]  i_rresp_cpu;
wire        i_rlast_cpu;

// mem_axi (D$ cached) — post-slice, drives target ports
wire        mem_arvalid;  wire        mem_arready;
wire [31:0] mem_araddr;
wire [1:0]  mem_arid;
wire [7:0]  mem_arlen;
wire        mem_rvalid;   wire        mem_rready;
wire [31:0] mem_rdata;
wire [1:0]  mem_rid;      wire [1:0]  mem_rresp;
wire        mem_rlast;

wire        mem_awvalid;  wire        mem_awready;
wire [31:0] mem_awaddr;
wire [1:0]  mem_awid;
wire [7:0]  mem_awlen;
wire [1:0]  mem_awburst;
wire        mem_wvalid;   wire        mem_wready;
wire [31:0] mem_wdata;    wire [3:0]  mem_wstrb;
wire        mem_wlast;
wire        mem_bvalid;   wire        mem_bready;
wire [1:0]  mem_bid;      wire [1:0]  mem_bresp;

// mem_axi cpu-side (between VexiiRiscv and slice)
wire        mem_arvalid_cpu, mem_arready_cpu;
wire [31:0] mem_araddr_cpu;
wire [1:0]  mem_arid_cpu;
wire [7:0]  mem_arlen_cpu;
wire        mem_rvalid_cpu, mem_rready_cpu;
wire [31:0] mem_rdata_cpu;
wire [1:0]  mem_rid_cpu;
wire [1:0]  mem_rresp_cpu;
wire        mem_rlast_cpu;
wire        mem_awvalid_cpu, mem_awready_cpu;
wire [31:0] mem_awaddr_cpu;
wire [1:0]  mem_awid_cpu;
wire [7:0]  mem_awlen_cpu;
wire [1:0]  mem_awburst_cpu;
wire        mem_wvalid_cpu, mem_wready_cpu;
wire [31:0] mem_wdata_cpu;
wire [3:0]  mem_wstrb_cpu;
wire        mem_wlast_cpu;
wire        mem_bvalid_cpu, mem_bready_cpu;
wire [1:0]  mem_bid_cpu;
wire [1:0]  mem_bresp_cpu;

// p_axi (uncached IO) — post-slice, drives target ports.
// NB: per_axi is sourced by the LSU shim further down (it converts
// VexiiRiscv's native LsuPlugin cmd/rsp bus into single-beat AXI4),
// not directly by VexiiRiscv.  The slice still sits between the shim
// output and the target-port fan-out — the LSU shim's output is what
// fans out to all three target ports, and that fan-out is the
// placement-pressure source we need to break.
wire        per_arvalid;  wire        per_arready;
wire [31:0] per_araddr;
wire [7:0]  per_arlen;
wire        per_rvalid;   wire        per_rready;
wire [31:0] per_rdata;    wire [1:0]  per_rresp;
wire        per_rlast;

wire        per_awvalid;  wire        per_awready;
wire [31:0] per_awaddr;
wire [7:0]  per_awlen;
wire [1:0]  per_awburst;
wire        per_wvalid;   wire        per_wready;
wire [31:0] per_wdata;    wire [3:0]  per_wstrb;
wire        per_wlast;
wire        per_bvalid;   wire        per_bready;
wire [1:0]  per_bresp;

// per_axi cpu-side (between LSU shim and slice)
wire        per_arvalid_cpu, per_arready_cpu;
wire [31:0] per_araddr_cpu;
wire [7:0]  per_arlen_cpu;
wire        per_rvalid_cpu, per_rready_cpu;
wire [31:0] per_rdata_cpu;
wire [1:0]  per_rresp_cpu;
wire        per_rlast_cpu;
wire        per_awvalid_cpu, per_awready_cpu;
wire [31:0] per_awaddr_cpu;
wire [7:0]  per_awlen_cpu;
wire [1:0]  per_awburst_cpu;
wire        per_wvalid_cpu, per_wready_cpu;
wire [31:0] per_wdata_cpu;
wire [3:0]  per_wstrb_cpu;
wire        per_wlast_cpu;
wire        per_bvalid_cpu, per_bready_cpu;
wire [1:0]  per_bresp_cpu;

// ============================================================
// Native LsuPlugin cmd/rsp bus → per_* AXI4 shim (M1: posted writes)
//
// VexiiRiscv (stock Generate) exposes the uncached LSU path as a
// non-AXI cmd/rsp bus.  We convert it to single-beat AXI4 here so
// downstream cpu_target_ports keep their uniform interface.
//
// Reads stay 1-deep: VexiiRiscv's commit stage stalls on rsp, so
// pipelining reads in the shim doesn't help.
//
// Writes are posted with a 4-deep FIFO: cmd_ready fires the cycle
// the write enters the FIFO, and rsp_valid pulses one cycle later
// — the CPU sees a fast write rsp and pipelines into the next
// store while the actual AW/W still travels through the slices to
// the target.  This is the key win after Phase 2 added +2 cycles
// of round-trip latency on per_axi.
//
// Ordering: a read can only be accepted when the write FIFO is
// empty (drains all pending writes first).  Avoids RAW hazards
// to MMIO regions where a write must complete before its side
// effect is observable.
//
// Trade-off: bus errors on writes (per_bresp != OK) are dropped.
// Acceptable for MMIO/UART — none of our targets generate write
// faults.  Reads still surface rresp via lsu_rsp_error.
// ============================================================
wire        lsu_cmd_valid;
wire        lsu_cmd_ready;
wire        lsu_cmd_write;
wire [31:0] lsu_cmd_addr;
wire [31:0] lsu_cmd_data;
wire [3:0]  lsu_cmd_mask;
wire        lsu_rsp_valid;
wire        lsu_rsp_error;
wire [31:0] lsu_rsp_data;

// Read tracker — 1-deep.
reg        lsu_inflight_read;
reg        lsu_ar_sent;
reg [31:0] lsu_rd_addr;

// Write FIFO — 4-deep posted-write queue.
localparam WR_FIFO_DEPTH = 4;
localparam WR_PTR_W      = 2;  // log2(WR_FIFO_DEPTH)
localparam WR_CNT_W      = 3;  // log2(WR_FIFO_DEPTH+1)

`ifdef INCLUDE_CPU_WRQ_MLAB
(* ramstyle = "MLAB, no_rw_check" *) reg [31:0] wr_addr_mem [0:WR_FIFO_DEPTH-1];
(* ramstyle = "MLAB, no_rw_check" *) reg [31:0] wr_data_mem [0:WR_FIFO_DEPTH-1];
(* ramstyle = "MLAB, no_rw_check" *) reg [3:0]  wr_mask_mem [0:WR_FIFO_DEPTH-1];
`else
reg [31:0] wr_addr_mem [0:WR_FIFO_DEPTH-1];
reg [31:0] wr_data_mem [0:WR_FIFO_DEPTH-1];
reg [3:0]  wr_mask_mem [0:WR_FIFO_DEPTH-1];
`endif
// Equality with the preceding queue entry is fixed when an entry is pushed.
// Cache that comparison once instead of multiplexing and comparing three
// pairs of 36-bit address/mask values on the AW path. The oldest entry's
// flag is never used; count gating excludes stale entries after a pop.
reg [WR_FIFO_DEPTH-1:0] wr_matches_prev;
reg [WR_PTR_W-1:0] wr_head, wr_tail;
reg [WR_CNT_W-1:0] wr_count;
reg                lsu_aw_sent, lsu_w_sent;  // per-head AW/W issue tracking

wire wr_fifo_full  = (wr_count == WR_FIFO_DEPTH);
wire wr_fifo_empty = (wr_count == 0);

// M2 coalescer state.  When the FIFO holds N consecutive same-address
// same-mask entries at the head, fire one AW with awlen=N-1
// and awburst=FIXED, pump N W-beats from FIFO[head..head+N-1], then
// pop all N entries on B. burst_awlen_calc scans the current queue;
// presented_awlen freezes an offered burst if AW stalls, and burst_awlen
// records its accepted length for WLAST. This still helps
// repeated writes to one MMIO register, such as LUT uploads.
reg [WR_PTR_W-1:0] burst_awlen;
reg [WR_PTR_W-1:0] burst_w_idx;
reg                awlen_held;
reg [WR_PTR_W-1:0] held_awlen;

// Accept logic.  A write enters the FIFO whenever it has room AND
// no read is in flight (read drained first; writes don't pass reads
// because the CPU's LSU stalls on read rsp anyway).  A read fires
// when no writes are pending and no other read is outstanding.
wire lsu_cmd_can_accept_wr = !lsu_inflight_read && !wr_fifo_full;
wire lsu_cmd_can_accept_rd = !lsu_inflight_read && wr_fifo_empty;
wire lsu_cmd_can_accept    =  lsu_cmd_write ? lsu_cmd_can_accept_wr
                                            : lsu_cmd_can_accept_rd;
wire lsu_cmd_fire = lsu_cmd_valid && lsu_cmd_can_accept;
`ifdef INCLUDE_IO_POST
// The CPU writes a store into the free entry while the store passes its memory stage (io_post_write, once per store) and
// makes the entry valid one cycle later (io_post_commit), unless the store trapped.  The next store may be written in
// the commit cycle, so the free entry and "full" already count the entry that is being committed.
`ifndef INCLUDE_CPU_WRQ_MLAB
INCLUDE_IO_POST_needs_INCLUDE_CPU_WRQ_MLAB guard();   // address-match flags are only written correctly in that form
`endif
wire io_post_write, io_post_commit;
reg  io_post_open;                        // written, not committed
wire wr_push     = io_post_commit;
wire [WR_PTR_W-1:0] wr_free  = wr_tail + {{(WR_PTR_W-1){1'b0}}, io_post_commit};
wire io_post_full_now = wr_fifo_full || (io_post_commit && wr_count == WR_FIFO_DEPTH-1);
`ifdef INCLUDE_SHORT_PATHS2
reg  io_post_full;                        // the same from a register, see below the queue pointers
`else
wire io_post_full = io_post_full_now;
`endif
// Same address and mask as the store before it.  A store that was written but never committed does not count.
wire wr_prev_ok  = !(io_post_open && !io_post_commit);
always @(posedge clk or posedge reset) begin
    if (reset)              io_post_open <= 1'b0;
    else if (io_post_write) io_post_open <= 1'b1;
    else if (io_post_commit) io_post_open <= 1'b0;
end
wire wr_write    = io_post_write;
`else
wire wr_push     = lsu_cmd_fire & lsu_cmd_write;
`ifdef INCLUDE_FASTPATH
wire wr_write    = wr_push;
wire wr_prev_ok  = 1'b1;
wire [WR_PTR_W-1:0] wr_free = wr_tail;
`endif
`endif
wire wr_pop      = per_bvalid_cpu & per_bready_cpu;
`ifdef INCLUDE_RING_PUSH
// Full-word stores to the GPU's ring append register leave the queue here, one per cycle.  They are taken only from
// the head, and an AXI write leaves the head when its B response is back, so the GPU sees all writes in program order.
// Reads wait for an empty queue as before.  No AW or W is presented for such an entry.
`ifndef INCLUDE_CPU_WRQ_MLAB
INCLUDE_RING_PUSH_needs_INCLUDE_CPU_WRQ_MLAB guard_ring_push();
`endif
reg  [WR_FIFO_DEPTH-1:0] wr_is_ring;
wire head_is_ring = wr_is_ring[wr_head];
assign ring_push  = !wr_fifo_empty && head_is_ring;
always @(posedge clk) if (wr_write) wr_is_ring[wr_free] <= (lsu_cmd_addr == 32'h4A00_0004) && (lsu_cmd_mask == 4'hF);
wire wr_pop_any   = wr_pop || ring_push;
wire [WR_PTR_W-1:0] wr_pop_len = ring_push ? {WR_PTR_W{1'b0}} : burst_awlen;   // entries that leave, minus one
`endif
`ifdef INCLUDE_IO_POST
`ifdef INCLUDE_SHORT_PATHS2
// "Full" stalls the whole CPU, so it is decided one cycle earlier.  A store that is written but not committed yet counts
// as committed: after a store that trapped the queue may look full until it has drained, otherwise nothing changes.
`ifdef INCLUDE_RING_PUSH
wire [WR_CNT_W-1:0] wr_leave = wr_pop_any ? {1'b0, wr_pop_len} + 3'd1 : 3'd0;
`else
wire [WR_CNT_W-1:0] wr_leave = wr_pop ? {1'b0, burst_awlen} + 3'd1 : 3'd0;
`endif
wire [WR_CNT_W-1:0] wr_count_next = wr_count + {2'd0, wr_push} - wr_leave;
wire io_post_wait = io_post_write || (io_post_open && !io_post_commit);
always @(posedge clk or posedge reset) begin
    if (reset) io_post_full <= 1'b0;
    else       io_post_full <= (wr_count_next == WR_FIFO_DEPTH) || (io_post_wait && wr_count_next == WR_FIFO_DEPTH-1);
end
`ifdef VERILATOR
always @(posedge clk) if (!reset && io_post_full_now && !io_post_full) $display("MISMATCH io_post_full");
`endif
`endif
`endif

// Posted-write rsp: pulse one cycle after the FIFO push so the CPU
// retires the store and pipelines the next.  Read rsp is when R-last lands.
reg wr_rsp_q;
always @(posedge clk or posedge reset) begin
    if (reset) wr_rsp_q <= 1'b0;
`ifdef INCLUDE_IO_POST
    else       wr_rsp_q <= 1'b0;
`else
    else       wr_rsp_q <= wr_push;
`endif
end

assign lsu_rsp_valid = (per_rvalid_cpu & per_rready_cpu & per_rlast_cpu)
                     | wr_rsp_q;
assign lsu_rsp_data  = per_rdata_cpu;
// Surface read errors only; write errors are dropped (writes posted).
assign lsu_rsp_error = (per_rvalid_cpu & per_rready_cpu & per_rlast_cpu)
                       ? (per_rresp_cpu != 2'b00)
                       : 1'b0;
assign lsu_cmd_ready = lsu_cmd_can_accept;

// Read FSM — 1-deep, identical behavior to the previous shim.
always @(posedge clk or posedge reset) begin
    if (reset) begin
        lsu_inflight_read <= 1'b0;
        lsu_ar_sent       <= 1'b0;
        lsu_rd_addr       <= 32'b0;
    end else begin
        if (lsu_cmd_fire && !lsu_cmd_write) begin
            lsu_rd_addr <= lsu_cmd_addr;
        end
        if (per_arvalid_cpu && per_arready_cpu) lsu_ar_sent <= 1'b1;
        if (per_rvalid_cpu  && per_rready_cpu && per_rlast_cpu) begin
            lsu_inflight_read <= 1'b0;
            lsu_ar_sent       <= 1'b0;
        end else if (lsu_cmd_fire && !lsu_cmd_write) begin
            lsu_inflight_read <= 1'b1;
        end
    end
end

// M2 match scan: how many consecutive head entries share addr+mask?
// burst_awlen_calc is N-1 (0=single beat, 3=4-beat burst).  Combinational
// — at the AW handshake posedge, both the slice and our burst_awlen
// register sample the same value, so they stay consistent through the
// W phase.
wire [WR_PTR_W-1:0] head1 = wr_head + {{(WR_PTR_W-1){1'b0}}, 1'b1};
wire [WR_PTR_W-1:0] head2 = wr_head + 2'd2;
wire [WR_PTR_W-1:0] head3 = wr_head + 2'd3;
// Same-address FIXED-burst coalescing is only legal for the LOCAL (periph)
// target, which honors awburst==FIXED (req_addr held across beats).  The
// SDRAM and CRAM0 target ports leave m_awburst unconnected and treat any
// multi-beat write as INCR, so a coalesced FIXED burst routed there would
// scatter the 2nd..Nth beats to addr+4, addr+8, ... and corrupt memory.
// Gate coalescing on the head address decoding to LOCAL; otherwise force
// burst_awlen_calc=0 (single INCR beat).  (Decoded inline here because
// decode_target is defined later in the file.)
wire [31:0] coalesce_addr = wr_addr_mem[wr_head];
wire coalesce_is_sdram = (coalesce_addr[31:26] == 6'b000100)
                      || (coalesce_addr[31:26] == 6'b010100);
wire coalesce_is_cram0 = (coalesce_addr[31:24] == 8'h30)
                      || (coalesce_addr[31:24] == 8'h38);
wire coalesce_ok = !coalesce_is_sdram && !coalesce_is_cram0; // LOCAL only
wire match01 = coalesce_ok
            && (wr_count >= 3'd2)
            && wr_matches_prev[head1];
wire match02 = match01 && (wr_count >= 3'd3)
            && wr_matches_prev[head2];
wire match03 = match02 && (wr_count >= 3'd4)
            && wr_matches_prev[head3];

wire [WR_PTR_W-1:0] burst_awlen_calc = match03 ? 2'd3
                                     : match02 ? 2'd2
                                     : match01 ? 2'd1
                                     : 2'd0;
// Once AW is presented, additional pushes cannot extend its advertised
// burst under backpressure. Capture the first stalled presentation; a
// ready target still accepts the current run without an extra cycle.
wire [WR_PTR_W-1:0] presented_awlen = awlen_held ? held_awlen : burst_awlen_calc;

// W-beat data routing: head + w_idx for both single-beat and burst.
wire [WR_PTR_W-1:0] w_idx     = wr_head + burst_w_idx;
wire [31:0]         w_addr    = wr_addr_mem[wr_head];   // FIXED: same every beat
wire [31:0]         w_data    = wr_data_mem[w_idx];
wire [3:0]          w_mask    = wr_mask_mem[w_idx];
// W may be accepted before, with, or after AW. Before AW acceptance,
// WLAST must describe the presented burst, including while W is stalled;
// afterwards it uses the accepted length. The previous transaction's
// burst_awlen is never valid for a newly presented W beat.
wire [WR_PTR_W-1:0] eff_burst_awlen =
    lsu_aw_sent ? burst_awlen : presented_awlen;
wire                w_is_last = (burst_w_idx == eff_burst_awlen);

`ifdef INCLUDE_CPU_WRQ_MLAB
// Payload reset is unnecessary: count/head validity masks empty entries.
// Valid W reads occupied entries, enqueue writes the unoccupied tail; full
// blocks enqueue, so no valid same-address read/write can occur.
always @(posedge clk) begin
`ifdef INCLUDE_FASTPATH
    if (!reset && wr_write)
        wr_data_mem[wr_free] <= lsu_cmd_data;
`else
    if (!reset && wr_push)
        wr_data_mem[wr_tail] <= lsu_cmd_data;
`endif
end

// Valid head/W reads cannot alias the free tail. Empty-head metadata is
// ignored; each non-head match flag is computed against the prior push,
// held in registers instead of a second (tail-1) read port.
always @(posedge clk) begin
`ifdef INCLUDE_FASTPATH
    if (!reset && wr_write) begin
        wr_addr_mem[wr_free] <= lsu_cmd_addr;
        wr_mask_mem[wr_free] <= lsu_cmd_mask;
`else
    if (!reset && wr_push) begin
        wr_addr_mem[wr_tail] <= lsu_cmd_addr;
        wr_mask_mem[wr_tail] <= lsu_cmd_mask;
`endif
    end
end

// Write FIFO push/pop and burst tracking.
reg [31:0] wr_previous_addr;
reg [3:0] wr_previous_mask;
always @(posedge clk) begin
`ifdef INCLUDE_FASTPATH
    if (!reset && wr_write) begin
`else
    if (!reset && wr_push) begin
`endif
        wr_previous_addr <= lsu_cmd_addr;
        wr_previous_mask <= lsu_cmd_mask;
    end
end
`else
// Write FIFO push/pop and burst tracking.
integer wi;
wire [WR_PTR_W-1:0] wr_previous = wr_tail - 2'd1;
`endif
always @(posedge clk or posedge reset) begin
    if (reset) begin
        wr_head     <= {WR_PTR_W{1'b0}};
        wr_tail     <= {WR_PTR_W{1'b0}};
        wr_count    <= {WR_CNT_W{1'b0}};
        wr_matches_prev <= 0;
        lsu_aw_sent <= 1'b0;
        lsu_w_sent  <= 1'b0;
        burst_awlen <= {WR_PTR_W{1'b0}};
        burst_w_idx <= {WR_PTR_W{1'b0}};
        awlen_held <= 1'b0;
        held_awlen <= 0;
`ifndef INCLUDE_CPU_WRQ_MLAB
        for (wi = 0; wi < WR_FIFO_DEPTH; wi = wi + 1) begin
            wr_addr_mem[wi] <= 32'b0;
            wr_data_mem[wi] <= 32'b0;
            wr_mask_mem[wi] <= 4'b0;
        end
`endif
    end else begin
`ifdef INCLUDE_FASTPATH
`ifdef INCLUDE_CPU_WRQ_MLAB
        if (wr_write)
            wr_matches_prev[wr_free] <=
                (lsu_cmd_addr == wr_previous_addr) &&
                (lsu_cmd_mask == wr_previous_mask) && wr_prev_ok;
`endif
        if (wr_push) begin
`ifndef INCLUDE_CPU_WRQ_MLAB
            wr_matches_prev[wr_tail] <=
                (lsu_cmd_addr == wr_addr_mem[wr_previous]) &&
                (lsu_cmd_mask == wr_mask_mem[wr_previous]);
            wr_addr_mem[wr_tail] <= lsu_cmd_addr;
            wr_data_mem[wr_tail] <= lsu_cmd_data;
            wr_mask_mem[wr_tail] <= lsu_cmd_mask;
`endif
`else
        if (wr_push) begin
`ifdef INCLUDE_CPU_WRQ_MLAB
            wr_matches_prev[wr_tail] <=
                (lsu_cmd_addr == wr_previous_addr) &&
                (lsu_cmd_mask == wr_previous_mask);
`else
            wr_matches_prev[wr_tail] <=
                (lsu_cmd_addr == wr_addr_mem[wr_previous]) &&
                (lsu_cmd_mask == wr_mask_mem[wr_previous]);
            wr_addr_mem[wr_tail] <= lsu_cmd_addr;
            wr_data_mem[wr_tail] <= lsu_cmd_data;
            wr_mask_mem[wr_tail] <= lsu_cmd_mask;
`endif
`endif
            wr_tail              <= wr_tail + {{(WR_PTR_W-1){1'b0}}, 1'b1};
        end

        // B retires the entire burst — pop burst_awlen+1 entries, reset
        // per-burst state so the next AW handshake re-latches.
`ifdef INCLUDE_RING_PUSH
        if (wr_pop_any) begin
            wr_head     <= wr_head + (wr_pop_len + {{(WR_PTR_W-1){1'b0}}, 1'b1});
`else
        if (wr_pop) begin
            wr_head     <= wr_head + (burst_awlen + {{(WR_PTR_W-1){1'b0}}, 1'b1});
`endif
            lsu_aw_sent <= 1'b0;
            lsu_w_sent  <= 1'b0;
            burst_w_idx <= {WR_PTR_W{1'b0}};
        end

        // AW handshake: latch awlen for the W phase + mark sent.
        if (per_awvalid_cpu && per_awready_cpu) begin
            lsu_aw_sent <= 1'b1;
            burst_awlen <= presented_awlen;
            awlen_held <= 1'b0;
        end else if (per_awvalid_cpu && !awlen_held) begin
            held_awlen <= burst_awlen_calc;
            awlen_held <= 1'b1;
        end

        // W beat: advance w_idx, set w_sent on wlast.
        if (per_wvalid_cpu && per_wready_cpu) begin
            if (w_is_last) lsu_w_sent <= 1'b1;
            else           burst_w_idx <= burst_w_idx + {{(WR_PTR_W-1){1'b0}}, 1'b1};
        end

        // FIFO count delta accounts for posted push and burst-sized pop.
`ifdef INCLUDE_RING_PUSH
        case ({wr_push, wr_pop_any})
            2'b10: wr_count <= wr_count + 3'd1;
            2'b01: wr_count <= wr_count - {1'b0, wr_pop_len} - 3'd1;
            2'b11: wr_count <= wr_count - {1'b0, wr_pop_len};
`else
        case ({wr_push, wr_pop})
            2'b10: wr_count <= wr_count + 3'd1;
            2'b01: wr_count <= wr_count - {1'b0, burst_awlen} - 3'd1;
            2'b11: wr_count <= wr_count - {1'b0, burst_awlen};
`endif
            default: ;
        endcase
    end
end

// AR channel — drive while we have a read in flight but AR not yet accepted.
assign per_arvalid_cpu = lsu_inflight_read & ~lsu_ar_sent;
assign per_araddr_cpu  = lsu_rd_addr;
assign per_arlen_cpu   = 8'd0;
assign per_rready_cpu  = 1'b1;

// AW channel. Length and burst type describe the presented run and stay
// stable under backpressure. The target and our burst_awlen register
// sample the same value on the AW handshake edge.
// awburst=FIXED when coalescing keeps req_addr pinned across beats;
// awburst=INCR for single beats so
// non-burst-aware slaves keep their existing behavior.
`ifdef INCLUDE_RING_PUSH
assign per_awvalid_cpu = !wr_fifo_empty & ~lsu_aw_sent & ~head_is_ring;
`else
assign per_awvalid_cpu = !wr_fifo_empty & ~lsu_aw_sent;
`endif
assign per_awaddr_cpu  = w_addr;
assign per_awlen_cpu   = {{(8-WR_PTR_W){1'b0}}, presented_awlen};
assign per_awburst_cpu = (presented_awlen != {WR_PTR_W{1'b0}}) ? 2'b00 : 2'b01;

// W channel — beat data from FIFO[head + w_idx]; wlast on the final beat.
`ifdef INCLUDE_RING_PUSH
assign per_wvalid_cpu  = !wr_fifo_empty & ~lsu_w_sent & ~head_is_ring;
`else
assign per_wvalid_cpu  = !wr_fifo_empty & ~lsu_w_sent;
`endif
assign per_wdata_cpu   = w_data;
`ifdef INCLUDE_RING_PUSH
assign ring_push_data  = w_data;   // no beat has been sent for this head, so w_idx is the head
`endif
assign per_wstrb_cpu   = w_mask;
assign per_wlast_cpu   = w_is_last;
assign per_bready_cpu  = 1'b1;

// Private one-refill/one-writeback CPU has no AXI ID bits. The unchanged
// external slices/fabric retain their wider interface with constant ID zero;
// only one transaction per CPU read/write channel can be outstanding.
assign i_arid_cpu = 0;
`ifdef OS30_CPU_IDS
// Two D$ refill and two writeback slots: one ID bit per channel.
wire [0:0] mem_arid_1, mem_awid_1;
assign mem_arid_cpu = {1'b0, mem_arid_1};
assign mem_awid_cpu = {1'b0, mem_awid_1};
`else
assign mem_arid_cpu = 0;
assign mem_awid_cpu = 0;
`endif
VexiiRiscv cpu (
    .clk  (clk),
    .reset(reset),
`ifdef OS30_CPU_IDS
    .LsuL1Axi4Plugin_logic_axi_aw_payload_id(mem_awid_1),
    .LsuL1Axi4Plugin_logic_axi_b_payload_id (mem_bid_cpu[0]),
    .LsuL1Axi4Plugin_logic_axi_ar_payload_id(mem_arid_1),
    .LsuL1Axi4Plugin_logic_axi_r_payload_id (mem_rid_cpu[0]),
`endif

    // Privileged time counter — tie to zero (we don't use rdtime from the CSR).
    .PrivilegedPlugin_logic_rdtime(64'd0),

    .PrivilegedPlugin_logic_harts_0_int_m_timer   (int_m_timer),
    .PrivilegedPlugin_logic_harts_0_int_m_software(1'b0),
    .PrivilegedPlugin_logic_harts_0_int_m_external(int_m_external),

    // FetchL1Axi4 (I-cache refills, read-only).  All channels routed
    // through axi_register_slice instances below — VexiiRiscv connects
    // to the *_cpu wires; the slice outputs drive i_* (post-slice).
    .FetchL1Axi4Plugin_logic_axi_ar_valid        (i_arvalid_cpu),
    .FetchL1Axi4Plugin_logic_axi_ar_ready        (i_arready_cpu),
    .FetchL1Axi4Plugin_logic_axi_ar_payload_addr (i_araddr_cpu),
    .FetchL1Axi4Plugin_logic_axi_ar_payload_len  (i_arlen_cpu),
    .FetchL1Axi4Plugin_logic_axi_ar_payload_size (),
    .FetchL1Axi4Plugin_logic_axi_ar_payload_burst(),
    .FetchL1Axi4Plugin_logic_axi_ar_payload_cache(),
    .FetchL1Axi4Plugin_logic_axi_ar_payload_prot (),
    .FetchL1Axi4Plugin_logic_axi_r_valid         (i_rvalid_cpu),
    .FetchL1Axi4Plugin_logic_axi_r_ready         (i_rready_cpu),
    .FetchL1Axi4Plugin_logic_axi_r_payload_data  (i_rdata_cpu),
    .FetchL1Axi4Plugin_logic_axi_r_payload_resp  (i_rresp_cpu),
    .FetchL1Axi4Plugin_logic_axi_r_payload_last  (i_rlast_cpu),

    // LsuL1Axi4 (D-cache refills/writebacks + cbo.*) — sliced.
    .LsuL1Axi4Plugin_logic_axi_aw_valid        (mem_awvalid_cpu),
    .LsuL1Axi4Plugin_logic_axi_aw_ready        (mem_awready_cpu),
    .LsuL1Axi4Plugin_logic_axi_aw_payload_addr (mem_awaddr_cpu),
    .LsuL1Axi4Plugin_logic_axi_aw_payload_len  (mem_awlen_cpu),
    .LsuL1Axi4Plugin_logic_axi_aw_payload_size (),
    .LsuL1Axi4Plugin_logic_axi_aw_payload_burst(mem_awburst_cpu),
    .LsuL1Axi4Plugin_logic_axi_aw_payload_cache(),
    .LsuL1Axi4Plugin_logic_axi_aw_payload_prot (),
    .LsuL1Axi4Plugin_logic_axi_w_valid         (mem_wvalid_cpu),
    .LsuL1Axi4Plugin_logic_axi_w_ready         (mem_wready_cpu),
    .LsuL1Axi4Plugin_logic_axi_w_payload_data  (mem_wdata_cpu),
    .LsuL1Axi4Plugin_logic_axi_w_payload_strb  (mem_wstrb_cpu),
    .LsuL1Axi4Plugin_logic_axi_w_payload_last  (mem_wlast_cpu),
    .LsuL1Axi4Plugin_logic_axi_b_valid         (mem_bvalid_cpu),
    .LsuL1Axi4Plugin_logic_axi_b_ready         (mem_bready_cpu),
    .LsuL1Axi4Plugin_logic_axi_b_payload_resp  (mem_bresp_cpu),
    .LsuL1Axi4Plugin_logic_axi_ar_valid        (mem_arvalid_cpu),
    .LsuL1Axi4Plugin_logic_axi_ar_ready        (mem_arready_cpu),
    .LsuL1Axi4Plugin_logic_axi_ar_payload_addr (mem_araddr_cpu),
    .LsuL1Axi4Plugin_logic_axi_ar_payload_len  (mem_arlen_cpu),
    .LsuL1Axi4Plugin_logic_axi_ar_payload_size (),
    .LsuL1Axi4Plugin_logic_axi_ar_payload_burst(),
    .LsuL1Axi4Plugin_logic_axi_ar_payload_cache(),
    .LsuL1Axi4Plugin_logic_axi_ar_payload_prot (),
    .LsuL1Axi4Plugin_logic_axi_r_valid         (mem_rvalid_cpu),
    .LsuL1Axi4Plugin_logic_axi_r_ready         (mem_rready_cpu),
    .LsuL1Axi4Plugin_logic_axi_r_payload_data  (mem_rdata_cpu),
    .LsuL1Axi4Plugin_logic_axi_r_payload_resp  (mem_rresp_cpu),
    .LsuL1Axi4Plugin_logic_axi_r_payload_last  (mem_rlast_cpu),

    // LsuPlugin native IO bus (goes through the shim above to per_* AXI)
`ifdef INCLUDE_IO_POST
    .io_post_write(io_post_write), .io_post_commit(io_post_commit), .io_post_full(io_post_full),
`endif
    .LsuPlugin_logic_bus_cmd_valid           (lsu_cmd_valid),
    .LsuPlugin_logic_bus_cmd_ready           (lsu_cmd_ready),
    .LsuPlugin_logic_bus_cmd_payload_write   (lsu_cmd_write),
    .LsuPlugin_logic_bus_cmd_payload_address (lsu_cmd_addr),
    .LsuPlugin_logic_bus_cmd_payload_data    (lsu_cmd_data),
    .LsuPlugin_logic_bus_cmd_payload_size    (),
    .LsuPlugin_logic_bus_cmd_payload_mask    (lsu_cmd_mask),
    .LsuPlugin_logic_bus_cmd_payload_io      (),
    .LsuPlugin_logic_bus_cmd_payload_fromHart(),
    .LsuPlugin_logic_bus_cmd_payload_uopId   (),
    .LsuPlugin_logic_bus_rsp_valid           (lsu_rsp_valid),
    .LsuPlugin_logic_bus_rsp_payload_error   (lsu_rsp_error),
    .LsuPlugin_logic_bus_rsp_payload_data    (lsu_rsp_data)
);

// ============================================================
// AXI register slices (Phase 2)
//
// One slice per AXI channel.  Each bundles the channel's payload
// signals into a single packed bus that the slice carries unchanged
// across a 1-cycle register stage.  Throughput unchanged; latency
// +1 cycle each direction; placement freedom for VexiiRiscv.
// ============================================================

// ---- i_axi (read-only) ----
//   AR payload = {target[1:0], araddr[31:0], arid[0], arlen[7:0]} = 43 bits
// The AR/AW/W slices use FIFO_OUT so the target ports' grant (m_ready) only
// advances a read pointer.  The I$ target is decoded on the slice's input
// side and travels with the beat, so the grant cone starts at a stored
// target instead of re-decoding the registered address (decode_target is a
// pure function of araddr: identical selects, identical cycles).
wire [1:0] i_ar_target_cpu;
wire [1:0] i_ar_target_q;
axi_register_slice #(.W(43), .FIFO_OUT(1)) i_ar_slice (
    .clk(clk), .reset_n(reset_n),
    .s_valid (i_arvalid_cpu),  .s_ready (i_arready_cpu),
    .s_payload({i_ar_target_cpu, i_araddr_cpu, i_arid_cpu, i_arlen_cpu}),
    .m_valid (i_arvalid),      .m_ready (i_arready),
    .m_payload({i_ar_target_q,   i_araddr,     i_arid,     i_arlen})
);
//   R payload = {rdata[31:0], rid[0], rresp[1:0], rlast} = 36 bits
axi_register_slice #(.W(36)) i_r_slice (
    .clk(clk), .reset_n(reset_n),
    .s_valid (i_rvalid),       .s_ready (i_rready),
    .s_payload({i_rdata,     i_rid,     i_rresp,     i_rlast}),
    .m_valid (i_rvalid_cpu),   .m_ready (i_rready_cpu),
    .m_payload({i_rdata_cpu, i_rid_cpu, i_rresp_cpu, i_rlast_cpu})
);

// ---- mem_axi (D$ R/W) ----
//   AR = {araddr[31:0], arid[1:0], arlen[7:0]} = 42 bits
axi_register_slice #(.W(42), .FIFO_OUT(1)) mem_ar_slice (
    .clk(clk), .reset_n(reset_n),
    .s_valid (mem_arvalid_cpu),.s_ready (mem_arready_cpu),
    .s_payload({mem_araddr_cpu, mem_arid_cpu, mem_arlen_cpu}),
    .m_valid (mem_arvalid),    .m_ready (mem_arready),
    .m_payload({mem_araddr,     mem_arid,     mem_arlen})
);
//   R = {rdata[31:0], rid[1:0], rresp[1:0], rlast} = 37 bits
axi_register_slice #(.W(37)) mem_r_slice (
    .clk(clk), .reset_n(reset_n),
    .s_valid (mem_rvalid),     .s_ready (mem_rready),
    .s_payload({mem_rdata,     mem_rid,     mem_rresp,     mem_rlast}),
    .m_valid (mem_rvalid_cpu), .m_ready (mem_rready_cpu),
    .m_payload({mem_rdata_cpu, mem_rid_cpu, mem_rresp_cpu, mem_rlast_cpu})
);
//   AW = {awaddr[31:0], awid[1:0], awlen[7:0], awburst[1:0]} = 44 bits
axi_register_slice #(.W(44), .FIFO_OUT(1)) mem_aw_slice (
    .clk(clk), .reset_n(reset_n),
    .s_valid (mem_awvalid_cpu),.s_ready (mem_awready_cpu),
    .s_payload({mem_awaddr_cpu, mem_awid_cpu, mem_awlen_cpu, mem_awburst_cpu}),
    .m_valid (mem_awvalid),    .m_ready (mem_awready),
    .m_payload({mem_awaddr,     mem_awid,     mem_awlen,     mem_awburst})
);
//   W = {wdata[31:0], wstrb[3:0], wlast} = 37 bits
axi_register_slice #(.W(37), .FIFO_OUT(1)) mem_w_slice (
    .clk(clk), .reset_n(reset_n),
    .s_valid (mem_wvalid_cpu), .s_ready (mem_wready_cpu),
    .s_payload({mem_wdata_cpu, mem_wstrb_cpu, mem_wlast_cpu}),
    .m_valid (mem_wvalid),     .m_ready (mem_wready),
    .m_payload({mem_wdata,     mem_wstrb,     mem_wlast})
);
//   B = {bid[1:0], bresp[1:0]} = 4 bits
axi_register_slice #(.W(4))  mem_b_slice (
    .clk(clk), .reset_n(reset_n),
    .s_valid (mem_bvalid),     .s_ready (mem_bready),
    .s_payload({mem_bid,     mem_bresp}),
    .m_valid (mem_bvalid_cpu), .m_ready (mem_bready_cpu),
    .m_payload({mem_bid_cpu, mem_bresp_cpu})
);

// ---- per_axi (uncached LSU IO) ----
// ALM diet: the per_ar/per_aw/per_w/per_b register slices are REMOVED
// (pass-through assigns below).  The Phase-2 justification above (VexiiRiscv
// pin fan-out) does not apply to these channels: they do not originate in
// VexiiRiscv — they originate in the LSU shim above, whose outputs are
// already registered (per_araddr_cpu = registered lsu_rd_addr; AW/W
// payloads come from the registered 4-deep wr_*_mem write FIFO through
// shallow 4:1 muxes).  Their downstream is the target ports' decode/grant/
// FSM-latch cone, not a VexiiRiscv-internal path.  The shim's burst-
// coalescing race fix (eff_burst_awlen) is handshake-based and remains
// correct with zero-latency AW.
//
// per_r_slice is KEPT: per_rdata_cpu feeds lsu_rsp_data straight into
// VexiiRiscv's writeback network — that IS a genuine VexiiRiscv-boundary
// path the slice protects.
//
// STA-DEFERRED RISK: removal re-exposes the shim -> 3-target-port fan-out
// (reg -> decode_target -> grant -> port FSM latch, plus the
// global_per_*_busy ORs across three ports) as a single-cycle path.  Run a
// full STA compile after this change; if WNS/TNS degrade past the baseline
// (-0.728 / -18.5), fall back to removing only per_aw/per_w/per_b and
// restoring the per_ar slice.
assign per_arvalid     = per_arvalid_cpu;
assign per_arready_cpu = per_arready;
assign per_araddr      = per_araddr_cpu;
assign per_arlen       = per_arlen_cpu;

//   R = {rdata[31:0], rresp[1:0], rlast} = 35 bits
axi_register_slice #(.W(35)) per_r_slice (
    .clk(clk), .reset_n(reset_n),
    .s_valid (per_rvalid),     .s_ready (per_rready),
    .s_payload({per_rdata,     per_rresp,     per_rlast}),
    .m_valid (per_rvalid_cpu), .m_ready (per_rready_cpu),
    .m_payload({per_rdata_cpu, per_rresp_cpu, per_rlast_cpu})
);

assign per_awvalid     = per_awvalid_cpu;
assign per_awready_cpu = per_awready;
assign per_awaddr      = per_awaddr_cpu;
assign per_awlen       = per_awlen_cpu;
assign per_awburst     = per_awburst_cpu;

assign per_wvalid      = per_wvalid_cpu;
assign per_wready_cpu  = per_wready;
assign per_wdata       = per_wdata_cpu;
assign per_wstrb       = per_wstrb_cpu;
assign per_wlast       = per_wlast_cpu;

assign per_bvalid_cpu  = per_bvalid;
assign per_bready      = per_bready_cpu;
assign per_bresp_cpu   = per_bresp;

// ============================================================
// Address decode → target select
// ============================================================
// Target IDs (3 total).
//   0 — SDRAM   (0x10xxxxxx cached, 0x50xxxxxx uncached alias)
//   1 — CRAM0   (0x30xxxxxx, 0x38xxxxxx alias)
//   2 — LOCAL   (BRAM, peripherals, term FB, etc.)
function [2:0] decode_target;
    input [31:0] addr;
    begin
        if (addr[31:26] == 6'b000100 || addr[31:26] == 6'b010100)
            decode_target = 3'd0;   // SDRAM
        else if (addr[31:24] == 8'h30 || addr[31:24] == 8'h38)
            decode_target = 3'd1;   // CRAM0
        else
            decode_target = 3'd2;   // LOCAL
    end
endfunction

assign i_ar_target_cpu = decode_target(i_araddr_cpu);
wire [2:0] i_ar_target   = {1'b0, i_ar_target_q};
wire [2:0] per_ar_target = decode_target(per_araddr);
wire [2:0] per_aw_target = decode_target(per_awaddr);

// Per-(master, target) busy signals (see cpu_target_port.v).
// CRAM0 is per_axi-only (see the PMA-dead-path note at port_cram0 below),
// so it contributes no i/mem busy terms.
wire sdram_i_rd_busy, sdram_mem_rd_busy, sdram_mem_wr_busy, sdram_per_rd_busy, sdram_per_wr_busy;
wire cram0_per_rd_busy, cram0_per_wr_busy;
wire local_i_rd_busy, local_mem_rd_busy, local_mem_wr_busy, local_per_rd_busy, local_per_wr_busy;

// Per-(master, direction) global serialization — keeps responses in-order
// per master even though they may come back from different target ports.
wire global_i_rd_busy   = sdram_i_rd_busy   | local_i_rd_busy;
wire global_mem_rd_busy = sdram_mem_rd_busy | local_mem_rd_busy;
wire global_mem_wr_busy = sdram_mem_wr_busy | local_mem_wr_busy;
wire global_per_rd_busy = sdram_per_rd_busy | cram0_per_rd_busy | local_per_rd_busy;
wire global_per_wr_busy = sdram_per_wr_busy | cram0_per_wr_busy | local_per_wr_busy;

// i_axi / mem_axi have no CRAM0 select: the generated PMA (generate_vexii.sh,
// --region base=30000000,size=1000000,main=0,exe=0) makes CRAM0 non-
// executable (I$ fetch faults pre-bus) and non-cacheable (D$ never
// allocates/refills/writes back there), so target 3'd1 is unreachable from
// these masters — all CRAM0 traffic arrives on per_axi.
wire i_ar_is_sdram = i_arvalid && (i_ar_target == 3'd0) && !global_i_rd_busy;
wire i_ar_is_local = i_arvalid && (i_ar_target == 3'd2) && !global_i_rd_busy;

// The D$ only refills/writes back the main=1 region (0x10000000, always
// decode target 0), so the mem channels need no address decode at all.
wire mem_ar_is_sdram = mem_arvalid && !global_mem_rd_busy;
// mem_axi -> LOCAL is PMA-dead for the same reason: the only main=1
// (cacheable) region is 0x10000000 (SDRAM), so the D$ never refills or
// writes back to BRAM/IO — those go uncached over per_axi.  Tying the
// selects low lets port_local's mem branch and its busy terms fold away.
wire mem_ar_is_local = 1'b0;
wire mem_aw_is_sdram = mem_awvalid && !global_mem_wr_busy;
wire mem_aw_is_local = 1'b0;

wire per_ar_is_sdram = per_arvalid && (per_ar_target == 3'd0) && !global_per_rd_busy;
wire per_ar_is_cram0 = per_arvalid && (per_ar_target == 3'd1) && !global_per_rd_busy;
wire per_ar_is_local = per_arvalid && (per_ar_target == 3'd2) && !global_per_rd_busy;
wire per_aw_is_sdram = per_awvalid && (per_aw_target == 3'd0) && !global_per_wr_busy;
wire per_aw_is_cram0 = per_awvalid && (per_aw_target == 3'd1) && !global_per_wr_busy;
wire per_aw_is_local = per_awvalid && (per_aw_target == 3'd2) && !global_per_wr_busy;

// ============================================================
// Per-target contribution wires
// ============================================================
// SDRAM
wire        sdram_i_arready,   sdram_mem_arready,   sdram_per_arready;
wire        sdram_i_rvalid;    wire [31:0] sdram_i_rdata;   wire [0:0] sdram_i_rid;   wire [1:0] sdram_i_rresp;   wire sdram_i_rlast;
wire        sdram_mem_rvalid;  wire [31:0] sdram_mem_rdata; wire [1:0] sdram_mem_rid; wire [1:0] sdram_mem_rresp; wire sdram_mem_rlast;
wire        sdram_per_rvalid;  wire [31:0] sdram_per_rdata; wire [1:0] sdram_per_rresp; wire sdram_per_rlast;
wire        sdram_mem_awready, sdram_per_awready;
wire        sdram_mem_wready,  sdram_per_wready;
wire        sdram_mem_bvalid;  wire [1:0]  sdram_mem_bid;   wire [1:0] sdram_mem_bresp;
wire        sdram_per_bvalid;  wire [1:0]  sdram_per_bresp;

// CRAM0 — per_axi-only port, no i/mem contribution wires (PMA-dead paths,
// see the note at port_cram0).
wire        cram0_per_arready;
wire        cram0_per_rvalid;  wire [31:0] cram0_per_rdata; wire [1:0] cram0_per_rresp; wire cram0_per_rlast;
wire        cram0_per_awready;
wire        cram0_per_wready;
wire        cram0_per_bvalid;  wire [1:0]  cram0_per_bresp;

// LOCAL
wire        local_i_arready,   local_mem_arready,   local_per_arready;
wire        local_i_rvalid;    wire [31:0] local_i_rdata;   wire [0:0] local_i_rid;   wire [1:0] local_i_rresp;   wire local_i_rlast;
wire        local_mem_rvalid;  wire [31:0] local_mem_rdata; wire [1:0] local_mem_rid; wire [1:0] local_mem_rresp; wire local_mem_rlast;
wire        local_per_rvalid;  wire [31:0] local_per_rdata; wire [1:0] local_per_rresp; wire local_per_rlast;
wire        local_mem_awready, local_per_awready;
wire        local_mem_wready,  local_per_wready;
wire        local_mem_bvalid;  wire [1:0]  local_mem_bid;   wire [1:0] local_mem_bresp;
wire        local_per_bvalid;  wire [1:0]  local_per_bresp;

// ============================================================
// SDRAM target port
// ============================================================
`ifdef INCLUDE_CPU_PORT2
cpu_sdram_port port_sdram (
`else
cpu_target_port port_sdram (
`endif
    .clk    (clk),
    .reset_n(reset_n),

    .i_rd_select  (i_ar_is_sdram),
    .mem_rd_select(mem_ar_is_sdram),
    .per_rd_select(per_ar_is_sdram),
    .mem_wr_select(mem_aw_is_sdram),
    .per_wr_select(per_aw_is_sdram),

    .i_arvalid         (i_arvalid),
    .i_arready_contrib (sdram_i_arready),
    .i_araddr          (i_araddr),
    .i_arid            (i_arid),
    .i_arlen           (i_arlen),
    .i_rvalid_contrib  (sdram_i_rvalid),
    .i_rdata_contrib   (sdram_i_rdata),
    .i_rid_contrib     (sdram_i_rid),
    .i_rresp_contrib   (sdram_i_rresp),
    .i_rlast_contrib   (sdram_i_rlast),
    .i_rready          (i_rready),

    .mem_arvalid         (mem_arvalid),
    .mem_arready_contrib (sdram_mem_arready),
    .mem_araddr          (mem_araddr),
    .mem_arid            (mem_arid),
    .mem_arlen           (mem_arlen),
    .mem_rvalid_contrib  (sdram_mem_rvalid),
    .mem_rdata_contrib   (sdram_mem_rdata),
    .mem_rid_contrib     (sdram_mem_rid),
    .mem_rresp_contrib   (sdram_mem_rresp),
    .mem_rlast_contrib   (sdram_mem_rlast),
    .mem_rready          (mem_rready),
    .mem_awvalid         (mem_awvalid),
    .mem_awready_contrib (sdram_mem_awready),
    .mem_awaddr          (mem_awaddr),
    .mem_awid            (mem_awid),
    .mem_awlen            (mem_awlen),
    .mem_awburst         (mem_awburst),
    .mem_wvalid          (mem_wvalid),
    .mem_wready_contrib  (sdram_mem_wready),
    .mem_wdata           (mem_wdata),
    .mem_wstrb           (mem_wstrb),
    .mem_wlast           (mem_wlast),
    .mem_bvalid_contrib  (sdram_mem_bvalid),
    .mem_bid_contrib     (sdram_mem_bid),
    .mem_bresp_contrib   (sdram_mem_bresp),
    .mem_bready          (mem_bready),

    .per_arvalid         (per_arvalid),
    .per_arready_contrib (sdram_per_arready),
    .per_araddr          (per_araddr),
    .per_arlen           (per_arlen),
    .per_rvalid_contrib  (sdram_per_rvalid),
    .per_rdata_contrib   (sdram_per_rdata),
    .per_rresp_contrib   (sdram_per_rresp),
    .per_rlast_contrib   (sdram_per_rlast),
    .per_rready          (per_rready),
    .per_awvalid         (per_awvalid),
    .per_awready_contrib (sdram_per_awready),
    .per_awaddr          (per_awaddr),
    .per_awlen           (per_awlen),
    .per_awburst         (per_awburst),
    .per_wvalid          (per_wvalid),
    .per_wready_contrib  (sdram_per_wready),
    .per_wdata           (per_wdata),
    .per_wstrb           (per_wstrb),
    .per_wlast           (per_wlast),
    .per_bvalid_contrib  (sdram_per_bvalid),
    .per_bresp_contrib   (sdram_per_bresp),
    .per_bready          (per_bready),

    .m_arvalid (m_sdram_arvalid),
    .m_arready (m_sdram_arready),
    .m_araddr  (m_sdram_araddr),
    .m_arlen   (m_sdram_arlen),
    .m_rvalid  (m_sdram_rvalid),
    .m_rready  (m_sdram_rready),
    .m_rdata   (m_sdram_rdata),
    .m_rresp   (m_sdram_rresp),
    .m_rlast   (m_sdram_rlast),
    .m_awvalid (m_sdram_awvalid),
    .m_awready (m_sdram_awready),
    .m_awaddr  (m_sdram_awaddr),
    .m_awlen   (m_sdram_awlen),
    .m_awburst (),                  // SDRAM slave doesn't consume awburst (INCR-only)
    .m_wvalid  (m_sdram_wvalid),
    .m_wready  (m_sdram_wready),
    .m_wdata   (m_sdram_wdata),
    .m_wstrb   (m_sdram_wstrb),
    .m_wlast   (m_sdram_wlast),
    .m_bvalid  (m_sdram_bvalid),
    .m_bresp   (m_sdram_bresp),

    .i_rd_busy  (sdram_i_rd_busy),
    .mem_rd_busy(sdram_mem_rd_busy),
    .mem_wr_busy(sdram_mem_wr_busy),
    .per_rd_busy(sdram_per_rd_busy),
    .per_wr_busy(sdram_per_wr_busy)
);

// ============================================================
// CRAM0 target port — per_axi-only specialization
// ============================================================
// PMA-dead-path removal, NOT feature gating: the generated VexiiRiscv PMA
// (src/fpga/vendor/vexriscv/generate_vexii.sh,
//  --region base=30000000,size=1000000,main=0,exe=0) marks CRAM0
// non-executable and non-cacheable, so:
//   - i_axi can never fetch from 0x30/0x38 (exe=0 faults inside the CPU,
//     and the adjacent executable regions 0x0-0x8000 / 0x10000000+64MB do
//     not abut CRAM0, so NL-prefetch slop can't decode here either);
//   - mem_axi (D$/LsuL1) never refills or writes back lines there (main=0)
//     and cbo.* finds no line to flush.
// Every reachable CRAM0 access goes down the LSU's uncached per_axi path —
// the "single-master CRAM0" invariant validated 10/10 on hardware.
// cpu_target_port_per is the same port with the 3-way round-robin, i/mem
// sticky response slots, and the mem write branch removed; per_axi
// behaviour is cycle-identical.  If the PMA ever re-enables main/exe on
// 0x30000000, revert this instance to the full cpu_target_port.
cpu_target_port_per port_cram0 (
    .clk    (clk),
    .reset_n(reset_n),

    .per_rd_select(per_ar_is_cram0),
    .per_wr_select(per_aw_is_cram0),

    .per_arvalid         (per_arvalid),
    .per_arready_contrib (cram0_per_arready),
    .per_araddr          (per_araddr),
    .per_arlen           (per_arlen),
    .per_rvalid_contrib  (cram0_per_rvalid),
    .per_rdata_contrib   (cram0_per_rdata),
    .per_rresp_contrib   (cram0_per_rresp),
    .per_rlast_contrib   (cram0_per_rlast),
    .per_rready          (per_rready),
    .per_awvalid         (per_awvalid),
    .per_awready_contrib (cram0_per_awready),
    .per_awaddr          (per_awaddr),
    .per_awlen           (per_awlen),
    .per_awburst         (per_awburst),
    .per_wvalid          (per_wvalid),
    .per_wready_contrib  (cram0_per_wready),
    .per_wdata           (per_wdata),
    .per_wstrb           (per_wstrb),
    .per_wlast           (per_wlast),
    .per_bvalid_contrib  (cram0_per_bvalid),
    .per_bresp_contrib   (cram0_per_bresp),
    .per_bready          (per_bready),

    .m_arvalid (m_cram0_arvalid),
    .m_arready (m_cram0_arready),
    .m_araddr  (m_cram0_araddr),
    .m_arlen   (m_cram0_arlen),
    .m_rvalid  (m_cram0_rvalid),
    .m_rready  (m_cram0_rready),
    .m_rdata   (m_cram0_rdata),
    .m_rresp   (m_cram0_rresp),
    .m_rlast   (m_cram0_rlast),
    .m_awvalid (m_cram0_awvalid),
    .m_awready (m_cram0_awready),
    .m_awaddr  (m_cram0_awaddr),
    .m_awlen   (m_cram0_awlen),
    .m_awburst (),                  // CRAM0 slave doesn't consume awburst (sync-burst is INCR-only)
    .m_wvalid  (m_cram0_wvalid),
    .m_wready  (m_cram0_wready),
    .m_wdata   (m_cram0_wdata),
    .m_wstrb   (m_cram0_wstrb),
    .m_wlast   (m_cram0_wlast),
    .m_bvalid  (m_cram0_bvalid),
    .m_bresp   (m_cram0_bresp),

    .per_rd_busy(cram0_per_rd_busy),
    .per_wr_busy(cram0_per_wr_busy)
);

// ============================================================
// LOCAL target port
// ============================================================
cpu_target_port port_local (
    .clk    (clk),
    .reset_n(reset_n),

    .i_rd_select  (i_ar_is_local),
    .mem_rd_select(mem_ar_is_local),
    .per_rd_select(per_ar_is_local),
    .mem_wr_select(mem_aw_is_local),
    .per_wr_select(per_aw_is_local),

    .i_arvalid         (i_arvalid),
    .i_arready_contrib (local_i_arready),
    .i_araddr          (i_araddr),
    .i_arid            (i_arid),
    .i_arlen           (i_arlen),
    .i_rvalid_contrib  (local_i_rvalid),
    .i_rdata_contrib   (local_i_rdata),
    .i_rid_contrib     (local_i_rid),
    .i_rresp_contrib   (local_i_rresp),
    .i_rlast_contrib   (local_i_rlast),
    .i_rready          (i_rready),

    .mem_arvalid         (mem_arvalid),
    .mem_arready_contrib (local_mem_arready),
    .mem_araddr          (mem_araddr),
    .mem_arid            (mem_arid),
    .mem_arlen           (mem_arlen),
    .mem_rvalid_contrib  (local_mem_rvalid),
    .mem_rdata_contrib   (local_mem_rdata),
    .mem_rid_contrib     (local_mem_rid),
    .mem_rresp_contrib   (local_mem_rresp),
    .mem_rlast_contrib   (local_mem_rlast),
    .mem_rready          (mem_rready),
    .mem_awvalid         (mem_awvalid),
    .mem_awready_contrib (local_mem_awready),
    .mem_awaddr          (mem_awaddr),
    .mem_awid            (mem_awid),
    .mem_awlen           (mem_awlen),
    .mem_awburst         (mem_awburst),
    .mem_wvalid          (mem_wvalid),
    .mem_wready_contrib  (local_mem_wready),
    .mem_wdata           (mem_wdata),
    .mem_wstrb           (mem_wstrb),
    .mem_wlast           (mem_wlast),
    .mem_bvalid_contrib  (local_mem_bvalid),
    .mem_bid_contrib     (local_mem_bid),
    .mem_bresp_contrib   (local_mem_bresp),
    .mem_bready          (mem_bready),

    .per_arvalid         (per_arvalid),
    .per_arready_contrib (local_per_arready),
    .per_araddr          (per_araddr),
    .per_arlen           (per_arlen),
    .per_rvalid_contrib  (local_per_rvalid),
    .per_rdata_contrib   (local_per_rdata),
    .per_rresp_contrib   (local_per_rresp),
    .per_rlast_contrib   (local_per_rlast),
    .per_rready          (per_rready),
    .per_awvalid         (per_awvalid),
    .per_awready_contrib (local_per_awready),
    .per_awaddr          (per_awaddr),
    .per_awlen           (per_awlen),
    .per_awburst         (per_awburst),
    .per_wvalid          (per_wvalid),
    .per_wready_contrib  (local_per_wready),
    .per_wdata           (per_wdata),
    .per_wstrb           (per_wstrb),
    .per_wlast           (per_wlast),
    .per_bvalid_contrib  (local_per_bvalid),
    .per_bresp_contrib   (local_per_bresp),
    .per_bready          (per_bready),

    .m_arvalid (m_local_arvalid),
    .m_arready (m_local_arready),
    .m_araddr  (m_local_araddr),
    .m_arlen   (m_local_arlen),
    .m_rvalid  (m_local_rvalid),
    .m_rready  (m_local_rready),
    .m_rdata   (m_local_rdata),
    .m_rresp   (m_local_rresp),
    .m_rlast   (m_local_rlast),
    .m_awvalid (m_local_awvalid),
    .m_awready (m_local_awready),
    .m_awaddr  (m_local_awaddr),
    .m_awlen   (m_local_awlen),
    .m_awburst (m_local_awburst),    // forwarded to axi_periph_slave at the top level
    .m_wvalid  (m_local_wvalid),
    .m_wready  (m_local_wready),
    .m_wdata   (m_local_wdata),
    .m_wstrb   (m_local_wstrb),
    .m_wlast   (m_local_wlast),
    .m_bvalid  (m_local_bvalid),
    .m_bresp   (m_local_bresp),

    .i_rd_busy  (local_i_rd_busy),
    .mem_rd_busy(local_mem_rd_busy),
    .mem_wr_busy(local_mem_wr_busy),
    .per_rd_busy(local_per_rd_busy),
    .per_wr_busy(local_per_wr_busy)
);

// ============================================================
// Master-facing aggregations (OR across target ports)
// ============================================================
// At most one target drives any given signal high because the *_select
// inputs are mutually exclusive per master (address decode picks exactly
// one target).

// CRAM0 contributes only to the per_* aggregations: its i/mem legs are
// PMA-dead (see the port_cram0 note above).
assign i_arready   = sdram_i_arready   | local_i_arready;
assign mem_arready = sdram_mem_arready | local_mem_arready;
assign per_arready = sdram_per_arready | cram0_per_arready | local_per_arready;
assign mem_awready = sdram_mem_awready | local_mem_awready;
assign per_awready = sdram_per_awready | cram0_per_awready | local_per_awready;
assign mem_wready  = sdram_mem_wready  | local_mem_wready;
assign per_wready  = sdram_per_wready  | cram0_per_wready  | local_per_wready;

// i R channel
assign i_rvalid = sdram_i_rvalid | local_i_rvalid;
assign i_rdata  = sdram_i_rvalid ? sdram_i_rdata
                : local_i_rdata;
assign i_rid    = sdram_i_rvalid ? sdram_i_rid
                : local_i_rid;
assign i_rresp  = sdram_i_rvalid ? sdram_i_rresp
                : local_i_rresp;
assign i_rlast  = sdram_i_rvalid ? sdram_i_rlast
                : local_i_rlast;

// mem R channel
assign mem_rvalid = sdram_mem_rvalid | local_mem_rvalid;
assign mem_rdata  = sdram_mem_rvalid ? sdram_mem_rdata
                  : local_mem_rdata;
assign mem_rid    = sdram_mem_rvalid ? sdram_mem_rid
                  : local_mem_rid;
assign mem_rresp  = sdram_mem_rvalid ? sdram_mem_rresp
                  : local_mem_rresp;
assign mem_rlast  = sdram_mem_rvalid ? sdram_mem_rlast
                  : local_mem_rlast;

// per R channel
assign per_rvalid = sdram_per_rvalid | cram0_per_rvalid | local_per_rvalid;
assign per_rdata  = sdram_per_rvalid ? sdram_per_rdata
                  : cram0_per_rvalid ? cram0_per_rdata
                  : local_per_rdata;
assign per_rresp  = sdram_per_rvalid ? sdram_per_rresp
                  : cram0_per_rvalid ? cram0_per_rresp
                  : local_per_rresp;
assign per_rlast  = sdram_per_rvalid ? sdram_per_rlast
                  : cram0_per_rvalid ? cram0_per_rlast
                  : local_per_rlast;

// mem B channel
assign mem_bvalid = sdram_mem_bvalid | local_mem_bvalid;
assign mem_bid    = sdram_mem_bvalid ? sdram_mem_bid
                  : local_mem_bid;
assign mem_bresp  = sdram_mem_bvalid ? sdram_mem_bresp
                  : local_mem_bresp;

// per B channel
assign per_bvalid = sdram_per_bvalid | cram0_per_bvalid | local_per_bvalid;
assign per_bresp  = sdram_per_bvalid ? sdram_per_bresp
                  : cram0_per_bvalid ? cram0_per_bresp
                  : local_per_bresp;

endmodule
