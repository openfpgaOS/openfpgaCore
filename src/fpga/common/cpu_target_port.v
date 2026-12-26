//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

//
// cpu_target_port — single-target AXI4 port with concurrent read/write sub-FSMs.
//
// Instantiated once per downstream target (SDRAM / LOCAL) by
// cpu_system.v.  (CRAM0 uses the cpu_target_port_per specialization.)
// Owns the AXI4 master interface to
// one slave and independently arbitrates traffic from THREE CPU
// masters:
//
//   - i_axi  : L1 I$ refill bus (read-only, no AW/W/B)
//   - mem_axi: L1 D$ refill + writeback + cbo.* bus (full R/W)
//   - per_axi: uncached LSU IO bus (full R/W)
//
// Design points:
//   - Read and write sub-FSMs are independent.  A read can be in flight
//     to this target while a write is also in flight — BUT the underlying
//     slave is a single FSM that can only service one transaction at a
//     time, so within the port we still hold R/W mutually exclusive.
//   - Read arbitration is 3-way (i / mem / per) with a last-grant round
//     robin so no master can starve.  Write arbitration is 2-way (mem
//     vs per) with the same round-robin tie-break.
//   - When a master's AR/AW does NOT target this port (address decode
//     mismatch), the *_select inputs are low and the sub-FSM ignores
//     that master's request entirely.  The top level OR's contributions
//     from all target ports together, so only one port ever drives a
//     given master's *ready pulse.
//   - W-channel race: do NOT capture a new W beat from the CPU while a
//     previously captured beat is still sitting in the m_wvalid register
//     waiting for m_wready.
//
// rd_active encoding:
//   2'd0 = i   (instruction fetch)
//   2'd1 = mem (D$ cached)
//   2'd2 = per (uncached IO)
//

`default_nettype none

module cpu_target_port (
    input wire clk,
    input wire reset_n,

    // ============================================================
    // Selection signals (combinational from cpu_system top)
    // ============================================================
    // High when the corresponding master's incoming transaction targets
    // this port (address decoded AND global-busy permits).  The sub-FSM
    // gates its accept logic on these.
    input wire i_rd_select,
    input wire mem_rd_select,
    input wire per_rd_select,
    input wire mem_wr_select,
    input wire per_wr_select,

    // ============================================================
    // CPU i_axi master — read-only, 1-bit ID from VexiiRiscv
    // ============================================================
    input  wire        i_arvalid,
    output wire        i_arready_contrib,
    input  wire [31:0] i_araddr,
    input  wire [0:0]  i_arid,
    input  wire [7:0]  i_arlen,

    output wire        i_rvalid_contrib,
    output wire [31:0] i_rdata_contrib,
    output wire [0:0]  i_rid_contrib,
    output wire [1:0]  i_rresp_contrib,
    output wire        i_rlast_contrib,
    input  wire        i_rready,

    // ============================================================
    // CPU mem_axi master (D$ bus) — 2-bit ID
    // ============================================================
    input  wire        mem_arvalid,
    output wire        mem_arready_contrib,
    input  wire [31:0] mem_araddr,
    input  wire [1:0]  mem_arid,
    input  wire [7:0]  mem_arlen,

    output wire        mem_rvalid_contrib,
    output wire [31:0] mem_rdata_contrib,
    output wire [1:0]  mem_rid_contrib,
    output wire [1:0]  mem_rresp_contrib,
    output wire        mem_rlast_contrib,
    input  wire        mem_rready,

    input  wire        mem_awvalid,
    output wire        mem_awready_contrib,
    input  wire [31:0] mem_awaddr,
    input  wire [1:0]  mem_awid,
    input  wire [7:0]  mem_awlen,
    input  wire [1:0]  mem_awburst,

    input  wire        mem_wvalid,
    output wire        mem_wready_contrib,
    input  wire [31:0] mem_wdata,
    input  wire [3:0]  mem_wstrb,
    input  wire        mem_wlast,

    output wire        mem_bvalid_contrib,
    output wire [1:0]  mem_bid_contrib,
    output wire [1:0]  mem_bresp_contrib,
    input  wire        mem_bready,

    // ============================================================
    // CPU p_axi master (uncached LSU/IO) — no AXI ID
    // ============================================================
    input  wire        per_arvalid,
    output wire        per_arready_contrib,
    input  wire [31:0] per_araddr,
    input  wire [7:0]  per_arlen,

    output wire        per_rvalid_contrib,
    output wire [31:0] per_rdata_contrib,
    output wire [1:0]  per_rresp_contrib,
    output wire        per_rlast_contrib,
    input  wire        per_rready,

    input  wire        per_awvalid,
    output wire        per_awready_contrib,
    input  wire [31:0] per_awaddr,
    input  wire [7:0]  per_awlen,
    input  wire [1:0]  per_awburst,

    input  wire        per_wvalid,
    output wire        per_wready_contrib,
    input  wire [31:0] per_wdata,
    input  wire [3:0]  per_wstrb,
    input  wire        per_wlast,

    output wire        per_bvalid_contrib,
    output wire [1:0]  per_bresp_contrib,
    input  wire        per_bready,

    // ============================================================
    // Slave AXI4 master interface (to the downstream target)
    // ============================================================
    output reg         m_arvalid,
    input  wire        m_arready,
    output reg  [31:0] m_araddr,
    output reg  [7:0]  m_arlen,

    input  wire        m_rvalid,
    output wire        m_rready,
    input  wire [31:0] m_rdata,
    input  wire [1:0]  m_rresp,
    input  wire        m_rlast,

    output reg         m_awvalid,
    input  wire        m_awready,
    output reg  [31:0] m_awaddr,
    output reg  [7:0]  m_awlen,
    output reg  [1:0]  m_awburst,

    output reg         m_wvalid,
    input  wire        m_wready,
    output reg  [31:0] m_wdata,
    output reg  [3:0]  m_wstrb,
    output reg         m_wlast,

    input  wire        m_bvalid,
    input  wire [1:0]  m_bresp,

    // ============================================================
    // Global busy outputs — used by cpu_system.v to cross-serialize
    // (master, direction) so responses for a given master return in
    // order even though each target port has its own FSM.
    // ============================================================
    output wire        i_rd_busy,
    output wire        mem_rd_busy,
    output wire        mem_wr_busy,
    output wire        per_rd_busy,
    output wire        per_wr_busy
);

wire reset = ~reset_n;

// ============================================================
// Read sub-FSM — 3-way arbitrated (i / mem / per)
// ============================================================
localparam [1:0] RD_IDLE = 2'd0;
localparam [1:0] RD_AR   = 2'd1;
localparam [1:0] RD_R    = 2'd2;

// rd_active owner encoding
localparam [1:0] OWN_I   = 2'd0;
localparam [1:0] OWN_MEM = 2'd1;
localparam [1:0] OWN_PER = 2'd2;

reg [1:0] rd_state;
reg [1:0] rd_active;          // OWN_I / OWN_MEM / OWN_PER
reg [1:0] rd_active_id;       // mem master's AXI ID (unused otherwise)
reg       rd_active_iid;      // i   master's 1-bit ID
reg [7:0] rd_burst_len;
reg [7:0] rd_burst_count;
reg [1:0] last_grant_rd;      // round-robin: index of last-granted master

// Registered response slots per master (hold-until-ready).
reg        i_rvalid_r;
reg [31:0] i_rdata_r;
reg        i_rid_r;
reg [1:0]  i_rresp_r;
reg        i_rlast_r;
reg        mem_rvalid_r;
reg [31:0] mem_rdata_r;
reg [1:0]  mem_rid_r;
reg [1:0]  mem_rresp_r;
reg        mem_rlast_r;
reg        per_rvalid_r;
reg [31:0] per_rdata_r;
reg [1:0]  per_rresp_r;
reg        per_rlast_r;

// Round-robin grant: starting from (last_grant_rd + 1), scan cyclically
// for the first master whose *_rd_select is high.
// Flattened to simple priority with the last-grant tie-break because
// it's only 3 masters.
wire [2:0] rd_req = { per_rd_select, mem_rd_select, i_rd_select };
wire any_rd = |rd_req;

reg [1:0] rd_next_owner;
always @(*) begin
    rd_next_owner = OWN_I; // default harmless
    case (last_grant_rd)
    OWN_I:   if      (mem_rd_select) rd_next_owner = OWN_MEM;
             else if (per_rd_select) rd_next_owner = OWN_PER;
             else                    rd_next_owner = OWN_I;
    OWN_MEM: if      (per_rd_select) rd_next_owner = OWN_PER;
             else if (i_rd_select)   rd_next_owner = OWN_I;
             else                    rd_next_owner = OWN_MEM;
    OWN_PER: if      (i_rd_select)   rd_next_owner = OWN_I;
             else if (mem_rd_select) rd_next_owner = OWN_MEM;
             else                    rd_next_owner = OWN_PER;
    default: rd_next_owner = OWN_I;
    endcase
end

// Serialization between rd and wr sub-FSMs on this port.  The
// downstream slave is single-FSM so only one direction can be in-
// flight through it at a time.  We intentionally do NOT gate on the
// registered response slots (mem_bvalid_r, i/mem/per_rvalid_r) — a
// pending response is a master-side handshake that doesn't occupy
// the slave, and cpu_system's global_*_busy already prevents a new
// same-master transaction from overwriting a sticky response slot.
wire no_wr_in_flight = (wr_state == WR_IDLE);
wire no_rd_in_flight = (rd_state == RD_IDLE);
wire rd_can_start    = (rd_state == RD_IDLE) && no_wr_in_flight && any_rd;

wire rd_grant_i   = rd_can_start && (rd_next_owner == OWN_I)   && i_rd_select;
wire rd_grant_mem = rd_can_start && (rd_next_owner == OWN_MEM) && mem_rd_select;
wire rd_grant_per = rd_can_start && (rd_next_owner == OWN_PER) && per_rd_select;

wire rd_beat_is_last = (rd_burst_count == rd_burst_len);

// --- Zero-gap pre-grant ----------------------------------------------------
// When the last beat of a burst is accepted in RD_R, a pending next request
// is normally held until the FSM returns to RD_IDLE (1 dead cycle).  If the
// arbiter would grant a new master next cycle anyway, skip that dead cycle
// by asserting m_arvalid directly from the last-beat cycle.  Safe because:
//   - wr_can_start requires (rd_state == RD_IDLE), which is never true
//     during RD_R, so writes can't collide.
//   - Back-pressure chain (port slot → m_rready → slave skid) still
//     protects against overflow when the new burst's first beats arrive
//     before the old last beat drains from the master's registered slot.
wire rd_last_accept    = (rd_state == RD_R) && m_rvalid && m_rready && rd_beat_is_last;
wire rd_pregrant_avail = no_wr_in_flight && any_rd;
wire rd_pregrant_i   = rd_last_accept && rd_pregrant_avail && (rd_next_owner == OWN_I)   && i_rd_select;
wire rd_pregrant_mem = rd_last_accept && rd_pregrant_avail && (rd_next_owner == OWN_MEM) && mem_rd_select;
wire rd_pregrant_per = rd_last_accept && rd_pregrant_avail && (rd_next_owner == OWN_PER) && per_rd_select;

always @(posedge clk or posedge reset) begin
    if (reset) begin
        rd_state       <= RD_IDLE;
        rd_active      <= OWN_I;
        rd_active_id   <= 2'b0;
        rd_active_iid  <= 1'b0;
        rd_burst_len   <= 8'b0;
        rd_burst_count <= 8'b0;
        last_grant_rd  <= OWN_PER;     // so next grant prefers i
        m_arvalid      <= 1'b0;
        m_araddr       <= 32'b0;
        m_arlen        <= 8'b0;
        i_rvalid_r     <= 1'b0;
        i_rdata_r      <= 32'b0;
        i_rid_r        <= 1'b0;
        i_rresp_r      <= 2'b0;
        i_rlast_r      <= 1'b0;
        mem_rvalid_r   <= 1'b0;
        mem_rdata_r    <= 32'b0;
        mem_rid_r      <= 2'b0;
        mem_rresp_r    <= 2'b0;
        mem_rlast_r    <= 1'b0;
        per_rvalid_r   <= 1'b0;
        per_rdata_r    <= 32'b0;
        per_rresp_r    <= 2'b0;
        per_rlast_r    <= 1'b0;
    end else begin
        // Clear registered beats as the master drains them.
        if (i_rready)   i_rvalid_r   <= 1'b0;
        if (mem_rready) mem_rvalid_r <= 1'b0;
        if (per_rready) per_rvalid_r <= 1'b0;

        case (rd_state)
        RD_IDLE: begin
            m_arvalid <= 1'b0;
            if (rd_grant_i) begin
                rd_active      <= OWN_I;
                rd_active_iid  <= i_arid;
                rd_burst_len   <= i_arlen;
                rd_burst_count <= 8'b0;
                m_arvalid      <= 1'b1;
`ifdef INCLUDE_LINE_WRAP
                m_araddr       <= {i_araddr[31:2], 1'b0, i_araddr[28]};
`else
                m_araddr       <= i_araddr;
`endif
                m_arlen        <= i_arlen;
                last_grant_rd  <= OWN_I;
                rd_state       <= RD_AR;
            end else if (rd_grant_mem) begin
                rd_active      <= OWN_MEM;
                rd_active_id   <= mem_arid;
                rd_burst_len   <= mem_arlen;
                rd_burst_count <= 8'b0;
                m_arvalid      <= 1'b1;
`ifdef INCLUDE_LINE_WRAP
                // D$ line fill: any start word, wraps in the 16-word line. Bit 0 marks it for axi_sdram_slave.
                m_araddr       <= {mem_araddr[31:2], 2'b01};
`else
                m_araddr       <= mem_araddr;
`endif
                m_arlen        <= mem_arlen;
                last_grant_rd  <= OWN_MEM;
                rd_state       <= RD_AR;
            end else if (rd_grant_per) begin
                rd_active      <= OWN_PER;
                rd_burst_len   <= per_arlen;
                rd_burst_count <= 8'b0;
                m_arvalid      <= 1'b1;
                m_araddr       <= per_araddr;
                m_arlen        <= per_arlen;
                last_grant_rd  <= OWN_PER;
                rd_state       <= RD_AR;
            end
        end

        RD_AR: begin
            if (m_arready) begin
                m_arvalid <= 1'b0;
                rd_state  <= RD_R;
            end
        end

        RD_R: begin
            // Only accept a beat when the owning master's registered slot
            // is empty (or emptying via its own rready this cycle — the
            // m_rready combinational drives accordingly).
            if (m_rvalid && m_rready) begin
                case (rd_active)
                OWN_I: begin
                    i_rvalid_r <= 1'b1;
                    i_rdata_r  <= m_rdata;
                    i_rid_r    <= rd_active_iid;
                    i_rresp_r  <= m_rresp;
                    i_rlast_r  <= rd_beat_is_last;
                end
                OWN_MEM: begin
                    mem_rvalid_r <= 1'b1;
                    mem_rdata_r  <= m_rdata;
                    mem_rid_r    <= rd_active_id;
                    mem_rresp_r  <= m_rresp;
                    mem_rlast_r  <= rd_beat_is_last;
                end
                default: begin
                    per_rvalid_r <= 1'b1;
                    per_rdata_r  <= m_rdata;
                    per_rresp_r  <= m_rresp;
                    per_rlast_r  <= rd_beat_is_last;
                end
                endcase
                rd_burst_count <= rd_burst_count + 8'd1;
                if (rd_beat_is_last) begin
                    // Pre-grant path: skip the RD_IDLE dead cycle when a
                    // next owner is already requesting.  Last assignment
                    // wins for rd_burst_count / rd_burst_len — the new
                    // burst's values below override the increment above.
                    if (rd_pregrant_i) begin
                        rd_active      <= OWN_I;
                        rd_active_iid  <= i_arid;
                        rd_burst_len   <= i_arlen;
                        rd_burst_count <= 8'b0;
                        m_arvalid      <= 1'b1;
`ifdef INCLUDE_LINE_WRAP
                        m_araddr       <= {i_araddr[31:2], 1'b0, i_araddr[28]};
`else
                        m_araddr       <= i_araddr;
`endif
                        m_arlen        <= i_arlen;
                        last_grant_rd  <= OWN_I;
                        rd_state       <= RD_AR;
                    end else if (rd_pregrant_mem) begin
                        rd_active      <= OWN_MEM;
                        rd_active_id   <= mem_arid;
                        rd_burst_len   <= mem_arlen;
                        rd_burst_count <= 8'b0;
                        m_arvalid      <= 1'b1;
`ifdef INCLUDE_LINE_WRAP
                        // D$ line fill: any start word, wraps in the 16-word line. Bit 0 marks it for axi_sdram_slave.
                        m_araddr       <= {mem_araddr[31:2], 2'b01};
`else
                        m_araddr       <= mem_araddr;
`endif
                        m_arlen        <= mem_arlen;
                        last_grant_rd  <= OWN_MEM;
                        rd_state       <= RD_AR;
                    end else if (rd_pregrant_per) begin
                        rd_active      <= OWN_PER;
                        rd_burst_len   <= per_arlen;
                        rd_burst_count <= 8'b0;
                        m_arvalid      <= 1'b1;
                        m_araddr       <= per_araddr;
                        m_arlen        <= per_arlen;
                        last_grant_rd  <= OWN_PER;
                        rd_state       <= RD_AR;
                    end else begin
                        rd_state <= RD_IDLE;
                    end
                end
            end
        end

        default: rd_state <= RD_IDLE;
        endcase
    end
end

// Single-cycle arready pulses — combinational from grant.  Also fires on
// the zero-gap pre-grant path so the granted master sees its AR consumed.
wire rd_i_arready_pulse   = rd_grant_i   || rd_pregrant_i;
wire rd_mem_arready_pulse = rd_grant_mem || rd_pregrant_mem;
wire rd_per_arready_pulse = rd_grant_per || rd_pregrant_per;

// ============================================================
// Write sub-FSM — 2-way (mem / per); i_axi never writes.
// ============================================================
localparam [1:0] WR_IDLE = 2'd0;
localparam [1:0] WR_AW   = 2'd1;
localparam [1:0] WR_W    = 2'd2;
localparam [1:0] WR_B    = 2'd3;

reg [1:0] wr_state;
reg       wr_active_is_mem;
reg [1:0] wr_active_id;
reg [7:0] wr_burst_len;
reg [7:0] wr_burst_count;
reg       last_grant_wr_mem;

wire wr_can_start = (wr_state == WR_IDLE) && no_rd_in_flight;
wire wr_grant_mem = wr_can_start && mem_wr_select &&
                    (!per_wr_select || !last_grant_wr_mem);
wire wr_grant_per = wr_can_start && per_wr_select && !wr_grant_mem;

wire wr_mem_awready_pulse = wr_grant_mem;
wire wr_per_awready_pulse = wr_grant_per;

reg wr_mem_wready_pulse;
reg wr_per_wready_pulse;

// Full-rate W for mem bursts (D$ evictions).  The pulse protocol above
// paces the master at 1 beat / 2 cycles (capture -> registered-ready
// handshake -> next beat); a 16-beat eviction spent ~32 cycles just
// handing beats over.  For the mem path in WR_W we instead hold a
// REGISTERED level ready (wr_mem_wready_level) backed by a 2-slot
// elastic buffer (the m_w* output slot + the skid below), so the master
// streams 1 beat/cycle while downstream drains at its own pace.  The
// ready stays registered — no combinational valid->ready path is added
// to the CPU-side cone.  The periph path and the WR_IDLE single-beat
// bundle keep the pulse protocol unchanged.
reg        wr_mem_wready_level;
reg        wr_w_skid_valid;
reg [31:0] wr_w_skid_data;
reg [3:0]  wr_w_skid_strb;
reg        wr_w_skid_last;
reg        wr_w_captured_last;   // consumed the master's WLAST beat

reg       mem_bvalid_r;
reg [1:0] mem_bid_r;
reg [1:0] mem_bresp_r;
reg       per_bvalid_r;
reg [1:0] per_bresp_r;

wire wr_beat_is_last = (wr_burst_count == wr_burst_len);

// Elastic-buffer bookkeeping for the mem full-rate W path (WR_W only).
wire       wr_w_hs      = wr_mem_wready_level && mem_wvalid;   // beat consumed from master this cycle
wire       wr_w_accept  = m_wvalid && m_wready;                // beat accepted downstream this cycle
wire [1:0] wr_w_occ     = {1'b0, m_wvalid} + {1'b0, wr_w_skid_valid};
wire [1:0] wr_w_occ_nxt = wr_w_occ + (wr_w_hs ? 2'd1 : 2'd0) - (wr_w_accept ? 2'd1 : 2'd0);
wire       wr_w_capt_last_nxt = wr_w_captured_last || (wr_w_hs && mem_wlast);

always @(posedge clk or posedge reset) begin
    if (reset) begin
        wr_state           <= WR_IDLE;
        wr_active_is_mem   <= 1'b0;
        wr_active_id       <= 2'b0;
        wr_burst_len       <= 8'b0;
        wr_burst_count     <= 8'b0;
        last_grant_wr_mem  <= 1'b0;
        m_awvalid          <= 1'b0;
        m_awaddr           <= 32'b0;
        m_awlen            <= 8'b0;
        m_awburst          <= 2'b01;
        m_wvalid           <= 1'b0;
        m_wdata            <= 32'b0;
        m_wstrb            <= 4'b0;
        m_wlast            <= 1'b0;
        wr_mem_wready_pulse <= 1'b0;
        wr_per_wready_pulse <= 1'b0;
        wr_mem_wready_level <= 1'b0;
        wr_w_skid_valid     <= 1'b0;
        wr_w_skid_data      <= 32'b0;
        wr_w_skid_strb      <= 4'b0;
        wr_w_skid_last      <= 1'b0;
        wr_w_captured_last  <= 1'b0;
        mem_bvalid_r <= 1'b0;
        mem_bid_r    <= 2'b0;
        mem_bresp_r  <= 2'b0;
        per_bvalid_r <= 1'b0;
        per_bresp_r  <= 2'b0;
    end else begin
        wr_mem_wready_pulse <= 1'b0;
        wr_per_wready_pulse <= 1'b0;
        if (mem_bready) mem_bvalid_r <= 1'b0;
        if (per_bready) per_bvalid_r <= 1'b0;
        // AW and W are independent channels. A slave may accept W first,
        // so AW must keep progressing after the W FSM leaves WR_AW.
        if (m_awvalid && m_awready) m_awvalid <= 1'b0;

        case (wr_state)
        // WR_IDLE bundles W into the same cycle as AW when the master
        // already has wvalid up — for single-beat MMIO writes (the
        // common case for the mixer's per-note register writes)
        // this skips the WR_AW intermediate state, saving 1 cycle per
        // write at the master-side handshake.  WR_AW handles the
        // unbundled case (W arrives later) by dropping awready and
        // falling through to WR_W to pull W normally.
        WR_IDLE: begin
            m_awvalid <= 1'b0;
            m_wvalid  <= 1'b0;
            if (wr_grant_mem) begin
                wr_active_is_mem  <= 1'b1;
                wr_active_id      <= mem_awid;
                wr_burst_len      <= mem_awlen;
                wr_burst_count    <= 8'b0;
                m_awvalid         <= 1'b1;
                m_awaddr          <= mem_awaddr;
                m_awlen           <= mem_awlen;
                m_awburst         <= mem_awburst;
                last_grant_wr_mem <= 1'b1;
                wr_state          <= WR_AW;
                wr_w_captured_last <= 1'b0;
                wr_w_skid_valid    <= 1'b0;
                if (mem_wvalid) begin
                    m_wvalid <= 1'b1;
                    m_wdata  <= mem_wdata;
                    m_wstrb  <= mem_wstrb;
                    m_wlast  <= mem_wlast;
                    wr_mem_wready_pulse <= 1'b1;
                    wr_w_captured_last <= mem_wlast;
                end
            end else if (wr_grant_per) begin
                wr_active_is_mem  <= 1'b0;
                wr_active_id      <= 2'b0;
                wr_burst_len      <= per_awlen;
                wr_burst_count    <= 8'b0;
                m_awvalid         <= 1'b1;
                m_awaddr          <= per_awaddr;
                m_awlen           <= per_awlen;
                m_awburst         <= per_awburst;
                last_grant_wr_mem <= 1'b0;
                wr_state          <= WR_AW;
                if (per_wvalid) begin
                    m_wvalid <= 1'b1;
                    m_wdata  <= per_wdata;
                    m_wstrb  <= per_wstrb;
                    m_wlast  <= per_wlast;
                    wr_per_wready_pulse <= 1'b1;
                end
            end
        end

        // WR_AW dual-purpose: handles AW handshake AND (when bundled
        // from WR_IDLE) the W handshake too.  If m_awready+m_wready
        // both fire here, advance to WR_B directly.
        WR_AW: begin
            if (m_wready && m_wvalid) begin
                m_wvalid <= 1'b0;
                wr_burst_count <= wr_burst_count + 8'd1;
                if (wr_beat_is_last) begin
                    // B cannot arrive until both AW and the final W have
                    // been accepted. Keep a pending AWVALID while waiting.
                    wr_state <= WR_B;
                end else begin
                    wr_state <= WR_W;
                    // mem bursts stream full-rate in WR_W (both slots
                    // free after this accept; more beats to capture).
                    wr_mem_wready_level <= wr_active_is_mem && !wr_w_captured_last;
                end
            end else if (m_awready && !m_wvalid) begin
                wr_state <= WR_W;
                wr_mem_wready_level <= wr_active_is_mem && !wr_w_captured_last;
            end
        end

        WR_W: begin
            if (wr_active_is_mem) begin
                // Full-rate elastic capture: the level ready consumed a
                // master beat this cycle iff wr_w_hs.  Route it into the
                // output slot when that slot is free (or freed by this
                // cycle's downstream accept and the skid is empty);
                // otherwise park it in the skid.  On a downstream accept
                // with a parked beat, promote the skid in the same cycle
                // — the W stream never inserts a dead cycle.
                if (wr_w_accept) begin
                    if (wr_w_skid_valid) begin
                        m_wdata  <= wr_w_skid_data;
                        m_wstrb  <= wr_w_skid_strb;
                        m_wlast  <= wr_w_skid_last;
                        // m_wvalid stays 1
                        if (wr_w_hs) begin
                            wr_w_skid_data  <= mem_wdata;
                            wr_w_skid_strb  <= mem_wstrb;
                            wr_w_skid_last  <= mem_wlast;
                            // skid_valid stays 1
                        end else begin
                            wr_w_skid_valid <= 1'b0;
                        end
                    end else if (wr_w_hs) begin
                        m_wdata  <= mem_wdata;
                        m_wstrb  <= mem_wstrb;
                        m_wlast  <= mem_wlast;
                        // m_wvalid stays 1 (straight-through reload)
                    end else begin
                        m_wvalid <= 1'b0;
                    end
                end else if (wr_w_hs) begin
                    if (!m_wvalid) begin
                        m_wvalid <= 1'b1;
                        m_wdata  <= mem_wdata;
                        m_wstrb  <= mem_wstrb;
                        m_wlast  <= mem_wlast;
                    end else begin
                        wr_w_skid_valid <= 1'b1;
                        wr_w_skid_data  <= mem_wdata;
                        wr_w_skid_strb  <= mem_wstrb;
                        wr_w_skid_last  <= mem_wlast;
                    end
                end
                wr_w_captured_last <= wr_w_capt_last_nxt;
                // Keep the level ready up while beats remain and the
                // buffer can absorb one more (registered; never a
                // combinational valid->ready path).
                wr_mem_wready_level <= !wr_w_capt_last_nxt
                                    && (wr_w_occ_nxt < 2'd2)
                                    && !(wr_w_accept && wr_beat_is_last);
            end else begin
                if (per_wvalid && !wr_per_wready_pulse && !m_wvalid) begin
                    wr_per_wready_pulse <= 1'b1;
                    m_wvalid <= 1'b1;
                    m_wdata  <= per_wdata;
                    m_wstrb  <= per_wstrb;
                    m_wlast  <= per_wlast;
                end
            end

            if (m_wready && m_wvalid) begin
                if (!(wr_active_is_mem && (wr_w_skid_valid || wr_w_hs)))
                    m_wvalid <= 1'b0;
                wr_burst_count <= wr_burst_count + 8'd1;
                if (wr_beat_is_last) begin
                    wr_state <= WR_B;
                    wr_mem_wready_level <= 1'b0;
                end
            end
        end

        WR_B: begin
            if (m_bvalid) begin
                if (wr_active_is_mem) begin
                    mem_bvalid_r <= 1'b1;
                    mem_bid_r    <= wr_active_id;
                    mem_bresp_r  <= m_bresp;
                end else begin
                    per_bvalid_r <= 1'b1;
                    per_bresp_r  <= m_bresp;
                end
                wr_state <= WR_IDLE;
            end
        end

        default: wr_state <= WR_IDLE;
        endcase
    end
end

// ============================================================
// Master-facing contribution outputs (OR'd at top level)
// ============================================================
assign i_arready_contrib   = rd_i_arready_pulse;
assign mem_arready_contrib = rd_mem_arready_pulse;
assign per_arready_contrib = rd_per_arready_pulse;
assign mem_awready_contrib = wr_mem_awready_pulse;
assign per_awready_contrib = wr_per_awready_pulse;
assign mem_wready_contrib  = wr_mem_wready_pulse || wr_mem_wready_level;
assign per_wready_contrib  = wr_per_wready_pulse;

// Read responses (sticky until master's *_rready is asserted)
assign i_rvalid_contrib   = i_rvalid_r;
assign i_rdata_contrib    = i_rvalid_r ? i_rdata_r : 32'b0;
assign i_rid_contrib      = i_rvalid_r ? i_rid_r   : 1'b0;
assign i_rresp_contrib    = i_rvalid_r ? i_rresp_r : 2'b0;
assign i_rlast_contrib    = i_rvalid_r ? i_rlast_r : 1'b0;

assign mem_rvalid_contrib = mem_rvalid_r;
assign mem_rdata_contrib  = mem_rvalid_r ? mem_rdata_r : 32'b0;
assign mem_rid_contrib    = mem_rvalid_r ? mem_rid_r   : 2'b0;
assign mem_rresp_contrib  = mem_rvalid_r ? mem_rresp_r : 2'b0;
assign mem_rlast_contrib  = mem_rvalid_r ? mem_rlast_r : 1'b0;

assign per_rvalid_contrib = per_rvalid_r;
assign per_rdata_contrib  = per_rvalid_r ? per_rdata_r : 32'b0;
assign per_rresp_contrib  = per_rvalid_r ? per_rresp_r : 2'b0;
assign per_rlast_contrib  = per_rvalid_r ? per_rlast_r : 1'b0;

// Write responses (sticky until master's *_bready)
assign mem_bvalid_contrib = mem_bvalid_r;
assign mem_bid_contrib    = mem_bvalid_r ? mem_bid_r   : 2'b0;
assign mem_bresp_contrib  = mem_bvalid_r ? mem_bresp_r : 2'b0;

assign per_bvalid_contrib = per_bvalid_r;
assign per_bresp_contrib  = per_bvalid_r ? per_bresp_r : 2'b0;

// ============================================================
// Slave-side R-channel back-pressure
// ============================================================
// Hold m_rready low when the owning master's registered slot is full
// and won't be drained this cycle — the slave keeps m_rvalid high until
// we catch up, no beat is lost.
assign m_rready = (rd_state == RD_R)
                  ? ((rd_active == OWN_I)
                        ? (!i_rvalid_r   || i_rready)
                        : (rd_active == OWN_MEM)
                              ? (!mem_rvalid_r || mem_rready)
                              : (!per_rvalid_r || per_rready))
                  : 1'b1;

// ============================================================
// Global busy outputs (per master, per direction)
// ============================================================
assign i_rd_busy   = ((rd_state != RD_IDLE) && (rd_active == OWN_I))   || i_rvalid_r;
assign mem_rd_busy = ((rd_state != RD_IDLE) && (rd_active == OWN_MEM)) || mem_rvalid_r;
assign per_rd_busy = ((rd_state != RD_IDLE) && (rd_active == OWN_PER)) || per_rvalid_r;
assign mem_wr_busy = ((wr_state != WR_IDLE) &&  wr_active_is_mem) || mem_bvalid_r;
assign per_wr_busy = ((wr_state != WR_IDLE) && !wr_active_is_mem) || per_bvalid_r;

endmodule

`ifdef INCLUDE_CPU_PORT2
//
// cpu_sdram_port: the CPU's SDRAM port for the overlapped SDRAM path.
//  - Two reads may be on their way.  The slave answers in order, so a two-entry
//    owner queue routes the beats, straight into the master's register slice.
//  - A write burst is collected completely, also while reads stream, before its
//    address is offered.  Its data is then continuous (the arbiter raises
//    s_wcont for it) and the slave needs no buffer of its own for it.
//  - The master gets its response when the slave has taken the address: arbiter,
//    slave and io_sdram work strictly in order, so whatever is granted later
//    sees the write.  The D$ holds back accesses to that line until then.
//  - An uncached read waits until no write is held here.
//
module cpu_sdram_port (
    input wire clk,
    input wire reset_n,

    // ============================================================
    // Selection signals (combinational from cpu_system top)
    // ============================================================
    // High when the corresponding master's incoming transaction targets
    // this port (address decoded AND global-busy permits).  The sub-FSM
    // gates its accept logic on these.
    input wire i_rd_select,
    input wire mem_rd_select,
    input wire per_rd_select,
    input wire mem_wr_select,
    input wire per_wr_select,

    // ============================================================
    // CPU i_axi master — read-only, 1-bit ID from VexiiRiscv
    // ============================================================
    input  wire        i_arvalid,
    output wire        i_arready_contrib,
    input  wire [31:0] i_araddr,
    input  wire [0:0]  i_arid,
    input  wire [7:0]  i_arlen,

    output wire        i_rvalid_contrib,
    output wire [31:0] i_rdata_contrib,
    output wire [0:0]  i_rid_contrib,
    output wire [1:0]  i_rresp_contrib,
    output wire        i_rlast_contrib,
    input  wire        i_rready,

    // ============================================================
    // CPU mem_axi master (D$ bus) — 2-bit ID
    // ============================================================
    input  wire        mem_arvalid,
    output wire        mem_arready_contrib,
    input  wire [31:0] mem_araddr,
    input  wire [1:0]  mem_arid,
    input  wire [7:0]  mem_arlen,

    output wire        mem_rvalid_contrib,
    output wire [31:0] mem_rdata_contrib,
    output wire [1:0]  mem_rid_contrib,
    output wire [1:0]  mem_rresp_contrib,
    output wire        mem_rlast_contrib,
    input  wire        mem_rready,

    input  wire        mem_awvalid,
    output wire        mem_awready_contrib,
    input  wire [31:0] mem_awaddr,
    input  wire [1:0]  mem_awid,
    input  wire [7:0]  mem_awlen,
    input  wire [1:0]  mem_awburst,

    input  wire        mem_wvalid,
    output wire        mem_wready_contrib,
    input  wire [31:0] mem_wdata,
    input  wire [3:0]  mem_wstrb,
    input  wire        mem_wlast,

    output wire        mem_bvalid_contrib,
    output wire [1:0]  mem_bid_contrib,
    output wire [1:0]  mem_bresp_contrib,
    input  wire        mem_bready,

    // ============================================================
    // CPU p_axi master (uncached LSU/IO) — no AXI ID
    // ============================================================
    input  wire        per_arvalid,
    output wire        per_arready_contrib,
    input  wire [31:0] per_araddr,
    input  wire [7:0]  per_arlen,

    output wire        per_rvalid_contrib,
    output wire [31:0] per_rdata_contrib,
    output wire [1:0]  per_rresp_contrib,
    output wire        per_rlast_contrib,
    input  wire        per_rready,

    input  wire        per_awvalid,
    output wire        per_awready_contrib,
    input  wire [31:0] per_awaddr,
    input  wire [7:0]  per_awlen,
    input  wire [1:0]  per_awburst,

    input  wire        per_wvalid,
    output wire        per_wready_contrib,
    input  wire [31:0] per_wdata,
    input  wire [3:0]  per_wstrb,
    input  wire        per_wlast,

    output wire        per_bvalid_contrib,
    output wire [1:0]  per_bresp_contrib,
    input  wire        per_bready,

    // ============================================================
    // Slave AXI4 master interface (to the downstream target)
    // ============================================================
    output reg         m_arvalid,
    input  wire        m_arready,
    output reg  [31:0] m_araddr,
    output reg  [7:0]  m_arlen,

    input  wire        m_rvalid,
    output wire        m_rready,
    input  wire [31:0] m_rdata,
    input  wire [1:0]  m_rresp,
    input  wire        m_rlast,

    output wire        m_awvalid,
    input  wire        m_awready,
    output reg  [31:0] m_awaddr,
    output reg  [7:0]  m_awlen,
    output reg  [1:0]  m_awburst,

    output wire        m_wvalid,
    input  wire        m_wready,
    output wire [31:0] m_wdata,
    output wire [3:0]  m_wstrb,
    output wire        m_wlast,

    input  wire        m_bvalid,
    input  wire [1:0]  m_bresp,

    // ============================================================
    // Global busy outputs — used by cpu_system.v to cross-serialize
    // (master, direction) so responses for a given master return in
    // order even though each target port has its own FSM.
    // ============================================================
    output wire        i_rd_busy,
    output wire        mem_rd_busy,
    output wire        mem_wr_busy,
    output wire        per_rd_busy,
    output wire        per_wr_busy
);

wire reset = ~reset_n;
localparam [1:0] OWN_I = 2'd0, OWN_MEM = 2'd1, OWN_PER = 2'd2;

// ------------------------------------------------------------ reads
reg  [1:0] last_grant_rd;
reg  [1:0] rq_n;                    // reads offered and not finished (0..2)
reg  [1:0] own_h, own_t;            // owner of the oldest and of the newest read
reg  [1:0] id_h, id_t;
reg        iid_h, iid_t;
wire       wr_held;                 // a write is here that the slave has not taken yet
wire       per_rd_ok = per_rd_select && !wr_held;
wire       any_rd    = i_rd_select || mem_rd_select || per_rd_ok;
reg  [1:0] rd_owner;
always @(*) begin
    case (last_grant_rd)
    OWN_I:   rd_owner = mem_rd_select ? OWN_MEM : per_rd_ok     ? OWN_PER : OWN_I;
    OWN_MEM: rd_owner = per_rd_ok     ? OWN_PER : i_rd_select   ? OWN_I   : OWN_MEM;
    default: rd_owner = i_rd_select   ? OWN_I   : mem_rd_select ? OWN_MEM : OWN_PER;
    endcase
end
wire rd_take = !m_arvalid && !rq_n[1] && any_rd;
wire q1 = (rq_n != 2'd0), q2 = rq_n[1];
wire rd_end  = q1 && m_rvalid && m_rready && m_rlast;
always @(posedge clk or posedge reset) begin
    if (reset) begin
        last_grant_rd <= OWN_PER; rq_n <= 2'd0; own_h <= OWN_I; own_t <= OWN_I; id_h <= 2'd0; id_t <= 2'd0; iid_h <= 1'b0; iid_t <= 1'b0;
        m_arvalid <= 1'b0; m_araddr <= 32'd0; m_arlen <= 8'd0;
    end else begin
        if (m_arready) m_arvalid <= 1'b0;
        if (rd_take) begin
            m_arvalid <= 1'b1; last_grant_rd <= rd_owner;
            own_t <= rd_owner; id_t <= mem_arid; iid_t <= i_arid[0];
        end
        if (!m_arvalid) begin
            m_arlen  <= (rd_owner == OWN_I) ? i_arlen : (rd_owner == OWN_MEM) ? mem_arlen : per_arlen;
`ifdef INCLUDE_LINE_WRAP
            m_araddr <= (rd_owner == OWN_I) ? {i_araddr[31:2], 1'b0, i_araddr[28]} : (rd_owner == OWN_MEM) ? {mem_araddr[31:2], 2'b01} : per_araddr;
`else
            m_araddr <= (rd_owner == OWN_I) ? i_araddr : (rd_owner == OWN_MEM) ? mem_araddr : per_araddr;
`endif
        end
        if (rd_take && (rq_n == (rd_end ? 2'd1 : 2'd0))) begin
            own_h <= rd_owner; id_h <= mem_arid; iid_h <= i_arid[0];
        end else if (rd_end) begin
            own_h <= own_t; id_h <= id_t; iid_h <= iid_t;
        end
        rq_n <= rq_n + (rd_take ? 2'd1 : 2'd0) - (rd_end ? 2'd1 : 2'd0);
    end
end
assign i_arready_contrib   = rd_take && (rd_owner == OWN_I);
assign mem_arready_contrib = rd_take && (rd_owner == OWN_MEM);
assign per_arready_contrib = rd_take && (rd_owner == OWN_PER);

assign i_rvalid_contrib    = m_rvalid && q1 && (own_h == OWN_I);
assign mem_rvalid_contrib  = m_rvalid && q1 && (own_h == OWN_MEM);
assign per_rvalid_contrib  = m_rvalid && q1 && (own_h == OWN_PER);
assign i_rdata_contrib     = i_rvalid_contrib   ? m_rdata : 32'd0;
assign mem_rdata_contrib   = mem_rvalid_contrib ? m_rdata : 32'd0;
assign per_rdata_contrib   = per_rvalid_contrib ? m_rdata : 32'd0;
assign i_rid_contrib       = i_rvalid_contrib   ? iid_h   : 1'b0;
assign mem_rid_contrib     = mem_rvalid_contrib ? id_h    : 2'd0;
assign i_rresp_contrib     = i_rvalid_contrib   ? m_rresp : 2'd0;
assign mem_rresp_contrib   = mem_rvalid_contrib ? m_rresp : 2'd0;
assign per_rresp_contrib   = per_rvalid_contrib ? m_rresp : 2'd0;
assign i_rlast_contrib     = i_rvalid_contrib   && m_rlast;
assign mem_rlast_contrib   = mem_rvalid_contrib && m_rlast;
assign per_rlast_contrib   = per_rvalid_contrib && m_rlast;
// Data nobody waits for (the CPU was reset while its read was on the way) is dropped.
assign m_rready = !q1 || ((own_h == OWN_I) ? i_rready : (own_h == OWN_MEM) ? mem_rready : per_rready);

// ------------------------------------------------------------ writes
// The CPU's reset does not clear this side.  The path behind it runs on through
// a Reset Enter from the host: a complete burst still goes out, so the slave is
// never left waiting for the rest of one.  Only a burst that is still being
// collected is dropped, and answers to the CPU are.
reg  [1:0] por_n = 2'b00;
always @(posedge clk) por_n <= {por_n[0], 1'b1};
wire       wr_reset = !por_n[1];
wire       wr_drop;
reg        wr_fill;                 // collecting a burst
reg        wr_full;                 // burst complete, address not taken yet
reg        wr_busy;                 // the slave has the address, its response is to come
reg        wr_is_mem, last_wr_mem;
reg  [1:0] wr_id;
reg        mem_bvalid_r, per_bvalid_r;
reg  [1:0] mem_bid_r;
wire       wq_empty;
wire       wr_can       = !wr_fill && !wr_full && wq_empty;
wire       wr_grant_mem = wr_can && mem_wr_select && (!per_wr_select || !last_wr_mem);
wire       wr_grant_per = wr_can && per_wr_select && !wr_grant_mem;
wire       w_mem = wr_grant_mem || (wr_fill &&  wr_is_mem);
`ifdef INCLUDE_SHORT_PATHS2
wire       w_per = wr_fill && !wr_is_mem;   // from the cycle after the grant on
`else
wire       w_per = wr_grant_per || (wr_fill && !wr_is_mem);
`endif
wire       w_push = (w_mem && mem_wvalid) || (w_per && per_wvalid);
wire       w_push_last = w_mem ? mem_wlast : per_wlast;
wire       w_pop  = m_wvalid && m_wready;
wire       aw_done = m_awvalid && m_awready;
`ifdef INCLUDE_WR_TRIM
// A line that the CPU filled by stores alone has bytes that are not valid (no strobes). Groups of 4 beats without a strobe in front of the
// first one with a strobe are dropped while the rest of the line still comes in, groups behind the last one are cleared from the buffer.
// A line without any strobe keeps its last group, so there is always a write.
reg  [3:0] t_ix;                    // beat of the line
reg        t_any;                   // a strobe in this group so far
reg        t_lead;                  // no strobe in the line so far
reg  [1:0] t_empty;                 // empty groups since the last one with a strobe
reg  [2:0] t_drop;                  // beats still to drop from the front
reg        t_tail;                  // beats behind the last group are in the buffer
reg  [3:0] t_cnt;                   // beats sent
wire       t_now   = t_any || (mem_wstrb != 4'd0);
wire       t_end   = w_push && w_mem && (t_ix[1:0] == 2'd3);
wire       t_front = t_end && !t_now && t_lead && !w_push_last;
wire       t_back  = t_end && !t_now && !t_lead && w_push_last;
wire       w_last  = (t_cnt == m_awlen[3:0]);
wire       w_clr   = w_pop && w_last && t_tail;
wire       w_last_unused;
assign     m_wlast = w_last;
always @(posedge clk or posedge wr_reset) begin
    if (wr_reset) begin
        t_ix <= 4'd0; t_any <= 1'b0; t_lead <= 1'b1; t_empty <= 2'd0; t_drop <= 3'd0; t_tail <= 1'b0; t_cnt <= 4'd0;
    end else begin
        if (w_push) begin
            t_ix  <= w_push_last ? 4'd0 : t_ix + 4'd1;
            t_any <= w_mem && t_now && !t_end;
            if (w_push_last) begin t_lead <= 1'b1; t_empty <= 2'd0; end
            else if (t_end) begin
                if (t_now) begin t_lead <= 1'b0; t_empty <= 2'd0; end
                else if (!t_lead) t_empty <= t_empty + 2'd1;
            end
        end
        if (t_front) t_drop <= 3'd4;
        else if (t_drop != 3'd0) t_drop <= t_drop - 3'd1;
        if (t_back) t_tail <= 1'b1;
        else if (w_clr) t_tail <= 1'b0;
        if (wr_grant_mem || wr_grant_per) t_cnt <= 4'd0;
        else if (w_pop) t_cnt <= t_cnt + 4'd1;
        if (wr_drop) begin t_ix <= 4'd0; t_any <= 1'b0; t_lead <= 1'b1; t_empty <= 2'd0; t_drop <= 3'd0; t_tail <= 1'b0; end
    end
end
`ifdef VERILATOR
always @(posedge clk) if (!wr_reset) begin
    if (w_mem && wr_grant_mem && (mem_awlen != 8'd15 || mem_awaddr[5:0] != 6'd0)) $fatal(1, "MISMATCH write trim: not a line");
    if (wr_full && t_drop != 0) $fatal(1, "MISMATCH write trim: beats left to drop");
    if (w_pop && t_drop != 0) $fatal(1, "MISMATCH write trim: two pops");
    if (w_pop && !t_tail && w_last != w_last_unused) $fatal(1, "MISMATCH write trim: last beat");
end
`endif
`endif
assign wr_held = wr_fill || wr_full;
sync_fifo #(.WIDTH(37), .DEPTH(16), .ADDR_WIDTH(4), .RAMSTYLE("MLAB, no_rw_check")) wq (
`ifdef INCLUDE_WR_TRIM
    .clk(clk), .reset(wr_reset), .clear(wr_drop || w_clr),
`else
    .clk(clk), .reset(wr_reset), .clear(wr_drop),
`endif
    .push(w_push), .din(w_mem ? {mem_wlast, mem_wstrb, mem_wdata} : {per_wlast, per_wstrb, per_wdata}),
`ifdef INCLUDE_WR_TRIM
    .pop(w_pop || t_drop != 3'd0), .dout({w_last_unused, m_wstrb, m_wdata}), .empty(wq_empty), .full(), .count()
`else
    .pop(w_pop), .dout({m_wlast, m_wstrb, m_wdata}), .empty(wq_empty), .full(), .count()
`endif
);
assign wr_drop = reset && wr_fill;
always @(posedge clk or posedge wr_reset) begin
    if (wr_reset) begin
        wr_fill <= 1'b0; wr_full <= 1'b0; wr_busy <= 1'b0; wr_is_mem <= 1'b0; last_wr_mem <= 1'b0; wr_id <= 2'd0;
        m_awaddr <= 32'd0; m_awlen <= 8'd0; m_awburst <= 2'b01;
        mem_bvalid_r <= 1'b0; per_bvalid_r <= 1'b0; mem_bid_r <= 2'd0;
    end else begin
        if (mem_bready) mem_bvalid_r <= 1'b0;
        if (per_bready) per_bvalid_r <= 1'b0;
        if (wr_grant_mem || wr_grant_per) begin
            wr_fill <= 1'b1; wr_is_mem <= wr_grant_mem; last_wr_mem <= wr_grant_mem; wr_id <= mem_awid;
            m_awaddr <= wr_grant_mem ? mem_awaddr : per_awaddr;
            m_awlen  <= wr_grant_mem ? mem_awlen  : per_awlen;
        end
`ifdef INCLUDE_WR_TRIM
        if (t_front) begin m_awaddr[5:4] <= m_awaddr[5:4] + 2'd1; m_awlen[3:2] <= m_awlen[3:2] - 2'd1; end
        if (t_back) m_awlen[3:2] <= m_awlen[3:2] - t_empty - 2'd1;
`endif
        if (w_push && w_push_last) begin
            wr_fill <= 1'b0; wr_full <= 1'b1;
        end
        if (aw_done) begin
            wr_full <= 1'b0; wr_busy <= 1'b1;
            if (wr_is_mem) begin mem_bvalid_r <= 1'b1; mem_bid_r <= wr_id; end
            else per_bvalid_r <= 1'b1;
        end
        if (m_bvalid) wr_busy <= 1'b0;
        if (reset) begin
            if (wr_fill) wr_full <= 1'b0;
            wr_fill <= 1'b0; mem_bvalid_r <= 1'b0; per_bvalid_r <= 1'b0;
        end
    end
end
// The next burst may be collected once the previous one has left the buffer,
// so while a new one is here the slave's open burst has no beats left.
assign m_awvalid = wr_full && !wr_busy;
assign m_wvalid  = !wq_empty && (wr_full ? !wr_busy : (wr_busy && !wr_fill));
assign mem_awready_contrib = wr_grant_mem;
assign per_awready_contrib = wr_grant_per;
assign mem_wready_contrib  = w_mem;
assign per_wready_contrib  = w_per;
assign mem_bvalid_contrib  = mem_bvalid_r;
assign mem_bid_contrib     = mem_bvalid_r ? mem_bid_r : 2'd0;
assign mem_bresp_contrib   = 2'd0;
assign per_bvalid_contrib  = per_bvalid_r;
assign per_bresp_contrib   = 2'd0;

// ------------------------------------------------------------ busy (order of answers across the CPU's ports)
assign i_rd_busy   = (q1 && (own_h == OWN_I))   || (q2 && (own_t == OWN_I));
assign per_rd_busy = (q1 && (own_h == OWN_PER)) || (q2 && (own_t == OWN_PER));
assign mem_rd_busy = 1'b0;          // the D$ reads and writes nothing but SDRAM
assign mem_wr_busy = 1'b0;
assign per_wr_busy = (wr_held && !wr_is_mem) || per_bvalid_r;

endmodule
`endif
