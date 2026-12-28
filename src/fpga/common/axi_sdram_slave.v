//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

//
// AXI4 Slave Wrapper for SDRAM (io_sdram word interface)
//
// Converts AXI4 transactions to the io_sdram word-level protocol:
//   word_rd/wr pulse → accepted → busy → rdata_valid (reads)
//
// Features:
//   - AXI reads up to 256 words, split into native bursts of at most 16 words
//   - Single and burst writes: each W beat → word_wr
//   - Optional serialized write-burst execution: keep the AXI side as one
//     AWLEN>0 transaction, but issue one conservative io_sdram word write per
//     beat.  This isolates hardware from the SDRAM burst-continuation path
//     while preserving lower upstream AXI/arbiter transaction volume.
//   - Single outstanding transaction (EARLY_WRITE_ACK: see below)
//   - 0 M10K (registers and MLAB response/write buffers)
//

`default_nettype none

module axi_sdram_slave #(
    parameter SERIALIZE_WRITE_BURSTS = 1'b0,
    // Largest AXI AWLEN that may execute as a native io_sdram burst when
    // SERIALIZE_WRITE_BURSTS is clear.  The arbiter coalesces contiguous GPU
    // framebuffer writes into bursts up to 8 beats (AWLEN 0..7); CPU writebacks
    // (AWLEN<=15) take the buffered S_WR_FILL path and issue one native burst.
    // Serialization only applies to AWLEN>15 or when SERIALIZE_WRITE_BURSTS set.
    parameter [7:0] MAX_NATIVE_WRITE_BURST_LEN = 8'd15,
    // Early write acknowledge (Pocket os25 INCLUDE_SDRAM_WRITE_PIPE; requires
    // io_sdram WR_DATA_LATCH=1).  0 (default) = legacy: every write holds the
    // slave until io_sdram's word_wr_done, so io_sdram idles through the B /
    // re-grant / re-issue round trip between consecutive writes.
    // 1 = a continuously-fed write (s_axi_wcont, i.e. the GPU posted queue) is
    // RELEASED as soon as io_sdram has accepted its command and, for a native
    // burst, every continuation beat has been handed over: B is returned and
    // the slave takes the next AW/AR, whose command then waits in io_sdram's
    // one-deep queue while the released write still executes.  io_sdram runs
    // ops strictly in order, so ordering against later reads/writes of any
    // master is unchanged.  Each released write still produces s_axi_bcommit
    // (one cycle) when its word_wr_done arrives, in release order, so the
    // arbiter can keep "B = committed to SDRAM" for the GPU.  At most two
    // released writes are outstanding (one executing, one queued).  CPU /
    // bridge writes (wcont=0) keep the legacy hold-until-done behaviour.
    parameter EARLY_WRITE_ACK = 0
) (
    input wire clk,
    input wire reset_n,

    // AXI4 Slave interface
    // AR channel (read address)
    input  wire        s_axi_arvalid,
    output reg         s_axi_arready,
    input  wire [31:0] s_axi_araddr,
    input  wire [7:0]  s_axi_arlen,

    // R channel (read data)
    output reg         s_axi_rvalid,
    input  wire        s_axi_rready,
    output reg  [31:0] s_axi_rdata,
    output reg  [1:0]  s_axi_rresp,
    output reg         s_axi_rlast,

    // AW channel (write address)
    input  wire        s_axi_awvalid,
    output reg         s_axi_awready,
    input  wire [31:0] s_axi_awaddr,
    input  wire [7:0]  s_axi_awlen,

    // W channel (write data)
    input  wire        s_axi_wvalid,
    output reg         s_axi_wready,
    input  wire [31:0] s_axi_wdata,
    input  wire [3:0]  s_axi_wstrb,
    input  wire        s_axi_wlast,

    // B channel (write response)
    output reg         s_axi_bvalid,
    input  wire        s_axi_bready,
    output reg  [1:0]  s_axi_bresp,

    // Asserted when this write's W data is supplied continuously (cannot
    // underrun) — e.g. the GPU posted-write queue.  Only such writes may take
    // the native streaming-burst path; writes that can stall WVALID mid-burst
    // (CPU cache-line writebacks) are forced to the serialized path, where each
    // beat waits for its own WVALID and so cannot latch a stale/duplicated word.
    input  wire        s_axi_wcont,
    // EARLY_WRITE_ACK: one-cycle pulse per released write, when it commits
    // (word_wr_done), oldest first.  Constant 0 when EARLY_WRITE_ACK == 0.
    output reg         s_axi_bcommit,

    // SDRAM word interface (directly to arbiter in core_top.v)
    output reg         sdram_rd,
    output reg         sdram_wr,
    output reg  [23:0] sdram_addr,
    output reg  [31:0] sdram_wdata,
    output reg  [3:0]  sdram_wstrb,
    output reg  [3:0]  sdram_burst_len,
    output reg  [3:0]  sdram_burst_wr_len,
    input  wire [31:0] sdram_rdata,
    input  wire        sdram_busy,
    input  wire        sdram_accepted,
    input  wire        sdram_rdata_valid,
    input  wire        sdram_wr_data_next, // io_sdram needs next word for burst write
    input  wire        sdram_wr_done,      // pulse: slave-issued write committed in io_sdram
    output wire [31:0] sdram_next_wdata,   // Active continuation word for io_sdram burst writes
    output wire [3:0]  sdram_next_wstrb,
    output wire [31:0] sdram_preload_wdata, // Beat 1 already captured before native 2-word issue
    output wire [3:0]  sdram_preload_wstrb
);

wire reset = ~reset_n;
`ifdef INCLUDE_SDRAM_OVERLAP
// The next command may follow at once: the request must drop with the accept,
// or the adapter sees no gap between the two and never forwards the second one.
wire cmd_hold = !sdram_accepted;
`elsif INCLUDE_FASTPATH
wire cmd_hold = 1'b1;
`endif

// FSM states
localparam S_IDLE      = 4'd0;
localparam S_RD_CMD    = 4'd1;  // Issue word_rd, wait for accepted
localparam S_RD_DAT    = 4'd2;  // Wait for rdata_valid, send R beats
localparam S_WR_CMD    = 4'd3;  // Issue word_wr, wait for accepted
localparam S_WR_DON    = 4'd4;  // Wait for write completion (!busy)
localparam S_WR_NEXT   = 4'd5;  // Accept next W beat (single-word writes)
localparam S_WR_BURST  = 4'd6;  // Streaming: io_sdram pulls data via wr_data_next
localparam S_WR_NATIVE_W0 = 4'd7; // Capture beat 0 on a real W handshake
localparam S_WR_NATIVE_W1 = 4'd8; // Capture beat 1 before issuing a 2-beat write
localparam S_WR_FILL   = 4'd9;  // Buffered writeback: fill local FIFO, then native burst
localparam S_WR_RESYNC = 4'd10; // AW/W desync: drain W to WLAST, error the B response

// Sticky count of AW/W desync events caught by the WLAST cross-checks in
// the W-accept states (each one is a would-have-been +8-shifted commit:
// a replayed or lost W beat upstream makes every later burst land one
// beat-pair off, region-wide).  Not register-mapped yet; visible in sim
// and to FPGA-editor probes.
reg [7:0] wlast_err_count;

reg [3:0] state;

// Transaction tracking
reg [7:0]  burst_len;    // ARLEN/AWLEN
reg [7:0]  beat_count;   // Beats completed
reg [31:0] addr_r;       // Current address (advances per beat)
reg        cmd_issued;   // word_rd/wr issued, waiting for accepted
reg [31:0] next_wdata;   // Pre-staged next W beat data (burst write)
reg [3:0]  next_wstrb;
reg [31:0] active_next_wdata; // Beat selected by the last sdram_wr_data_next pull
reg [3:0]  active_next_wstrb;
reg        wready_given; // Next W beat already accepted
reg        wcont_r;      // latched s_axi_wcont for the in-flight write
`undef SLV
`ifdef INCLUDE_SDRAM_SHORT3
// Timing only: these registers load by the state alone, also when nothing is taken, because nobody looks at them then.
// sdram_ratio_bridge offers reads and writes on one queue, so AR and AW carry the same address and length.
reg [31:0] slv_unused;
reg [7:0]  read_left;    // ARLEN minus the words already asked for
`define SLV(r) slv_unused
`else
`define SLV(r) r
`endif
`ifdef INCLUDE_WR_OVERLAP
// The words of the next group may already wait behind the last word of this one: nothing is taken after WLAST.
reg        w_last_taken;
wire       w_offer = s_axi_wvalid && !w_last_taken;
`define W_OFFER w_offer
`else
`define W_OFFER s_axi_wvalid
`endif
// EARLY_WRITE_ACK bookkeeping.  b_owed counts released writes whose
// word_wr_done has not arrived; done pulses are attributed oldest-first, so a
// done while b_owed != 0 always belongs to a released write (io_sdram executes
// in order and every released write was issued before the current one).
reg  [1:0] b_owed;
wire       owed_wr_done = EARLY_WRITE_ACK && sdram_wr_done && (b_owed != 2'd0);
wire       own_wr_done  = sdram_wr_done && !owed_wr_done;
reg        wr_op_done_seen; // sdram_wr_done pulse latched after our write was accepted; preferred over !sdram_busy because the busy signal stays high across unrelated io_sdram ops (scanout burst_rd, autorefresh) and starves single-word writes

// Buffered writeback path (de-serialized CPU cache-line evictions).
// A !wcont multi-beat write may stall WVALID mid-burst, so it cannot
// stream straight into io_sdram's continuation pulls.  Instead, accept
// the whole W burst into this local FIFO first (S_WR_FILL), then issue
// ONE native io_sdram burst write fed from the FIFO.  Once fully
// buffered, the burst is underrun-immune by construction — exactly the
// invariant s_axi_wcont exists to guarantee.  16x36 → MLAB.
// Structured as a textbook simple-dual-port memory (write in its own
// always block, free-running registered read head) so Quartus infers a
// memory instead of ~150 ALMs of FFs: same-block read+write tripped the
// read-during-write check ("uninferred due to asynchronous read logic")
// even though fill and drain are temporally disjoint by construction.
// The registered head is valid because io_sdram continuation pulls are
// >=2 cycles apart (ST_WRITE_2/3 datapath), pinned by sdram-wcont0.
// NOTE: an inline (* ramstyle *) attribute here reproducibly crashes
// Quartus 25.1std's Verific frontend (VRFX operators.cpp:2349) — the
// MLAB request lives in ap_core.qsf as a RAMSTYLE_ATTRIBUTE instance
// assignment instead.
reg [35:0] wbuf [0:15];
reg [35:0] wbuf_head;
wire wbuf_we = (state == S_WR_FILL) && s_axi_wvalid && s_axi_wready;
always @(posedge clk) begin
    if (wbuf_we)
        wbuf[wbuf_wptr] <= {s_axi_wstrb, s_axi_wdata};
    wbuf_head <= wbuf[wbuf_rptr];
end
reg [3:0]  wbuf_wptr;     // fill index (0..burst_len)
reg [3:0]  wbuf_rptr;     // pull-service index
reg        wbuf_active;   // in-flight write is FIFO-fed (treated as wcont)

// Stable continuation export for io_sdram burst write forwarding.  This is
// latched on the pull pulse, so longer native bursts can accept/pre-stage the
// following W beat without changing the word io_sdram is about to capture.
assign sdram_next_wdata = active_next_wdata;
assign sdram_next_wstrb = active_next_wstrb;
assign sdram_preload_wdata = next_wdata;
assign sdram_preload_wstrb = next_wstrb;
reg        started;      // accepted seen, waiting for completion

// The native SDRAM read stream cannot pause. Reserve a complete 16-word
// burst before issuing it; the registered R slot plus this FIFO can absorb
// every beat even if RREADY remains low indefinitely. A new native burst
// may start only when the FIFO is empty (the R slot may still be occupied).
// Bypass the FIFO while the master keeps up, preserving first-beat latency
// and one-word-per-cycle throughput.
`ifdef INCLUDE_FASTPATH
wire read_fifo_empty;
`endif
`ifdef INCLUDE_SDRAM_OVERLAP
// Overlapped reads: the FSM is free again once io_sdram has taken a read
// command.  Up to two native bursts may be on their way; this queue holds
// their lengths and marks the one that ends the AXI burst.  The response FIFO
// is 32 deep: a burst is issued only while it is empty and at most one other
// burst is outstanding, so 16 + 16 beats always fit.
reg  [1:0] rq_count;
reg  [4:0] rq_head, rq_next;        // {ends the AXI burst, native length - 1}
reg  [3:0] rq_beat;
wire read_incoming = sdram_rdata_valid;
`ifdef INCLUDE_SDRAM_SHORT4
reg  [3:0] rq_left;                 // rq_head[3:0] - rq_beat
reg        rq_end;                  // rq_left == 0
wire rq_beat_end   = rq_end;
`else
wire rq_beat_end   = (rq_beat == rq_head[3:0]);
`endif
wire beat_is_last  = rq_beat_end && rq_head[4];
wire rq_pop  = read_incoming && rq_beat_end;
wire rq_push = (state == S_RD_CMD) && cmd_issued && sdram_accepted;
wire [4:0] rq_new = {read_remaining <= 8'd15, native_read_len};
wire read_room = read_fifo_empty && !rq_count[1];
always @(posedge clk or posedge reset) begin
    if (reset) begin
        rq_count <= 2'd0; rq_head <= 5'd0; rq_next <= 5'd0; rq_beat <= 4'd0;
    end else begin
        rq_count <= rq_count + (rq_push ? 2'd1 : 2'd0) - (rq_pop ? 2'd1 : 2'd0);
        if (rq_push && (rq_count == (rq_pop ? 2'd1 : 2'd0))) rq_head <= rq_new;
        else if (rq_pop) rq_head <= rq_next;
        if (rq_push) rq_next <= rq_new;
        if (read_incoming) rq_beat <= rq_beat_end ? 4'd0 : rq_beat + 4'd1;
    end
end
`ifdef INCLUDE_SDRAM_SHORT4
always @(posedge clk or posedge reset) begin
    if (reset) begin rq_left <= 4'd0; rq_end <= 1'b1; end
    else if (rq_push && (rq_count == (rq_pop ? 2'd1 : 2'd0))) begin rq_left <= rq_new[3:0]; rq_end <= rq_new[3:0] == 4'd0; end
    else if (rq_pop) begin rq_left <= rq_next[3:0]; rq_end <= rq_next[3:0] == 4'd0; end
    else if (read_incoming) begin rq_left <= rq_left - 4'd1; rq_end <= rq_left == 4'd1; end
end
`ifdef VERILATOR
always @(posedge clk) if (!reset && read_incoming && rq_end != (rq_beat == rq_head[3:0])) $fatal(1, "MISMATCH rq_end");
`endif
`endif
`else
wire beat_is_last = (beat_count == burst_len);
wire read_incoming = (state == S_RD_DAT) && started && sdram_rdata_valid;
`ifdef INCLUDE_FASTPATH
wire read_room = read_fifo_empty;
`else
wire read_fifo_empty;
`endif
`endif
wire [32:0] read_fifo_head;
wire read_fifo_pop = s_axi_rvalid && s_axi_rready && !read_fifo_empty;
wire read_fifo_push = read_incoming && s_axi_rvalid &&
                      (!s_axi_rready || !read_fifo_empty);
`ifdef INCLUDE_SDRAM_OVERLAP
sync_fifo #(.WIDTH(33), .DEPTH(32), .ADDR_WIDTH(5),
`else
sync_fifo #(.WIDTH(33), .DEPTH(16), .ADDR_WIDTH(4),
`endif
`ifdef INCLUDE_SDRAM_SHORT4
            .REG_EMPTY(1),
`endif
            .RAMSTYLE("MLAB, no_rw_check")) read_fifo (
    .clk(clk), .reset(reset), .clear(1'b0),
    .push(read_fifo_push), .din({beat_is_last, sdram_rdata}),
    .pop(read_fifo_pop), .dout(read_fifo_head),
    .empty(read_fifo_empty), .full(), .count()
);
`ifdef INCLUDE_SDRAM_SHORT3
wire [7:0] read_remaining = read_left;
`else
wire [7:0] read_remaining = burst_len - beat_count;
`endif
wire [3:0] native_read_len = read_remaining > 8'd15 ? 4'd15 : read_remaining[3:0];

// Serialize a multi-beat write unless its W stream is continuously available
// (s_axi_wcont) or it was fully buffered locally (wbuf_active).  This keeps
// native streaming bursts for the GPU (queue-fed, underrun-immune) and the
// buffered writeback path, while anything too long for a native io_sdram
// burst stays on the safe per-beat path.
`ifdef INCLUDE_SDRAM_SHORT4
wire wr_serialized_now = SERIALIZE_WRITE_BURSTS ||
`else
wire write_burst_serialized = SERIALIZE_WRITE_BURSTS ||
`endif
                         (burst_len > MAX_NATIVE_WRITE_BURST_LEN) ||
                         (!wcont_r && !wbuf_active && (burst_len != 8'd0));
`ifdef INCLUDE_SDRAM_SHORT4
// Compares of the burst length and the counters, held in registers. The length stands still outside S_IDLE.
// A burst that is not wcont and fits is always buffered (S_WR_FILL), so only the length decides about the serialized path.
reg  [7:0] bl_m1, bl_m2;            // burst_len - 1, - 2
reg        bl_zero, bl_ser;         // burst_len == 0, serialized
reg        bc_eq, bc_last;          // beat_count == burst_len, == burst_len - 1
reg        wb_eq;                   // wbuf_wptr == burst_len[3:0]
wire       wb_take = (state == S_WR_FILL) && s_axi_wvalid && s_axi_wready;
always @(posedge clk) begin
    bl_m1 <= burst_len - 8'd1; bl_m2 <= burst_len - 8'd2;
    if (state == S_IDLE) begin
        bl_zero <= s_axi_awlen == 8'd0;
        bl_ser  <= SERIALIZE_WRITE_BURSTS || (s_axi_awlen > MAX_NATIVE_WRITE_BURST_LEN);
    end
    bc_eq   <= beat_count == burst_len;
    bc_last <= ((state == S_WR_BURST) && sdram_wr_data_next) ? (beat_count == bl_m2) : (beat_count == bl_m1);
    wb_eq   <= wb_take ? (wbuf_wptr == bl_m1[3:0]) : (wbuf_wptr == burst_len[3:0]);
end
wire write_burst_serialized = bl_ser;
wire bl_is_zero = bl_zero, bc_is_end = bc_eq, bc_is_last = bc_last, wb_is_end = wb_eq;
`define SLV_ONE_BEAT  bl_is_zero
`define SLV_ONE_BEAT0 bl_is_zero
`define SLV_MORE_BEATS !bl_is_zero
`define SLV_AT_END    bc_is_end
`define SLV_NOT_AT_END !bc_is_end
`define SLV_AT_LAST   bc_is_last
`define SLV_FILLED    wb_is_end
`define SLV_FILLED_P  wb_is_end
`ifdef VERILATOR
always @(posedge clk) if (!reset) begin
    if (state != S_IDLE && state != S_RD_CMD && bl_zero != (burst_len == 8'd0)) $fatal(1, "MISMATCH bl_zero");
    if ((state == S_WR_CMD || state == S_WR_BURST || state == S_WR_DON) && bl_ser != wr_serialized_now) $fatal(1, "MISMATCH bl_ser");
    if (state == S_WR_DON && started && (wr_op_done_seen || own_wr_done) && bc_eq != (beat_count == burst_len)) $fatal(1, "MISMATCH bc_eq done");
    if (state == S_WR_NEXT && s_axi_wvalid && s_axi_wready && bc_eq != (beat_count == burst_len)) $fatal(1, "MISMATCH bc_eq next");
    if (state == S_WR_BURST && bc_last != (beat_count == burst_len - 8'd1)) $fatal(1, "MISMATCH bc_last");
    if (wb_take && wb_eq != (wbuf_wptr == burst_len[3:0])) $fatal(1, "MISMATCH wb_eq");
end
`endif
`else
// Written out in place, to the letter: with named wires, or another width of a zero, the synthesis of os20 and os25
// gives more logic and a layout that misses timing.
`define SLV_ONE_BEAT  (burst_len == 8'd0)
`define SLV_ONE_BEAT0 burst_len == 0         // even the width of this zero counts
`define SLV_MORE_BEATS (burst_len != 8'd0)
`define SLV_AT_END    (beat_count == burst_len)
`define SLV_NOT_AT_END (beat_count != burst_len)
`define SLV_AT_LAST   (beat_count == burst_len - 8'd1)
`define SLV_FILLED    wbuf_wptr == burst_len[3:0]
`define SLV_FILLED_P  (wbuf_wptr == burst_len[3:0])
`endif
wire idle_aw_serialized = SERIALIZE_WRITE_BURSTS ||
                          (s_axi_awlen > MAX_NATIVE_WRITE_BURST_LEN) ||
                          (!s_axi_wcont && (s_axi_awlen != 8'd0));
// Any native (streaming) multi-beat write now preloads beats 0 and 1 via
// strict W handshakes before the command issues — io_sdram's rolling
// preload needs beat 1 resident at issue time so continuation beats can
// stream back-to-back without the old 2-dead-cycle pull bubble.
wire idle_aw_native = !idle_aw_serialized && (s_axi_awlen != 8'd0);
// EARLY_WRITE_ACK release points (wcont writes only).
//  * single word: the cycle io_sdram's queue accepts the command (its data is
//    latched in the command; WR_DATA_LATCH keeps it safe from the next one);
//  * native burst: once every continuation pull has been served
//    (beat_count == burst_len-1; beats 0/1 rode the command) and the final
//    W handshake has completed (no WREADY pending, nothing pre-staged, no
//    beat offered).  The slave then never touches active_next_* again before
//    the next burst's own pulls, so io_sdram's late capture of the last pulled
//    beat stays valid.
wire early_rel_cmd   = EARLY_WRITE_ACK && wcont_r && (state == S_WR_CMD) &&
                       cmd_issued && sdram_accepted && `SLV_ONE_BEAT;
wire early_rel_burst = EARLY_WRITE_ACK && wcont_r && !wbuf_active &&
                       (state == S_WR_BURST) && started &&
                       !wr_op_done_seen && !own_wr_done &&
                       `SLV_AT_LAST &&
                       !s_axi_wready && !wready_given && !`W_OFFER &&
                       !sdram_wr_data_next;
wire early_rel = early_rel_cmd || early_rel_burst;

// Multi-beat write whose W stream may stall (CPU dirty-line writeback):
// buffer-then-native-burst instead of 16 independent word writes.
wire idle_aw_buffered = !SERIALIZE_WRITE_BURSTS && !s_axi_wcont &&
                        (s_axi_awlen != 8'd0) &&
                        (s_axi_awlen <= MAX_NATIVE_WRITE_BURST_LEN);

`ifdef INCLUDE_SDRAM_SHORT3
always @(posedge clk) begin
    if (state == S_IDLE) begin
        addr_r <= s_axi_araddr; burst_len <= s_axi_arlen; read_left <= s_axi_arlen; wcont_r <= s_axi_wcont;
    end else if (state == S_RD_CMD && cmd_issued && sdram_accepted) begin
        addr_r <= addr_r + 32'd64; read_left <= read_left - 8'd16;
    end else if (state == S_WR_DON && started && (wr_op_done_seen || own_wr_done))
        addr_r <= addr_r + 32'd4;
    if (state == S_IDLE) begin
        sdram_addr         <= s_axi_araddr[25:2];
        sdram_burst_len    <= s_axi_arlen > 8'd15 ? 4'd15 : s_axi_arlen[3:0];
        sdram_burst_wr_len <= s_axi_arvalid ? {4{s_axi_araddr[0]}} : (idle_aw_serialized && (s_axi_awlen != 8'd0)) ? 4'd0 : s_axi_awlen[3:0];
    end else begin
        sdram_addr         <= addr_r[25:2];
        sdram_burst_len    <= native_read_len;
        sdram_burst_wr_len <= (state == S_RD_CMD) ? {4{addr_r[0]}} : (write_burst_serialized && `SLV_MORE_BEATS) ? 4'd0 : burst_len[3:0];
    end
    if (state == S_IDLE || state == S_WR_NATIVE_W0 || state == S_WR_NEXT || (state == S_WR_FILL && wbuf_wptr == 4'd0)) begin
        sdram_wdata <= s_axi_wdata; sdram_wstrb <= s_axi_wstrb;
    end
    if (state == S_WR_NATIVE_W1 || (state == S_WR_FILL && wbuf_wptr == 4'd1) ||
        (state == S_WR_BURST && !wbuf_active && (sdram_wr_data_next || !wready_given))) begin
        next_wdata <= s_axi_wdata; next_wstrb <= s_axi_wstrb;
    end
end
`endif

always @(posedge clk or posedge reset) begin
    if (reset) begin
        state <= S_IDLE;
        `SLV(burst_len) <= 0;
        beat_count <= 0;
        `SLV(addr_r) <= 0;
        cmd_issued <= 0;
        started <= 0;

        s_axi_arready <= 0;
        s_axi_rvalid <= 0;
        s_axi_rdata <= 0;
        s_axi_rresp <= 0;
        s_axi_rlast <= 0;
        s_axi_awready <= 0;
        s_axi_wready <= 0;
        s_axi_bvalid <= 0;
        s_axi_bresp <= 0;
        wlast_err_count <= 0;

        sdram_rd <= 0;
        sdram_wr <= 0;
        `SLV(sdram_addr) <= 0;
        `SLV(sdram_wdata) <= 0;
        `SLV(sdram_wstrb) <= 0;
        `SLV(sdram_burst_len) <= 0;
        `SLV(sdram_burst_wr_len) <= 0;
        `SLV(next_wdata) <= 0;
        `SLV(next_wstrb) <= 0;
        active_next_wdata <= 0;
        active_next_wstrb <= 0;
        wready_given <= 0;
        `SLV(wcont_r) <= 0;
`ifdef INCLUDE_WR_OVERLAP
        w_last_taken <= 0;
`endif
        wr_op_done_seen <= 0;
        wbuf_wptr <= 0;
        wbuf_rptr <= 0;
        wbuf_active <= 0;
        b_owed <= 2'd0;
        s_axi_bcommit <= 1'b0;

    end else begin
        // Defaults: deassert single-cycle signals.  rvalid and bvalid
        // are NOT in this list — they are "hold until *ready" signals
        // and are explicitly dropped on their respective handshakes
        // below.
        s_axi_arready <= 0;
        s_axi_awready <= 0;
        s_axi_wready <= 0;
        sdram_rd <= 0;
        sdram_wr <= 0;
        `SLV(sdram_burst_len) <= 0;
        `SLV(sdram_burst_wr_len) <= 0;

        // Consume the oldest queued response before accepting newer data.
        if (s_axi_rvalid && s_axi_rready) begin
            if (!read_fifo_empty) begin
                s_axi_rdata <= read_fifo_head[31:0];
                s_axi_rlast <= read_fifo_head[32];
            end else begin
                s_axi_rvalid <= 1'b0;
            end
        end
        if (s_axi_bvalid && s_axi_bready) s_axi_bvalid <= 1'b0;
`ifdef INCLUDE_SDRAM_OVERLAP
        // Read data returns whatever the command FSM is doing.
        if (read_incoming && (!s_axi_rvalid || (s_axi_rready && read_fifo_empty))) begin
            s_axi_rvalid <= 1'b1;
            s_axi_rdata  <= sdram_rdata;
            s_axi_rresp  <= 2'b00;
            s_axi_rlast  <= beat_is_last;
        end
`endif

        // Released-write accounting (constant 0 unless EARLY_WRITE_ACK).
        s_axi_bcommit <= owed_wr_done;
        b_owed <= b_owed + (early_rel ? 2'd1 : 2'd0) - (owed_wr_done ? 2'd1 : 2'd0);

        case (state)

        S_IDLE: begin
`ifdef INCLUDE_SDRAM_SHORT3
            beat_count <= 0;
`endif
            cmd_issued <= 0;
            started <= 0;
            // Reads have priority over writes.  Accept a new AR as soon
            // as the response FIFO is empty.  AR/AW fairness was attempted
            // (alternation, wire-factored, starvation timer) and each
            // variant pushed setup TNS from -31 to -130..-300 — the
            // slave's S_IDLE has a tight combinational path through
            // the early-issue `!sdram_busy` arms that fitter cannot
            // close at 100 MHz with extra inputs on the AR predicate.
            // Stage 2a (FBSS B-wait removal) gave 2x measured fps
            // without touching this path; if read-vs-write contention
            // remains the bottleneck, Stage 2b (multi-beat AW bursts)
            // amortises per-grant cost without modifying the priority.
`ifdef INCLUDE_FASTPATH
            if (s_axi_arvalid && read_room) begin
`else
            if (s_axi_arvalid && read_fifo_empty) begin
`endif
                s_axi_arready <= 1;
                `SLV(addr_r) <= s_axi_araddr;
                `SLV(burst_len) <= s_axi_arlen;
`ifndef INCLUDE_SDRAM_SHORT3
                beat_count <= 0;
`endif
                // Early command issue: if SDRAM idle, start read 1 cycle sooner
                if (!sdram_busy) begin
                    sdram_rd <= 1;
                    `SLV(sdram_addr) <= s_axi_araddr[25:2];
                    `SLV(sdram_burst_len) <= s_axi_arlen > 8'd15 ? 4'd15 : s_axi_arlen[3:0];
`ifdef INCLUDE_LINE_WRAP
                    `SLV(sdram_burst_wr_len) <= {4{s_axi_araddr[0]}};  // read: wrap in the 16-word line
`endif
                    cmd_issued <= 1;
                end
                state <= S_RD_CMD;
            end else if (s_axi_awvalid && (!s_axi_bvalid || s_axi_bready)) begin
                s_axi_awready <= 1;
                `SLV(addr_r) <= s_axi_awaddr;
                `SLV(burst_len) <= s_axi_awlen;
`ifndef INCLUDE_SDRAM_SHORT3
                beat_count <= 0;
`endif
                `SLV(wcont_r) <= s_axi_wcont;
                if (idle_aw_buffered) begin
                    // CPU writeback-class burst: collect every W beat into
                    // the local FIFO before any SDRAM command is issued.
                    wbuf_wptr <= 4'd0;
                    state <= S_WR_FILL;
                end else if (idle_aw_native) begin
                    // Native burst writes need a stricter W handshake than
                    // the legacy early-capture path below.  WREADY is a
                    // register, so sampling beat 1 immediately after sampling
                    // beat 0 duplicates beat 0 on a normal master.  Wait for
                    // two observed WVALID&WREADY handshakes first, then start
                    // io_sdram with beats 0 and 1 preloaded; beats 2+ stream
                    // through the pull interface (wcont guarantees they
                    // cannot underrun).
                    state <= S_WR_NATIVE_W0;
                end else if (s_axi_wvalid) begin
                    // Also accept W if valid (common case: AW and W arrive
                    // together).  This legacy early-capture path is safe for
                    // single/serialized writes because the first data beat is
                    // held stable until the registered WREADY handshake lands.
                    s_axi_wready <= 1;
                    `SLV(sdram_wdata) <= s_axi_wdata;
                    `SLV(sdram_wstrb) <= s_axi_wstrb;
                    // Early command issue for writes too
                    if (!sdram_busy) begin
                        sdram_wr <= 1;
                        `SLV(sdram_addr) <= s_axi_awaddr[25:2];
                        `SLV(sdram_burst_wr_len) <= (idle_aw_serialized && (s_axi_awlen != 8'd0))
                                            ? 4'd0 : s_axi_awlen[3:0];
                        cmd_issued <= 1;
                    end
                    state <= S_WR_CMD;
                end else begin
                    state <= S_WR_NEXT;
                end
            end
        end

        // ============================================
        // Read path
        // ============================================
        S_RD_CMD: begin
            // Wait for capacity for the entire unpausable native burst.
            if (!cmd_issued) begin
`ifdef INCLUDE_FASTPATH
                if (!sdram_busy && read_room) begin
`else
                if (!sdram_busy && read_fifo_empty) begin
`endif
                    sdram_rd <= 1;
                    `SLV(sdram_addr) <= addr_r[25:2];
                    `SLV(sdram_burst_len) <= native_read_len;
`ifdef INCLUDE_LINE_WRAP
                    `SLV(sdram_burst_wr_len) <= {4{addr_r[0]}};
`endif
                    cmd_issued <= 1;
                    started <= 0;
                end
            end else begin
                // Hold read request until arbiter accepts.
`ifdef INCLUDE_FASTPATH
                sdram_rd <= cmd_hold;
`else
                sdram_rd <= 1;
`endif
                `SLV(sdram_addr) <= addr_r[25:2];
                `SLV(sdram_burst_len) <= native_read_len;
`ifdef INCLUDE_LINE_WRAP
                `SLV(sdram_burst_wr_len) <= {4{addr_r[0]}};
`endif
                if (sdram_accepted) begin
`ifdef INCLUDE_SDRAM_OVERLAP
                    cmd_issued <= 0;
                    if (read_remaining > 8'd15) begin
                        // Next native burst of a long AXI read.
                        beat_count <= beat_count + 8'd16;
                        `SLV(addr_r) <= addr_r + 32'd64;
                    end else
                        state <= S_IDLE;
`else
                    started <= 1;
                    state <= S_RD_DAT;
`endif
                end
            end
        end

`ifndef INCLUDE_SDRAM_OVERLAP
        S_RD_DAT: begin
            if (read_incoming) begin
                if (!s_axi_rvalid || (s_axi_rready && read_fifo_empty)) begin
                    s_axi_rvalid <= 1'b1;
                    s_axi_rdata  <= sdram_rdata;
                    s_axi_rresp  <= 2'b00;
                    s_axi_rlast  <= beat_is_last;
                end
                beat_count <= beat_count + 1;
                if (beat_is_last) begin
                    cmd_issued <= 0;
                    started <= 0;
                    state <= S_IDLE;
                end else if (beat_count[3:0] == 4'd15) begin
                    // AXI permits 256 beats; io_sdram accepts at most 16.
                    // Keep the AXI transaction open across native bursts.
                    `SLV(addr_r) <= addr_r + 32'd64;
                    cmd_issued <= 0;
                    started <= 0;
                    state <= S_RD_CMD;
                end
            end
        end
`endif

        // ============================================
        // Write path
        // ============================================
        S_WR_CMD: begin
            // Issue write to SDRAM, hold until accepted
            if (!cmd_issued) begin
                if (!sdram_busy) begin
                    sdram_wr <= 1;
                    `SLV(sdram_addr) <= addr_r[25:2];
                    `SLV(sdram_burst_wr_len) <= (write_burst_serialized && `SLV_MORE_BEATS)
                                        ? 4'd0 : burst_len[3:0];
                    cmd_issued <= 1;
                    started <= 0;
                end
            end else begin
`ifdef INCLUDE_FASTPATH
                sdram_wr <= cmd_hold;
`else
                sdram_wr <= 1;
`endif
                `SLV(sdram_addr) <= addr_r[25:2];
                `SLV(sdram_burst_wr_len) <= (write_burst_serialized && `SLV_MORE_BEATS)
                                    ? 4'd0 : burst_len[3:0];
                if (early_rel_cmd) begin
                    // EARLY_WRITE_ACK single word: release now; the commit
                    // follows as s_axi_bcommit.
                    cmd_issued <= 0;
                    started <= 0;
                    wr_op_done_seen <= 0;
                    s_axi_bvalid <= 1;
                    s_axi_bresp <= 2'b00;
                    state <= S_IDLE;
                end else if (sdram_accepted) begin
                    started <= 1;
                    // Reset wr_op_done_seen for BOTH paths.
                    // The saw-busy gate alone left S_WR_DON polling
                    // !sdram_busy across unrelated io_sdram activity (scanout
                    // burst_rd, autorefresh, mixer reads), throttling
                    // single-word FB writes to ~8 fps.  word_wr_done is a
                    // 1-cycle pulse from io_sdram tied to ST_WRITE_4→ST_IDLE
                    // for THIS write — robust against back-to-back ops.
                    wr_op_done_seen <= 0;
                    if (`SLV_ONE_BEAT0 || write_burst_serialized)
                        state <= S_WR_DON;   // Single/serialized word: wait for done pulse
                    else begin
                        // Beat 1 went out as the command-time preload
                        // (sdram_preload_*), so the pre-stage slot is
                        // empty: the first pull must take a fresh beat,
                        // never re-serve next_wdata.
                        wready_given <= 1'b0;
                        wr_op_done_seen <= 0;
                        state <= S_WR_BURST;  // Burst: stream data
                    end
                end
            end
        end

        S_WR_BURST: begin
            /* Streaming burst write mirrors the read/cache-fill side:
             * the SDRAM controller owns cadence and raises a one-cycle
             * pull pulse, then this slave selects that exact beat into a
             * stable register for the controller to capture later.  The
             * pre-stage slot lets AXI W handshakes happen before or on
             * the pull without changing the active continuation word. */
            if (own_wr_done) wr_op_done_seen <= 1;
            if (started && (wr_op_done_seen || own_wr_done)) begin
                cmd_issued <= 0;
                started <= 0;
                wready_given <= 0;
                wbuf_active <= 1'b0;
                wr_op_done_seen <= 0;
                s_axi_bvalid <= 1;
                s_axi_bresp <= 2'b00;
                state <= S_IDLE;
            end else if (early_rel_burst) begin
                // EARLY_WRITE_ACK native burst: all beats handed over.
                cmd_issued <= 0;
                started <= 0;
                wready_given <= 0;
                wr_op_done_seen <= 0;
                s_axi_bvalid <= 1;
                s_axi_bresp <= 2'b00;
                state <= S_IDLE;
            end else if (wbuf_active) begin
                /* Buffered writeback: serve io_sdram's continuation pulls
                 * straight from the local FIFO.  Every beat is already
                 * resident, so the pull is answered on the very next edge —
                 * never slower than the wcont streaming path below — and the
                 * AXI W channel is not touched (all beats were consumed in
                 * S_WR_FILL). */
                if (sdram_wr_data_next) begin
                    beat_count <= beat_count + 1;
                    active_next_wdata <= wbuf_head[31:0];
                    active_next_wstrb <= wbuf_head[35:32];
                    wbuf_rptr <= wbuf_rptr + 4'd1;
                end
            end else begin
                /* Select the pulled beat into active_next_* on io_sdram's
                 * pull.  io_sdram captures burst_wr_direct_* a few cycles
                 * later, while next_wdata can already accept a following
                 * AXI beat for longer native bursts. */
                if (sdram_wr_data_next) begin
                    beat_count <= beat_count + 1;
                    if (wready_given) begin
                        active_next_wdata <= next_wdata;
                        active_next_wstrb <= next_wstrb;
                        `SLV(sdram_wdata)  <= next_wdata;
                        `SLV(sdram_wstrb)  <= next_wstrb;
                        if (`W_OFFER) begin
`ifdef INCLUDE_WR_OVERLAP
                            w_last_taken <= s_axi_wlast;
`endif
                            `SLV(next_wdata)   <= s_axi_wdata;
                            `SLV(next_wstrb)   <= s_axi_wstrb;
                            wready_given <= 1'b1;
                            s_axi_wready <= 1'b1;
                        end else begin
                            wready_given <= 1'b0;
                        end
                    end else if (`W_OFFER) begin
`ifdef INCLUDE_WR_OVERLAP
                        w_last_taken <= s_axi_wlast;
`endif
                        active_next_wdata <= s_axi_wdata;
                        active_next_wstrb <= s_axi_wstrb;
                        `SLV(sdram_wdata)  <= s_axi_wdata;
                        `SLV(sdram_wstrb)  <= s_axi_wstrb;
                        s_axi_wready <= 1'b1;
                    end
                    /* else: genuine underrun — no pre-staged beat ready.
                     * sdram_wdata keeps its prior value and io_sdram
                     * would write stale.  Should be unreachable in
                     * practice with 1 beat of buffering versus the
                     * ~3-cycle pull→capture window. */
                end else if (`W_OFFER && !wready_given) begin
`ifdef INCLUDE_WR_OVERLAP
                    w_last_taken <= s_axi_wlast;
`endif
                    /* Pre-stage: capture W beat into next_wdata the cycle it
                     * arrives, decoupled from io_sdram's pull rate. */
                    `SLV(next_wdata)   <= s_axi_wdata;
                    `SLV(next_wstrb)   <= s_axi_wstrb;
                    wready_given <= 1'b1;
                    s_axi_wready <= 1'b1;
                end
            end
        end

        S_WR_DON: begin
            // Wait for single-word write completion (burst_len == 0).
            // Original saw-busy gate observed busy=HIGH then exited on !busy
            // to avoid false-complete in the dispatch→busy gap.  But
            // sdram_busy is shared with scanout burst_rd / autorefresh /
            // burstwr, so it stays HIGH across unrelated ops and the
            // slave starves under load (~8 fps in Duke3D, fbss=FLUSH_W_RSP
            // wedge).  Use sdram_wr_done pulse instead: it fires exactly
            // when io_sdram's ST_WRITE_4→ST_IDLE for THIS write, immune
            // to subsequent contention.
            if (own_wr_done) wr_op_done_seen <= 1;
            if (started && (wr_op_done_seen || own_wr_done)) begin
                cmd_issued <= 0;
                started <= 0;
                wr_op_done_seen <= 0;
                if (write_burst_serialized && `SLV_NOT_AT_END) begin
                    // AXI burst accepted as one transaction, executed as
                    // independent io_sdram word writes.  Hold B until the
                    // final beat commits.
                    beat_count <= beat_count + 8'd1;
                    `SLV(addr_r) <= addr_r + 32'd4;
                    cmd_issued <= 0;
                    started <= 0;
                    wr_op_done_seen <= 0;
                    state <= S_WR_NEXT;
                end else begin
                    s_axi_bvalid <= 1;
                    s_axi_bresp <= 2'b00;
                    state <= S_IDLE;
                end
            end
        end

        S_WR_NATIVE_W0: begin
            // Strict native-2 W receiver.  Set WREADY, then sample only when
            // WREADY was already visible to the master for this clock edge.
            // Beat 0 of a native burst (2-beat or longer wcont stream) must
            // carry WLAST only for a 1-beat burst — which never routes here.
            // An early WLAST means the upstream stream lost a beat: refuse.
            s_axi_wready <= 1'b1;
            if (s_axi_wvalid && s_axi_wready) begin
                if (s_axi_wlast != (burst_len == 8'd0)) begin
                    wlast_err_count <= wlast_err_count + 8'd1;
                    s_axi_wready <= 1'b0;
                    s_axi_bvalid <= 1'b1;
                    s_axi_bresp  <= 2'b10;  // SLVERR
                    state <= S_IDLE;
                end else begin
                    `SLV(sdram_wdata) <= s_axi_wdata;
                    `SLV(sdram_wstrb) <= s_axi_wstrb;
                    state <= S_WR_NATIVE_W1;
                end
            end
        end

        S_WR_NATIVE_W1: begin
            // Capture beat 1 on its own handshake, then issue the native
            // io_sdram burst write with beats 0/1 preloaded.  WREADY must
            // drop on the capturing edge (fall through to the cycle-default
            // 0): leaving it high one more cycle lets a >2-beat master hand
            // over beat 2 while we sit in S_WR_CMD ignoring W — the beat
            // would be silently dropped and the whole burst shifted.  Beat 1
            // carries WLAST exactly when the burst is 2 beats long (longer
            // wcont streams continue in S_WR_BURST); a mismatch means a
            // replayed or lost beat upstream (the +8 genesis): refuse it.
            if (s_axi_wvalid && s_axi_wready) begin
                if (s_axi_wlast != (burst_len == 8'd1)) begin
                    wlast_err_count <= wlast_err_count + 8'd1;
                    state <= S_WR_RESYNC;
                end else begin
`ifdef INCLUDE_WR_OVERLAP
                    w_last_taken <= s_axi_wlast;
`endif
                    `SLV(next_wdata) <= s_axi_wdata;
                    `SLV(next_wstrb) <= s_axi_wstrb;
                    state <= S_WR_CMD;
                end
            end else begin
                s_axi_wready <= 1'b1;
            end
        end

        S_WR_FILL: begin
            // Buffered writeback fill.  Strict W handshake (sample only when
            // the registered WREADY was already visible to the master), one
            // push per accepted beat.  Beat 0 mirrors into sdram_wdata and
            // beat 1 into next_wdata so the issue looks identical to the
            // native preloaded path (sdram_preload_* feeds io_sdram's
            // word_data_next for the 2-beat case).  The W stream may stall
            // here indefinitely — io_sdram has not been started, so scanout
            // and other word ops proceed unimpeded.
            s_axi_wready <= 1'b1;
            if (s_axi_wvalid && s_axi_wready) begin
                /* wbuf write itself happens in the dedicated SDP write
                 * block above (memory-inference structure). */
                if (`SLV_FILLED_P != s_axi_wlast) begin
                    // AW/W desync: the beat count and WLAST disagree, so the
                    // W stream is skewed (a replayed or lost beat upstream).
                    // Committing it would land this line shifted and every
                    // following burst region-wide (mem[a]==correct[a-8], the
                    // field signature).  Refuse the burst: drain to WLAST,
                    // error the B, self-heal at the next AW.  The line's
                    // write is LOST (stale RAM) — a visible, contained
                    // failure instead of silent creeping corruption.
                    wlast_err_count <= wlast_err_count + 8'd1;
                    if (s_axi_wlast) begin
                        // Early WLAST: this was the final available beat.
                        s_axi_wready <= 1'b0;
                        s_axi_bvalid <= 1'b1;
                        s_axi_bresp  <= 2'b10;  // SLVERR
                        state <= S_IDLE;
                    end else begin
                        state <= S_WR_RESYNC;
                    end
                end else begin
                    if (wbuf_wptr == 4'd0) begin
                        `SLV(sdram_wdata) <= s_axi_wdata;
                        `SLV(sdram_wstrb) <= s_axi_wstrb;
                    end
                    if (wbuf_wptr == 4'd1) begin
                        `SLV(next_wdata) <= s_axi_wdata;
                        `SLV(next_wstrb) <= s_axi_wstrb;
                    end
                    wbuf_wptr <= wbuf_wptr + 4'd1;
                    if (`SLV_FILLED) begin
                        // Final beat buffered — issue one native burst.  Beats 0
                        // and 1 ride the command itself (sdram_wdata + preload);
                        // the first continuation pull fetches beat 2.
                        s_axi_wready <= 1'b0;
                        wbuf_rptr <= 4'd2;
                        wbuf_active <= 1'b1;
                        state <= S_WR_CMD;
                    end
                end
            end
        end

        S_WR_RESYNC: begin
            // Drain a desynced W stream to its WLAST beat (strict
            // handshake), then complete the burst with SLVERR.  Nothing is
            // written to SDRAM; the next AW re-establishes alignment.
            if (s_axi_wvalid && s_axi_wready) begin
                if (s_axi_wlast) begin
                    s_axi_bvalid <= 1'b1;
                    s_axi_bresp  <= 2'b10;  // SLVERR
                    wbuf_active <= 1'b0;
                    state <= S_IDLE;
                end else begin
                    s_axi_wready <= 1'b1;
                end
            end else begin
                s_axi_wready <= 1'b1;
            end
        end

        S_WR_NEXT: begin
            // Accept next W beat (single-word / serialized path).  Strict
            // handshake — sample only when the registered WREADY was
            // already visible to the master, and let WREADY fall on the
            // capturing edge via the cycle-default (same discipline as
            // S_WR_NATIVE_W1).  The old wvalid-only sample could consume a
            // beat on an edge the master never saw handshaken, desyncing
            // the W stream by one beat — the genesis shape of the +8 field
            // corruption.  Cross-check WLAST against the serialized beat
            // counter for the same containment as S_WR_FILL.
            if (s_axi_wvalid && s_axi_wready) begin
                if (`SLV_AT_END != s_axi_wlast) begin
                    wlast_err_count <= wlast_err_count + 8'd1;
                    if (s_axi_wlast) begin
                        s_axi_bvalid <= 1'b1;
                        s_axi_bresp  <= 2'b10;  // SLVERR
                        state <= S_IDLE;
                    end else begin
                        state <= S_WR_RESYNC;
                    end
                end else begin
                    `SLV(sdram_wdata) <= s_axi_wdata;
                    `SLV(sdram_wstrb) <= s_axi_wstrb;
                    state <= S_WR_CMD;
                end
            end else begin
                s_axi_wready <= 1'b1;
            end
        end

        default: state <= S_IDLE;

        endcase
    end
end

endmodule
