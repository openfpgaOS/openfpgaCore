//
// io_sdram
//
// 2019-2022 Analogue
//

module io_sdram #(
    // Open-page row-tracking layout.
    //   1 (default) — per-bank tracking: four independently open rows
    //       (open_row[0:3] / row_open_v[3:0]), so cross-bank alternation
    //       between the CPU / GPU / scanout / audio regions hits an
    //       already-open row instead of paying PRECHG+tRP+ACT+tRCD on
    //       every switch.
    //   0 — single tracked {open_bank, open_row}: a hit requires the SAME
    //       bank AND the same row, and a miss precharges the tracked open
    //       bank (not the request's) before activating — the original
    //       single-bank behaviour.  Every track access degenerates to
    //       entry 0, so entries 1-3 and the bank-indexed muxes are swept;
    //       area-constrained variants trade row-hit rate for ALMs.
    // Both configs keep the registered row-hit decision (req_* registered
    // at ST_IDLE dispatch, consumed in ST_REQ_*) and the refresh
    // precharge-ALL (A10=1) path.
    parameter BANK_ROW_TRACK = 1,
    // Refresh divider in controller cycles.  Clock-scaled by reduced-clock
    // variants (core_top passes 660 under INCLUDE_CLK90; the 736 default
    // violates tREFI below ~94 MHz).  Default = bit-exact legacy builds.
    parameter REFRESH_INTERVAL = 10'd736,
    // Opt-in Pocket AS4C32M16MSA-6BIN timing at 166 MHz, CL=3.
    // Keep legacy cycle counts bit-identical when this is zero.
`ifdef INCLUDE_FASTPATH
    parameter FAST_166 = 0,
    // Write data latched at dispatch (INCLUDE_SDRAM_WRITE_PIPE), as in
    // targets/pocket/io_sdram.v: the capture registers become a true one-deep
    // queue for writes too, so a new op may be captured any time after dispatch.
    parameter WR_DATA_LATCH = 0
`else
    parameter FAST_166 = 0
`endif
`ifdef INCLUDE_OS30_SDRAM_FAST
    // Read capture point in half controller cycles after the legacy sample
    // (falling edge 1.5 cycles after READ leaves the controller):
    // bit 0 selects the DDIO rising-edge sample (+0.5 cycle), bit 1 adds
    // one cycle to the capture pipeline and to the read drain.
    , parameter FAST_RD_HALF = 0
    // SDRAM pin clock: 0 chip_clk routed to the pad (legacy), 1 chip_clk
    // through a DDIO output register, 2 inverted controller_clk through a
    // DDIO output register (pin clock and data pins share one clock net).
    , parameter FAST_CLKOUT = 0
`endif
) (

input   wire            controller_clk,
input   wire            chip_clk,
input   wire            clk_90,
input   wire            reset_n,

output  reg             phy_cke,
output  wire            phy_clk,
output  wire            phy_cas,
output  wire            phy_ras,
output  wire            phy_we,
output  reg     [1:0]   phy_ba,
output  reg     [12:0]  phy_a,
inout   wire    [15:0]  phy_dq,
output  reg     [1:0]   phy_dqm,

input   wire            burst_rd, // must be synchronous to clk_ram
input   wire    [24:0]  burst_addr,
input   wire    [10:0]  burst_len,
input   wire            burst_32bit,
output  reg     [31:0]  burst_data,
output  reg             burst_data_valid,
output  reg             burst_data_done,

input   wire            burstwr,
input   wire    [24:0]  burstwr_addr,
output  reg             burstwr_ready,
input   wire            burstwr_strobe,
input   wire    [15:0]  burstwr_data,
input   wire            burstwr_done,

input   wire            word_rd, // can be from other clock domain. we synchronize these
input   wire            word_wr,
input   wire    [23:0]  word_addr,
input   wire    [31:0]  word_data,
input   wire    [3:0]   word_wstrb, // byte enables: [0]=byte0, [1]=byte1, [2]=byte2, [3]=byte3
input   wire    [31:0]  word_data_next, // pre-captured beat 1 for native 2-word block writes
input   wire    [3:0]   word_wstrb_next,
input   wire    [3:0]   word_burst_len, // 0=single word, N=N+1 words (for CPU cache line fills)
input   wire    [3:0]   word_burst_wr_len, // 0=single word, N=N+1 words (for burst writes)
output  reg     [31:0]  word_q,
output  reg             word_busy,
output  reg             word_q_valid, // Pulses high for one cycle when word_q data is valid
output  reg             word_wr_data_next, // Pulse: need next word data for burst write
output  reg             word_wr_done,      // Pulse: slave-issued word write completed (ST_WRITE_4→IDLE)
output  wire            word_queue_pending, // A word op is accepted-but-undispatched (queue occupied).
                                            // The core_top pulse adapter and the AXI slave gate on THIS,
                                            // not word_busy: ops must enter the queue even while the FSM
                                            // is busy on scanout, or burst_defer_word can never engage
                                            // and sustained scanout livelocks the fabric (2026-08-01
                                            // storm-seed reproduction).

input   wire    [31:0]  burst_wr_direct_data, // Direct data bus from AXI slave (bypasses pulse adapter)
input   wire    [3:0]   burst_wr_direct_strb,  // Direct byte enables

// Diagnostic observability exported on controller_clk; core_top
// re-syncs into clk_cpu before splicing into GPU_DBG_BUS bits 31:24.
//   bits 5:0 = state[5:0] (see localparams above; ST_WRITE_0=20,
//              ST_BURSTWR_0=46, etc.)
//   bit  6   = refresh pending (one or more refreshes queued, awaiting ST_IDLE)
//   bit  7   = reserved
output  wire    [7:0]   dbg_io
);

    // tristate for DQ
    reg             phy_dq_oe;
    assign          phy_dq = phy_dq_oe ? phy_dq_out : 16'bZZZZZZZZZZZZZZZZ;
    reg     [15:0]  phy_dq_out;

    reg     [2:0]   cmd;
assign {phy_ras, phy_cas, phy_we} = cmd;

    localparam      CMD_NOP             = 3'b111;
    localparam      CMD_ACT             = 3'b011;
    localparam      CMD_READ            = 3'b101;
    localparam      CMD_WRITE           = 3'b100;
    localparam      CMD_PRECHG          = 3'b010;
    localparam      CMD_AUTOREF         = 3'b001;
    localparam      CMD_LMR             = 3'b000;

    localparam      CAS                 =   4'd3;   // CL3 at either 100 or 166 MHz
    localparam      TIMING_LMR          =   4'd2;   // tLMR = 2ck
    localparam      TIMING_AUTOREFRESH  = FAST_166 ? 4'd14 : 4'd8; // tRFC >=80 ns
    localparam      TIMING_PRECHARGE    = FAST_166 ? 4'd3 : 4'd2;  // tRP >=18 ns
    // (tRC / ACT-to-ACT is satisfied implicitly by the FSM's per-row command
    // latency; no explicit ACT-ACT timer is needed.)
    localparam      TIMING_ACT_RW       = FAST_166 ? 4'd3 : 4'd2; // tRCD >=18 ns
    localparam      TIMING_WRITE        = FAST_166 ? 4'd3 : 4'd2; // tWR >=15 ns
    localparam      BOOT_CYCLES         = FAST_166 ? 40000 : 30000; // >=200 us
    // A wait that ends in a change of state costs one more cycle than the count below, because
    // the next command leaves from the next state. INCLUDE_SDRAM_EXACT takes that cycle out.
`ifdef INCLUDE_SDRAM_EXACT
`ifndef SDRAM_TRAS
`define SDRAM_TRAS 7
`endif
`ifndef SDRAM_TRFC
`define SDRAM_TRFC 12
`endif
    localparam      WAIT_RP  = TIMING_PRECHARGE-2, WAIT_RCD = TIMING_ACT_RW-2, WAIT_WR = 0, WAIT_RFC = `SDRAM_TRFC-3;
    // No precharge in the SDRAM_TRAS-1 cycles after an ACT (48 ns).
    reg     [`SDRAM_TRAS-2:0] row_young = 0;
    wire            pre_wait = row_young[0];
`else
    localparam      WAIT_RP  = TIMING_PRECHARGE-1, WAIT_RCD = TIMING_ACT_RW-1, WAIT_WR = TIMING_WRITE-1, WAIT_RFC = TIMING_AUTOREFRESH-1;
    wire            pre_wait = 1'b0;
`endif

    reg     [5:0]   state;

    localparam      ST_RESET            = 'd0;
    localparam      ST_BOOT_0           = 'd1;
    localparam      ST_BOOT_1           = 'd2;
    localparam      ST_BOOT_2           = 'd3;
    localparam      ST_BOOT_3           = 'd4;
    localparam      ST_BOOT_4           = 'd5;
    localparam      ST_BOOT_5           = 'd6;
    localparam      ST_IDLE             = 'd7;

    // Open-page row-hit optimization states
    localparam      ST_PRECHG_WAIT      = 'd8;   // Wait tRP after precharge (then refresh or ACT)
    localparam      ST_WRITE_HIT        = 'd9;   // DQ setup for row-hit writes
    localparam      ST_REQ_READ         = 'd11;  // Registered row-hit decision -> READ path
    localparam      ST_REQ_WRITE        = 'd12;  // Registered row-hit decision -> WRITE path
    localparam      ST_REQ_BURST_READ   = 'd13;  // Registered row-hit decision -> burst READ path
    localparam      ST_REQ_BURST_WRITE  = 'd14;  // Registered open-row decision -> burst WRITE path

    localparam      ST_WRITE_0          = 'd20;
    localparam      ST_WRITE_1          = 'd21;
    localparam      ST_WRITE_2          = 'd22;
    localparam      ST_WRITE_3          = 'd23;
    localparam      ST_WRITE_4          = 'd24;
    // ('d25/'d26 were ST_WRITE_5/ST_WRITE_6, the 2-dead-cycle continuation
    //  bubble.  Retired: the rolling preload below streams continuation
    //  beats back-to-back on the WRITE_3->WRITE_2 edge.  'd27 was a leftover
    //  ST_WRITE_7 trampoline state, also retired.)
    localparam      ST_WRITE_4_NEWROW   = 'd28;
    localparam      ST_WRITE_4_NR_PRECHG = 'd29;
    localparam      ST_WRITE_4_NR_ACT   = 'd10;

    localparam      ST_READ_0           = 'd30;
    localparam      ST_READ_1           = 'd31;
    localparam      ST_READ_2           = 'd32;
    localparam      ST_READ_3           = 'd33;
    localparam      ST_READ_5           = 'd35;
    localparam      ST_READ_6           = 'd36;
    localparam      ST_READ_7           = 'd37;
    localparam      ST_READ_8           = 'd38;
    localparam      ST_READ_9           = 'd39;

    localparam      ST_BURSTWR_0        = 'd46;
    localparam      ST_BURSTWR_1        = 'd47;
    localparam      ST_BURSTWR_2        = 'd48;
    localparam      ST_BURSTWR_3        = 'd49;
    localparam      ST_BURSTWR_4        = 'd50;
    localparam      ST_BURSTWR_5        = 'd51;
    localparam      ST_BURSTWR_6        = 'd52;
    localparam      ST_BURSTWR_7        = 'd53;

    localparam      ST_REFRESH_0        = 'd60;
    localparam      ST_REFRESH_1        = 'd61;


    reg     [23:0]  delay_boot;
`ifdef INCLUDE_SDRAM_TIMING
    reg             boot_cke_hit = 1'b0, boot_done_hit = 1'b0;   // compares taken one cycle early
`endif
    // SDRAM command timing counter.  The long boot delay has its own counter;
    // this one only needs to cover tRFC=8 cycles, so keep it narrow to avoid
    // wide terminal-count compares on the 100MHz SDRAM command path.
    reg     [3:0]   dc;
`undef SDRAM_WAIT_START
`undef SDRAM_WAITED
`ifdef INCLUDE_SDRAM_TIMING
    // One bit per elapsed cycle, so every wait ends with a single register bit.
    reg     [15:0]  dc_oh;
// Each wait starts at 15 - n, so every wait ends with bit 15, whatever the state.
`define SDRAM_WAIT_FOR(n) dc <= 0; dc_oh <= 16'd1 << (15-(n))
`define SDRAM_WAITED(n) dc_oh[15]
`else
`define SDRAM_WAIT_START dc <= 0
`define SDRAM_WAITED(n) dc == n
`endif
    // Refresh every 7.36us at 100MHz (736 cycles).  8192 refreshes / 64ms
    // (8K-row part, A0-A12 row addressing) requires a <=7.8125us average;
    // 736 keeps >5% margin while issuing ~30% fewer refreshes than the old
    // 5.12us interval.  Unlike dc above, this terminal-count compare feeds
    // only the slow pending counter, not the SDRAM command path.
    // REFRESH_INTERVAL is a module parameter (ANSI header) as of 2026-08-02.
    localparam REFRESH_BITS = (REFRESH_INTERVAL > 1023) ? 11 : 10;
    reg [REFRESH_BITS-1:0] refresh_count;
    // Pending-refresh counter (was a single flag).  A counter cannot drop a
    // refresh tick if a previous refresh is still being serviced when the next
    // tick arrives, so it stays correct even if a future longer op or clock
    // change pushes a single operation past the refresh interval.  Refresh has
    // top priority at every ST_IDLE entry, so pending only accumulates across
    // ONE op; the longest (an 800px 16bpp scanout line burst, ~830 cycles) is
    // under two intervals, so pending never exceeds 2 of the 3 this holds.
    // 3 bits: headroom so a future long occupancy (the comment above bounds
    // today's worst op at ~2 intervals, but burst_len is 11-bit) cannot
    // silently wrap the counter and drop refreshes.
    reg     [2:0]   refresh_pending;

    wire reset_n_s;
synch_3 s1(reset_n, reset_n_s, controller_clk);

// Diagnostic tap (combinational; downstream re-syncs to clk_cpu).
`ifdef INCLUDE_SDRAM_TIMING
// Nothing reads the tap, and exported state bits keep Quartus from extracting the state machine.
assign dbg_io = {1'b0, (refresh_pending != 3'd0), 6'd0};
`else
assign dbg_io = {1'b0, (refresh_pending != 3'd0), state[5:0]};
`endif

    reg word_rd_queue;
    reg word_wr_queue;
    assign word_queue_pending = word_rd_queue | word_wr_queue;

    // Word interface - same clock domain as controller (no CDC needed)
    // word_rd/word_wr are 1-cycle pulses, use directly as triggers

    // Captured address and data registers
    // Sender must hold these stable until the operation completes (word_busy goes low)
    reg [23:0] word_addr_captured;
    reg [31:0] word_data_captured;
    reg [3:0]  word_wstrb_captured;
    reg [31:0] word_data_next_captured;
    reg [3:0]  word_wstrb_next_captured;
    reg [3:0]  word_burst_len_captured;
`ifdef INCLUDE_LINE_WRAP
    // CPU data cache line fill: a read with word_burst_wr_len != 0 starts at any
    // word and wraps in its 16-word line, so it never leaves the open row.
    reg        word_wrap_captured;
    reg        rd_wrap;
`endif
    reg [3:0]  word_burst_wr_len_captured;
    reg [3:0]  wr_burst_remaining;
    // WR_DATA_LATCH: executing write's current beat (wx_data/strb) and its
    // preloaded next beat (wx_next_*).  Swept when WR_DATA_LATCH == 0.
`ifdef INCLUDE_FASTPATH
    reg [31:0] wx_data;
    reg [3:0]  wx_strb;
    reg [31:0] wx_next_data;
    reg [3:0]  wx_next_strb;
    wire [31:0] wr_cur_data = WR_DATA_LATCH ? wx_data : word_data_captured;
    wire [3:0]  wr_cur_strb = WR_DATA_LATCH ? wx_strb : word_wstrb_captured;
`endif
    // Rolling-preload bookkeeping for native burst writes.  Every native
    // burst is issued with beat 0 in word_data_captured and beat 1 in
    // word_data_next_captured (the AXI slave preloads both before raising
    // the command).  ST_WRITE_3 then shifts preload->active each beat, and
    // ST_WRITE_2 pulls beat N+2 while writing beat N: pull asserted at the
    // WRITE_2 edge, slave registers the selected beat one cycle later, and
    // the next WRITE_2 edge (two cycles after the pull — one full register-
    // to-register cycle of slack) captures it into the freed preload slot.
    // pull_inflight marks a pull whose data has not been captured yet, so a
    // row-crossing pause (ST_WRITE_4_NEWROW) can complete the capture in
    // ST_WRITE_4_NR_ACT — the slave holds the selected beat stable until
    // the next pull, so late capture is always safe.
    reg        pull_inflight;

    reg burst_rd_queue;
    // Set when burst_rd arrives while a word op is already queued (or its
    // request pulse lands on the same edge): that word op was accepted first
    // and must be serviced before the burst.  One-shot — cleared on the next
    // ST_IDLE dispatch — so it delays a scanout fetch by at most one word op.
    reg burst_defer_word;
    reg burstwr_queue;

    reg             word_op;
    reg     [24:0]  addr;

    reg     [10:0]  length;
    reg             enable_dq_read, enable_dq_read_1, enable_dq_read_2, enable_dq_read_3, enable_dq_read_4;
    reg             enable_dq_read_toggle;
`ifdef INCLUDE_SDRAM_OVERLAP
    // Overlapped word reads: ST_READ_3 returns to ST_IDLE right after the last
    // READ, so the next op starts while this one's data is still on its way.
    // Every beat in the capture pipeline carries its own word/scanout flag, and
    // the low/high half toggle runs on parity alone (each READ is two beats).
    reg             rd_word, rd_word_1, rd_word_2, rd_word_3, rd_word_4, rd_word_5;
    initial         enable_dq_read_toggle = 0;
`endif

    reg             enable_data_done, enable_data_done_1, enable_data_done_2, enable_data_done_3, enable_data_done_4;

    reg             read_newrow;

    // Open-page tracking (layout selected by BANK_ROW_TRACK — see the
    // parameter comment).  Per-bank (1): SDR SDRAM keeps four
    // independently open rows (one per bank), so cross-bank alternation
    // between the CPU / GPU / scanout / audio regions hits an
    // already-open row instead of paying PRECHG+tRP+ACT+tRCD (~7 cycles)
    // on every switch; a precharge is only needed when the REQUEST's own
    // bank holds a different row.  Single (0): only entry 0 + open_bank
    // are live; a hit additionally requires the bank to match, and a
    // miss precharges the TRACKED open bank.  Refresh precharges ALL
    // banks (A10=1) and clears every valid bit in both configs.
    reg     [12:0]  open_row [0:3];     // Open row, per bank (entry 0 only when BANK_ROW_TRACK==0)
    reg     [3:0]   row_open_v;         // Per-bank open-row valid (bit 0 only when BANK_ROW_TRACK==0)
    reg     [1:0]   open_bank;          // BANK_ROW_TRACK==0: bank of the single tracked row (swept when 1)

    // Track-entry index: per-bank tracking indexes by the bank itself;
    // the single-row config degenerates every access to entry 0 (constant
    // fold), so entries 1-3 lose all writers/readers and the bank-indexed
    // muxes collapse.
    function [1:0] trk;
        input [1:0] b;
        trk = (BANK_ROW_TRACK != 0) ? b : 2'd0;
    endfunction
    // (No tRAS counter: the dead open_timer reg was removed — tRAS is met
    //  implicitly by the FSM's ACT->...->PRECHARGE command latency.)
    reg     [1:0]   prechg_return;      // After precharge: 0=READ_0, 1=WRITE_0, 2=BURSTWR_0, 3=REFRESH_0
    reg             req_row_hit;
    reg             req_need_prechg;
    reg     [1:0]   req_bank;
    reg     [1:0]   req_prechg_bank;
    reg     [1:0]   nr_prechg_bank;     // Bank to precharge on a burst-write row crossing
`ifdef INCLUDE_SDRAM_REF_WAIT
    // A one-word read that opened its row is back in ST_IDLE after five cycles.
    // A refresh at once would close the row after six cycles: 42.1 ns at
    // 142.5 MHz.  So a refresh begins in the second cycle of ST_IDLE at the
    // earliest: seven cycles, 49.1 ns (tRAS 48 ns, pocket_sdram_timing_checker).
    reg             was_idle = 1'b0;
    always @(posedge controller_clk) was_idle <= (state == ST_IDLE);
`endif
    // INCLUDE_SDRAM_SHORT3, timing only: ns is the next state inside the clocked block. What leaves in a cycle is prepared in the cycle before.
`undef SDRAM_GO
`undef SDRAM_CMD
`undef SDRAM_CMD_AT
`undef SDRAM_BA
`undef SDRAM_IDLE
`undef SDRAM_RD_BANK
`ifdef INCLUDE_SDRAM_SHORT3
    reg     [5:0]   ns;
`ifdef CHECK_ST_REQ
    reg st_req_chk = 1'b0, chk_on = 1'b0; reg [5:0] ns_chk = 6'd0;
`endif
    (* preserve *) reg [2:0] cmd_at = 3'b111;
    reg     [2:0]   cc_unused;
    reg     [1:0]   ba_unused, rd_bank;
    reg     [24:0]  idle_unused;
    (* preserve *) reg st_req = 1'b0, ref_pre = 1'b0, oe_at = 1'b0, a_col_at = 1'b0, a_row_at = 1'b0, a10_at = 1'b0, ba_old_at = 1'b0, hi_at = 1'b0
`ifdef INCLUDE_TIMING_158
        , dqm_at = 1'b0
`endif
        ;
    reg             ref_ok = 1'b0, rd_len_end = 1'b0, rd_row_end = 1'b0;
    reg             wr_more = 1'b0, wr_row_end = 1'b0;
    wire            boot_last = (delay_boot == BOOT_CYCLES-1);
`ifdef INCLUDE_SDRAM_STATE_COPY
// Timing only: state takes the next state where it is chosen and not from ns.
`define SDRAM_GO(x) begin ns = x; state <= x; end
`else
`define SDRAM_GO(x) ns = x;
`endif
`define SDRAM_CMD cc_unused =
`define SDRAM_CMD_AT cc_unused =
`define SDRAM_BA ba_unused =
`define SDRAM_IDLE(r) idle_unused =
`define SDRAM_RD_BANK rd_bank
`else
`define SDRAM_GO(x) state <= x;
`define SDRAM_CMD cmd <=
`define SDRAM_CMD_AT cmd <=
`define SDRAM_BA phy_ba <=
`define SDRAM_IDLE(r) r <=
`define SDRAM_RD_BANK phy_ba
`endif
`ifdef INCLUDE_SDRAM_TIMING
    // Row crossing into another bank, compared one cycle early: ST_WRITE_4_NEWROW waits
    // for tWR first, and ST_READ_6 comes four cycles after the last READ.
    reg             nr_other_bank, rd_other_bank;
    always @(posedge controller_clk) begin
        nr_other_bank <= (BANK_ROW_TRACK != 0) && (nr_prechg_bank != addr[24:23]);
        rd_other_bank <= (BANK_ROW_TRACK != 0) && (`SDRAM_RD_BANK != addr[24:23]);
    end
`endif

`ifdef INCLUDE_SDRAM_EXACT
    always @(posedge controller_clk)
        if (state == ST_READ_0 || state == ST_WRITE_0 || state == ST_WRITE_4_NR_PRECHG) row_young <= {(`SDRAM_TRAS-1){1'b1}};
        else row_young <= row_young >> 1;
`endif
`ifdef INCLUDE_SDRAM_SHORT
    // Timing only, same commands in the same cycles. Needs INCLUDE_FASTPATH.
    // The scanout sets burst_addr at least one cycle before burst_rd reaches burst_rd_queue,
    // so a local copy is current whenever ST_IDLE serves the queue.
    // No row opens or closes in the cycle before ST_IDLE, so the registered flag is current there.
    // The write data needs no hold: outside a write the chip ignores DQ.
    reg     [24:0]  scan_addr;
    reg             any_row_open;
    always @(posedge controller_clk) begin
        scan_addr <= burst_addr;
        any_row_open <= row_open_v != 4'd0;
`ifdef INCLUDE_SDRAM_SHORT3
        phy_dq_out <= hi_at ? wr_cur_data[31:16] : wr_cur_data[15:0];
`else
        phy_dq_out <= (state == ST_WRITE_3) ? wr_cur_data[31:16] : wr_cur_data[15:0];
`endif
    end
`define SDRAM_SCAN_ADDR scan_addr
`define SDRAM_ANY_ROW_OPEN any_row_open
`else
`define SDRAM_SCAN_ADDR burst_addr
`define SDRAM_ANY_ROW_OPEN row_open_v != 4'd0
`endif
`ifdef INCLUDE_SDRAM_SHORT2
    // Timing only. With per-bank rows the request's bank is the bank of addr, set in the same cycle.
`define SDRAM_REQ_BANK addr[24:23]
`define SDRAM_REQ_PRECHG_BANK addr[24:23]
`else
`define SDRAM_REQ_BANK req_bank
`define SDRAM_REQ_PRECHG_BANK req_prechg_bank
`endif

    // Open-page row-hit detection (combinational; the decision is still
    // REGISTERED into req_* at ST_IDLE dispatch — the bank-indexed mux
    // adds one LUT level there, not on the SDRAM command output path)
`ifdef INCLUDE_SDRAM_FASTCMD
    // A read that arrives while the controller is idle and nothing waits goes
    // straight to the dispatch, without passing through the queue registers.
    wire            rd_bypass = word_rd && (state == ST_IDLE) && (refresh_pending == 3'd0) &&
                                !burst_rd_queue && !word_rd_queue && !word_wr_queue;
    wire    [24:0]  pending_addr      = ((word_rd_queue | word_wr_queue) ? word_addr_captured : word_addr) << 1;
    wire    [3:0]   pending_burst_len = word_rd_queue ? word_burst_len_captured : word_burst_len;
`ifdef INCLUDE_LINE_WRAP
    wire            pending_wrap      = word_rd_queue ? word_wrap_captured : word_burst_wr_len[0];
`endif
`else
`ifdef INCLUDE_FASTPATH
    wire            rd_bypass = 1'b0;
    wire    [24:0]  pending_addr      = word_addr_captured << 1;
    wire    [3:0]   pending_burst_len = word_burst_len_captured;
`else
    wire    [24:0]  pending_addr      = word_addr_captured << 1;
`endif
`ifdef INCLUDE_LINE_WRAP
    wire            pending_wrap      = word_wrap_captured;
`endif
`endif
    wire    [1:0]   pending_bank      = pending_addr[24:23];
    wire    [12:0]  pending_row       = pending_addr[22:10];
    // BANK_ROW_TRACK==1: bank term is constant 1 (per-bank entries imply
    // the bank), reducing to the pure row compare.  ==0: a hit requires
    // the same bank AND the same row of the single tracked entry.
    wire            pending_bank_ok   = (BANK_ROW_TRACK != 0) ||
                                        (open_bank == pending_bank);
`ifdef INCLUDE_SDRAM_SHORT4
    // Both addresses are compared at the same time and the choice comes last. Needs INCLUDE_SDRAM_FASTCMD and BANK_ROW_TRACK.
    wire    [24:0]  cap_addr = word_addr_captured << 1, dir_addr = word_addr << 1;
    wire            cap_open = row_open_v[trk(cap_addr[24:23])], cap_same = open_row[trk(cap_addr[24:23])] == cap_addr[22:10];
    wire            dir_open = row_open_v[trk(dir_addr[24:23])], dir_same = open_row[trk(dir_addr[24:23])] == dir_addr[22:10];
    wire            from_queue = word_rd_queue | word_wr_queue;
    wire            pending_row_hit     = from_queue ? cap_open && cap_same : dir_open && dir_same;
    wire            pending_need_prechg = from_queue ? cap_open && !cap_same : dir_open && !dir_same;
`else
    wire            pending_row_hit   = row_open_v[trk(pending_bank)] &&
                                        pending_bank_ok &&
                                        (open_row[trk(pending_bank)] == pending_row);
    wire            pending_need_prechg = row_open_v[trk(pending_bank)] &&
                                          !(pending_bank_ok &&
                                            (open_row[trk(pending_bank)] == pending_row));
`endif

`ifdef INCLUDE_SDRAM_SHORT3
    wire            idle_scan = burst_rd_queue && !(burst_defer_word && (word_rd_queue || word_wr_queue));
    wire            scan_open = row_open_v[scan_addr[24:23]], scan_same = (open_row[scan_addr[24:23]] == scan_addr[22:10]);
`endif

    // DQ read capture — FALLING-edge IO capture (2026-07 stripe fix).
    // The chip launches read data off dram_clk (the +243°-phased chip
    // clock); with CL=3 the datasheet valid window (tAC max .. period+tOH)
    // straddles the controller's FALLING edge dead-center, while the old
    // rising-edge capture sat at the ragged edge of the window (and the
    // path was set_false_path'd, so per-bit capture was frozen routing
    // luck: the stationary diagonal display stripes).
    //
    // The falling-edge sample MUST be retimed into the rising domain
    // inside the IO cell: a discrete negedge-FF -> posedge-FF fabric pair
    // is a REAL half-cycle path whose achievable delay (IO->LAB route +
    // clock-network skew, measured 4.6-4.8 ns + 0.9 ns skew across a
    // 50-seed sweep even under a set_max_delay 4.0) exceeds the 5 ns
    // budget — a per-seed lottery that shipped as SDRAM read corruption
    // (TEXTGUARD +8-byte slip / I$-delivered wrong immediates,
    // 2026-07-28).  ALTDDIO_IN uses the hardened DDIO input registers:
    // the neg->pos transfer happens in dedicated silicon with no fabric
    // route, same one-cycle latency the downstream enable_dq_read_4
    // arithmetic already assumes.  Simulation (Verilator) takes the
    // behaviorally identical FF-pair branch.
`ifdef INCLUDE_OS30_SDRAM_FAST
`ifdef ALTERA_RESERVED_QIS
    wire    [15:0]  phy_dq_ddio_l;  // falling-edge sample, rising-aligned
    wire    [15:0]  phy_dq_ddio_h;  // rising-edge sample (half a cycle later)
    altddio_in #(
        .width                 (16),
        .intended_device_family("Cyclone V"),
        .invert_input_clocks   ("OFF"),
        .lpm_hint              ("UNUSED"),
        .lpm_type              ("altddio_in"),
        .power_up_high         ("OFF")
    ) u_dq_ddio_in (
        .datain    (phy_dq),
        .inclock   (controller_clk),
        .dataout_h (phy_dq_ddio_h),
        .dataout_l (phy_dq_ddio_l),
        .aclr      (1'b0),
        .aset      (1'b0),
        .inclocken (1'b1),
        .sclr      (1'b0),
        .sset      (1'b0)
    );
`else
    reg     [15:0]  phy_dq_neg;
    reg     [15:0]  phy_dq_ddio_l;
    reg     [15:0]  phy_dq_ddio_h;
always @(negedge controller_clk) begin
    phy_dq_neg <= phy_dq;
end
always @(posedge controller_clk) begin
    phy_dq_ddio_l <= phy_dq_neg;
    phy_dq_ddio_h <= phy_dq;
end
`endif
    wire    [15:0]  phy_dq_latched = (FAST_RD_HALF & 1) ? phy_dq_ddio_h : phy_dq_ddio_l;
    reg             enable_dq_read_5, enable_data_done_5;
    reg             rd_drain_extra;
    wire            dq_read_now   = (FAST_RD_HALF & 2) ? enable_dq_read_5   : enable_dq_read_4;
    wire            data_done_now = (FAST_RD_HALF & 2) ? enable_data_done_5 : enable_data_done_4;
    initial begin enable_dq_read_5 = 0; enable_data_done_5 = 0; rd_drain_extra = 0; end
`else
`ifdef ALTERA_RESERVED_QIS
    wire    [15:0]  phy_dq_latched;
    wire    [15:0]  phy_dq_ddio_h_unused;
    altddio_in #(
        .width                 (16),
        .intended_device_family("Cyclone V"),
        .invert_input_clocks   ("OFF"),
        .lpm_hint              ("UNUSED"),
        .lpm_type              ("altddio_in"),
        .power_up_high         ("OFF")
    ) u_dq_ddio_in (
        .datain    (phy_dq),
        .inclock   (controller_clk),
        .dataout_h (phy_dq_ddio_h_unused),  // rising-edge sample (unused)
        .dataout_l (phy_dq_latched),        // falling-edge sample, rising-aligned
        .aclr      (1'b0),
        .aset      (1'b0),
        .inclocken (1'b1),
        .sclr      (1'b0),
        .sset      (1'b0)
    );
`else
    reg     [15:0]  phy_dq_neg;
    reg     [15:0]  phy_dq_latched;
always @(negedge controller_clk) begin
    phy_dq_neg <= phy_dq;
end
always @(posedge controller_clk) begin
    phy_dq_latched <= phy_dq_neg;
end
`endif
`endif


`ifdef INCLUDE_SDRAM_SHORT3
always @(*) word_q = burst_data;
`endif
always @(*) begin
`ifdef INCLUDE_OS30_SDRAM_FAST
    burst_data_done <= data_done_now;
`else
    burst_data_done <= enable_data_done_4;
`endif
end
initial begin
    state <= ST_RESET;
    phy_cke <= 0;
end
// The states that prepare a pin register, each written out: only what leads into the state, without the 6-bit ns.
wire waited      = dc_oh[15];
wire req_rd      = st_req && (state != ST_REQ_WRITE);
wire req_wr      = (state == ST_REQ_WRITE);
wire n_read0     = (req_rd && !req_row_hit && !req_need_prechg) || (state == ST_PRECHG_WAIT && waited && prechg_return == 2'd0) || (state == ST_READ_7 && waited && read_newrow);
wire n_write0    = (req_wr && !req_row_hit && !req_need_prechg) || (state == ST_PRECHG_WAIT && waited && prechg_return == 2'd1);
wire n_read2     = (req_rd && req_row_hit) || (state == ST_READ_1 && waited) || (state == ST_READ_3 && !rd_len_end && !rd_row_end);
wire n_writehit  = req_wr && req_row_hit && !(enable_dq_read | enable_dq_read_1 | enable_dq_read_2);
wire n_write2    = (state == ST_WRITE_HIT) || ((state == ST_WRITE_1 || state == ST_WRITE_4_NR_ACT) && waited) || (state == ST_WRITE_3 && wr_more && !wr_row_end);
wire n_write3    = (state == ST_WRITE_2);
wire n_refresh0  = (state == ST_IDLE && refresh_pending != 3'd0 && ref_ok && !any_row_open) || (state == ST_PRECHG_WAIT && waited && prechg_return == 2'd3);
`ifdef CHECK_ST_REQ
wire [6:0] n_chk = {n_refresh0, n_write3, n_write2, n_writehit, n_read2, n_write0, n_read0}; reg [6:0] n_chk_q = 0; reg n_on = 0;
always @(posedge controller_clk) begin
    n_chk_q <= n_chk; n_on <= reset_n_s;
    if (n_on && reset_n_s && n_chk_q != {state == ST_REFRESH_0, state == ST_WRITE_3, state == ST_WRITE_2, state == ST_WRITE_HIT, state == ST_READ_2, state == ST_WRITE_0, state == ST_READ_0}) begin $display("%%Error: next state differs, state %0d %b", state, n_chk_q); $finish; end
end
`endif
always @(posedge controller_clk) begin
`ifdef INCLUDE_SDRAM_SHORT3
    ns = state;
`endif
    phy_dq_oe <= 0;
    `SDRAM_CMD CMD_NOP;
    // Default DQM low (no mask) every cycle.  This makes phy_dqm a clean
    // load-only output register (no clear+load conflict), so Quartus can pack
    // it into the IOB output register (FAST_OUTPUT_REGISTER) instead of leaving
    // it in the fabric — fixing the dram_dqm output-setup path (was ~-1.2 ns
    // from a 3.8 ns FF->pin route).  The write states (ST_WRITE_2/3,
    // ST_BURSTWR_4) override this the SAME cycle the SDRAM samples DQM, and no
    // state relies on phy_dqm holding across cycles, so behaviour is identical.
    phy_dqm <= 2'b00;
    dc <= dc + 1'b1;
`ifdef INCLUDE_SDRAM_TIMING
    dc_oh <= {dc_oh[14:0], 1'b0};
`endif

    // (word_rd/word_wr are same clock domain - no edge detection needed)

    burst_data_valid <= 0;
    burstwr_ready <= 0;
    word_q_valid <= 0;  // Clear each cycle, set when read data is captured
    word_wr_data_next <= 0;
    word_wr_done <= 0;  // 1-cycle pulse, default low

`ifdef INCLUDE_OS30_SDRAM_FAST
    enable_dq_read_5 <= enable_dq_read_4;
    enable_data_done_5 <= enable_data_done_4;
`endif
    enable_dq_read_4 <= enable_dq_read_3;
    enable_dq_read_3 <= enable_dq_read_2;
    enable_dq_read_2 <= enable_dq_read_1;
    enable_dq_read_1 <= enable_dq_read;
    enable_dq_read <= 0;
`ifdef INCLUDE_SDRAM_OVERLAP
    rd_word_5 <= rd_word_4; rd_word_4 <= rd_word_3; rd_word_3 <= rd_word_2; rd_word_2 <= rd_word_1;
    rd_word_1 <= rd_word;   rd_word   <= word_op;
`endif

    enable_data_done_4 <= enable_data_done_3;
    enable_data_done_3 <= enable_data_done_2;
    enable_data_done_2 <= enable_data_done_1;
    enable_data_done_1 <= enable_data_done;
    enable_data_done <= 0;


    // delayed by CAS latency for reads
    // CAS=3 means data appears 3 cycles after READ command
    // enable_dq_read_4 = CAS + 1 (for input register latency)
`ifdef INCLUDE_OS30_SDRAM_FAST
    if(dq_read_now) begin
`else
    if(enable_dq_read_4) begin
`endif
        enable_dq_read_toggle <= ~enable_dq_read_toggle;
`ifdef INCLUDE_SDRAM_SHORT3
        if ((FAST_RD_HALF & 2) ? rd_word_5 : rd_word_4) word_q_valid <= enable_dq_read_toggle;
        else burst_data_valid <= enable_dq_read_toggle;
    end
    // Both ports share one shift register, so every pin feeds one register. The two halves of a word arrive in
    // consecutive cycles; the word is complete in the cycle of its valid pulse, as before.
    burst_data <= {phy_dq_latched, burst_data[31:16]};
    // What ST_READ_3 asks about addr and length, compared in ST_READ_2, before addr + 2 and length - 1.
    rd_len_end <= (length == 1);
    rd_row_end <= !rd_wrap && (&addr[9:1]);
    // The same for ST_WRITE_3, compared in ST_WRITE_2.
    wr_more    <= (wr_burst_remaining != 0);
    wr_row_end <= &addr[9:1];
`else

`ifdef INCLUDE_SDRAM_OVERLAP
        if((FAST_RD_HALF & 2) ? rd_word_5 : rd_word_4) begin
`else
        if(word_op) begin
`endif
            if(~enable_dq_read_toggle) begin
                // First read from low address: contains low 16 bits (little-endian)
                word_q[15:0] <= phy_dq_latched;
            end else begin
                // Second read from high address: contains high 16 bits, word complete
                word_q[31:16] <= phy_dq_latched;
                word_q_valid <= 1;  // Signal that word_q is valid
            end

        end else begin
            if(burst_32bit) begin
                // accumulate 32-bit word from BL=2 burst
                if(~enable_dq_read_toggle) begin
                    // First beat: low 16 bits
                    burst_data[15:0] <= phy_dq_latched;
                end else begin
                    // Second beat: high 16 bits
                    burst_data[31:16] <= phy_dq_latched;
                    burst_data_valid <= 1;
                end
            end else begin
                // 16-bit
                burst_data[15:0] <= phy_dq_latched;
                burst_data_valid <= 1;
            end
        end
    end
`endif


`ifdef INCLUDE_SDRAM_SHORT3
    if (state == ST_IDLE) begin
        addr <= idle_scan ? `SDRAM_SCAN_ADDR : pending_addr;
        length <= idle_scan ? burst_len : {7'd0, pending_burst_len} + 11'd1;
        rd_wrap <= !idle_scan && pending_wrap;
        wr_burst_remaining <= word_burst_wr_len_captured;
    end
    if (!st_req) begin
        req_row_hit     <= idle_scan ? scan_open && scan_same : pending_row_hit;
        req_need_prechg <= idle_scan ? scan_open && !scan_same : pending_need_prechg;
        req_prechg_bank <= idle_scan ? scan_addr[24:23] : pending_bank;
    end
    if (state == ST_READ_2 || state == ST_WRITE_2) rd_bank <= addr[24:23];   // the bank of the last READ or WRITE
`endif
    case(state)
    ST_RESET: begin
`ifdef INCLUDE_SDRAM_SHORT2
        addr <= 25'd0;   // the mode registers are loaded with addr on the pins
`endif
        phy_cke <= 0;
        `SDRAM_CMD CMD_NOP;
        delay_boot <= 0;
        refresh_pending <= 3'd0;
        phy_dqm <= 2'b00;

        `SDRAM_GO(ST_BOOT_0)
    end
    ST_BOOT_0: begin
        delay_boot <= delay_boot + 1'b1;

`ifdef INCLUDE_SDRAM_TIMING
        boot_cke_hit <= (delay_boot == BOOT_CYCLES-17);
        boot_done_hit <= (delay_boot == BOOT_CYCLES-1);
        if(boot_cke_hit) phy_cke <= 1;
        if(boot_done_hit) begin
`else
        if(delay_boot == BOOT_CYCLES-16) phy_cke <= 1;
        if(delay_boot == BOOT_CYCLES) begin
`endif
            // >=200us power-up delay (30000 cycles @90MHz ~= 333us)
            `SDRAM_WAIT_FOR(TIMING_PRECHARGE-1);

            // precharge all
            `SDRAM_CMD CMD_PRECHG;


            `SDRAM_GO(ST_BOOT_1)
        end
    end
    ST_BOOT_1: begin
        if(`SDRAM_WAITED(TIMING_PRECHARGE-1)) begin
            `SDRAM_WAIT_FOR(TIMING_AUTOREFRESH-1);
            `SDRAM_CMD CMD_AUTOREF;

            `SDRAM_GO(ST_BOOT_2)
        end
    end
    ST_BOOT_2: begin
        if(`SDRAM_WAITED(TIMING_AUTOREFRESH-1)) begin
            `SDRAM_WAIT_FOR(TIMING_AUTOREFRESH-1);
            `SDRAM_CMD CMD_AUTOREF;

            `SDRAM_GO(ST_BOOT_3)
        end
    end
    ST_BOOT_3: begin
        if(`SDRAM_WAITED(TIMING_AUTOREFRESH-1)) begin
            `SDRAM_WAIT_FOR(TIMING_LMR-1);
            `SDRAM_CMD CMD_LMR;
            `SDRAM_BA 'b00;


            `SDRAM_GO(ST_BOOT_4)
        end
    end
    ST_BOOT_4: begin
        if(`SDRAM_WAITED(TIMING_LMR-1)) begin
            `SDRAM_WAIT_FOR(TIMING_LMR-1);
            `SDRAM_CMD CMD_LMR;
            `SDRAM_BA 'b10; // Extended mode register

            // drive strength = 3'b010 (alliance, 50%)
            `SDRAM_GO(ST_BOOT_5)
        end
    end
    ST_BOOT_5: begin
        if(`SDRAM_WAITED(TIMING_LMR-1)) begin
            phy_dqm <= 2'b00;

            `SDRAM_GO(ST_IDLE)
        end
    end


    ST_IDLE: begin

        read_newrow <= 0;
        word_busy <= 0;
        word_op <= 0;
        // WR_DATA_LATCH: snapshot the queued write's beats every IDLE cycle; the
        // snapshot taken on the dispatching cycle is the one the write uses.
        // (No capture can land on a dispatch edge: the queue is full then.)
`ifdef INCLUDE_FASTPATH
        if (WR_DATA_LATCH) begin
            wx_data      <= word_data_captured;
            wx_strb      <= word_wstrb_captured;
            wx_next_data <= word_data_next_captured;
            wx_next_strb <= word_wstrb_next_captured;
        end
`endif

        if(refresh_pending != 3'd0) begin
            word_busy <= 1;
`ifdef INCLUDE_SDRAM_REF_WAIT
`ifdef INCLUDE_SDRAM_SHORT3
            if (!ref_ok) begin end else
`else
            if (!was_idle || pre_wait) begin end else
`endif
`endif
            if(`SDRAM_ANY_ROW_OPEN) begin
                // Precharge ALL banks before refresh: with per-bank
                // tracking any subset of the four banks may hold an open
                // row, and AUTOREFRESH requires every bank idle.  A10=1 is
                // the all-banks precharge (phy_ba is don't-care).
                `SDRAM_WAIT_FOR(WAIT_RP);
                `SDRAM_CMD CMD_PRECHG;

                row_open_v <= 4'd0;
                prechg_return <= 2'd3;  // 3 = refresh
                `SDRAM_GO(ST_PRECHG_WAIT)
            end else begin
                `SDRAM_GO(ST_REFRESH_0)
            end
        end else
        // Video scanout fetch is hard-real-time: it must deliver one line of
        // pixels per scanline or the display shows a blank/stale line, and
        // under sustained GPU framebuffer writes a starved fetch corrupts the
        // whole frame (observed as Doom's blank / half-stale screen).  Serve it
        // right after refresh — ABOVE the CPU/GPU word read/write queues — so a
        // heavy GPU writer cannot starve it.  The fetch is a single bounded
        // line-burst per scanline, so CPU/GPU traffic only sees a small, bounded
        // added latency (their posted queues / cache absorb it).
        //
        // Exception (burst_defer_word): a word op that was already queued —
        // i.e. ACCEPTED — when the burst_rd arrived must not be preempted.
        // axi_sdram_slave treats acceptance as "committed soon" (S_WR_DON
        // waits for word_wr_done to release B); letting a later line fetch
        // jump ahead of an accepted write stalls that B response for the
        // whole line burst (~170 cycles).  The deference is one-shot: the
        // scanout fetch waits for at most ONE word op (~15 cycles for a
        // single word, ~40 for a 16-beat native burst write), which is
        // negligible against a scanline period, so it cannot be starved.
        if(burst_rd_queue && !(burst_defer_word && (word_rd_queue || word_wr_queue))) begin
            burst_rd_queue <= 0;
            // Level-based defer arming (2026-08-01): granting scanout while a
            // word op sits queued arms the one-shot defer so the NEXT grant
            // serves the word.  The old edge-arming (capture block, on the
            // burst_rd pulse only) misses any word op accepted after the
            // pulse but before ST_IDLE — under back-to-back scanout that
            // ordering is the steady state, and word ops starved forever
            // (storm-seed 0/400 drain).  Bounded both ways: a word waits at
            // most one scanout burst, scanout waits at most one word op.
            // Defer arming is EDGE-based (capture block, on the burst_rd
            // pulse).  Level-arming it here -- yielding whenever any word op
            // sits queued -- made scanout defer on nearly every grant and
            // starved the video line fetch (torn text at reduced clk_ram,
            // 2026-08-03).  Redundant too: word ops are now ACCEPTED into
            // the queue while busy, so the capture-block edge always sees
            // them and the livelock this guarded against cannot recur.
            burst_defer_word <= 0;
            `SDRAM_IDLE(addr) `SDRAM_SCAN_ADDR;
`ifndef INCLUDE_SDRAM_TIMING
            `SDRAM_BA `SDRAM_SCAN_ADDR[24:23];
`endif
            `SDRAM_IDLE(length) burst_len;
`ifdef INCLUDE_LINE_WRAP
            `SDRAM_IDLE(rd_wrap) 1'b0;
`endif
            word_busy <= 1;
            `SDRAM_IDLE(req_row_hit) row_open_v[trk(`SDRAM_SCAN_ADDR[24:23])] &&
                           ((BANK_ROW_TRACK != 0) ||
                            (open_bank == `SDRAM_SCAN_ADDR[24:23])) &&
                           (open_row[trk(`SDRAM_SCAN_ADDR[24:23])] == `SDRAM_SCAN_ADDR[22:10]);
            `SDRAM_IDLE(req_need_prechg) row_open_v[trk(`SDRAM_SCAN_ADDR[24:23])] &&
                               !(((BANK_ROW_TRACK != 0) ||
                                  (open_bank == `SDRAM_SCAN_ADDR[24:23])) &&
                                 (open_row[trk(`SDRAM_SCAN_ADDR[24:23])] == `SDRAM_SCAN_ADDR[22:10]));
            `SDRAM_IDLE(req_bank) `SDRAM_SCAN_ADDR[24:23];
            // Per-bank: only the request's own bank ever needs precharging.
            // Single-row config: the precharge target is the TRACKED open
            // bank — the request's own bank is untracked and must not be
            // ACTivated while another bank's row is open.
            `SDRAM_IDLE(req_prechg_bank) (BANK_ROW_TRACK != 0) ? `SDRAM_SCAN_ADDR[24:23]
                                                     : open_bank;
            `SDRAM_GO(ST_REQ_BURST_READ)
        end else
`ifdef INCLUDE_FASTPATH
        if(word_rd_queue | rd_bypass) begin
`else
        if(word_rd_queue) begin
`endif
            word_rd_queue <= 0;
            burst_defer_word <= 0;
            word_op <= 1;
            `SDRAM_IDLE(addr) pending_addr;
`ifndef INCLUDE_SDRAM_TIMING
            `SDRAM_BA pending_bank;
`endif
            word_busy <= 1;
`ifdef INCLUDE_FASTPATH
            `SDRAM_IDLE(length) {7'd0, pending_burst_len} + 11'd1;
`else
            `SDRAM_IDLE(length) {7'd0, word_burst_len_captured} + 11'd1;
`endif
`ifdef INCLUDE_LINE_WRAP
            `SDRAM_IDLE(rd_wrap) pending_wrap;
`endif

            `SDRAM_IDLE(req_row_hit) pending_row_hit;
            `SDRAM_IDLE(req_need_prechg) pending_need_prechg;
            `SDRAM_IDLE(req_bank) pending_bank;
            `SDRAM_IDLE(req_prechg_bank) (BANK_ROW_TRACK != 0) ? pending_bank
                                                     : open_bank;
            `SDRAM_GO(ST_REQ_READ)
        end else
        if(word_wr_queue) begin
            word_wr_queue <= 0;
            burst_defer_word <= 0;
            word_op <= 1;
            `SDRAM_IDLE(addr) pending_addr;
`ifndef INCLUDE_SDRAM_TIMING
            `SDRAM_BA pending_bank;
`endif
            word_busy <= 1;
            `SDRAM_IDLE(wr_burst_remaining) word_burst_wr_len_captured;

            `SDRAM_IDLE(req_row_hit) pending_row_hit;
            `SDRAM_IDLE(req_need_prechg) pending_need_prechg;
            `SDRAM_IDLE(req_bank) pending_bank;
            `SDRAM_IDLE(req_prechg_bank) (BANK_ROW_TRACK != 0) ? pending_bank
                                                     : open_bank;
            `SDRAM_GO(ST_REQ_WRITE)
        end else
        if(burstwr_queue) begin
            burstwr_queue <= 0;
            `SDRAM_IDLE(addr) burstwr_addr;
`ifndef INCLUDE_SDRAM_TIMING
            `SDRAM_BA burstwr_addr[24:23];
`endif
            word_busy <= 1;
            `SDRAM_IDLE(req_need_prechg) row_open_v[trk(burstwr_addr[24:23])];
            `SDRAM_IDLE(req_prechg_bank) (BANK_ROW_TRACK != 0) ? burstwr_addr[24:23]
                                                     : open_bank;
            `SDRAM_GO(ST_REQ_BURST_WRITE)
        end

    end

    // Registered request dispatch.  This keeps the per-bank open-row state out of
    // the SDRAM command output mux and gives the fitter one cycle between
    // row-hit comparison and PRECHG/READ/WRITE command issue.
    ST_REQ_READ: begin
`ifdef INCLUDE_SDRAM_SHORT2
        `SDRAM_BA addr[24:23];
`ifndef INCLUDE_SDRAM_SHORT3
        if(req_need_prechg && !pre_wait) `SDRAM_CMD CMD_PRECHG;   // never together with req_row_hit
`endif
`endif
        if(req_row_hit) begin
            // ROW HIT: skip ACT+tRCD, go directly to READ
            `SDRAM_BA `SDRAM_REQ_BANK;
`ifndef INCLUDE_SDRAM_OVERLAP
            enable_dq_read_toggle <= 0;
`endif
            `SDRAM_GO(ST_READ_2)
        end else if(req_need_prechg && pre_wait) begin
        end else if(req_need_prechg) begin
            // ROW MISS or DIFFERENT BANK: precharge, then ACT
            `SDRAM_WAIT_FOR(WAIT_RP);
`ifndef INCLUDE_SDRAM_SHORT2
            `SDRAM_CMD CMD_PRECHG;
`endif
            `SDRAM_BA `SDRAM_REQ_PRECHG_BANK;

            row_open_v[trk(req_prechg_bank)] <= 1'b0;
            prechg_return <= 2'd0;
            `SDRAM_GO(ST_PRECHG_WAIT)
        end else begin
            // NO ROW OPEN: normal ACT path
            `SDRAM_GO(ST_READ_0)
        end
    end

    ST_REQ_WRITE: begin
`ifdef INCLUDE_SDRAM_SHORT2
        `SDRAM_BA addr[24:23];
`ifndef INCLUDE_SDRAM_SHORT3
        if(req_need_prechg && !pre_wait) `SDRAM_CMD CMD_PRECHG;   // never together with req_row_hit
`endif
`endif
        if(req_row_hit) begin
            // ROW HIT: 1-cycle DQ setup, then WRITE
            `SDRAM_BA `SDRAM_REQ_BANK;
`ifdef INCLUDE_SDRAM_OVERLAP
            // After an overlapped read: the chip drives DQ until five cycles
            // after its last READ; turn our drivers on in the sixth.
            if (!(enable_dq_read | enable_dq_read_1 | enable_dq_read_2))
`endif
            `SDRAM_GO(ST_WRITE_HIT)
        end else if(req_need_prechg && pre_wait) begin
        end else if(req_need_prechg) begin
            // ROW MISS or DIFFERENT BANK: precharge, then ACT
            `SDRAM_WAIT_FOR(WAIT_RP);
`ifndef INCLUDE_SDRAM_SHORT2
            `SDRAM_CMD CMD_PRECHG;
`endif
            `SDRAM_BA `SDRAM_REQ_PRECHG_BANK;

            row_open_v[trk(req_prechg_bank)] <= 1'b0;
            prechg_return <= 2'd1;
            `SDRAM_GO(ST_PRECHG_WAIT)
        end else begin
            // NO ROW OPEN: normal ACT path
            `SDRAM_GO(ST_WRITE_0)
        end
    end

    ST_REQ_BURST_READ: begin
`ifdef INCLUDE_SDRAM_SHORT2
        `SDRAM_BA addr[24:23];
`ifndef INCLUDE_SDRAM_SHORT3
        if(req_need_prechg && !pre_wait) `SDRAM_CMD CMD_PRECHG;   // never together with req_row_hit
`endif
`endif
        if(req_row_hit) begin
            // ROW HIT: skip precharge+ACT, go directly to READ
            `SDRAM_BA `SDRAM_REQ_BANK;
`ifndef INCLUDE_SDRAM_OVERLAP
            enable_dq_read_toggle <= 0;
`endif
            `SDRAM_GO(ST_READ_2)
        end else if(req_need_prechg && pre_wait) begin
        end else if(req_need_prechg) begin
            // ROW MISS: precharge open bank, then ACT
            `SDRAM_WAIT_FOR(WAIT_RP);
`ifndef INCLUDE_SDRAM_SHORT2
            `SDRAM_CMD CMD_PRECHG;
`endif
            `SDRAM_BA `SDRAM_REQ_PRECHG_BANK;

            row_open_v[trk(req_prechg_bank)] <= 1'b0;
            prechg_return <= 2'd0;
            `SDRAM_GO(ST_PRECHG_WAIT)
        end else begin
            // NO ROW OPEN: normal ACT path
            `SDRAM_GO(ST_READ_0)
        end
    end

    ST_REQ_BURST_WRITE: begin
`ifdef INCLUDE_SDRAM_SHORT2
        `SDRAM_BA addr[24:23];
`ifndef INCLUDE_SDRAM_SHORT3
        if(req_need_prechg && !pre_wait) `SDRAM_CMD CMD_PRECHG;   // never together with req_row_hit
`endif
`endif
        if(req_need_prechg && pre_wait) begin
        end else if(req_need_prechg) begin
            // Precharge open bank before burst ACT
            `SDRAM_WAIT_FOR(WAIT_RP);
`ifndef INCLUDE_SDRAM_SHORT2
            `SDRAM_CMD CMD_PRECHG;
`endif
            `SDRAM_BA `SDRAM_REQ_PRECHG_BANK;

            row_open_v[trk(req_prechg_bank)] <= 1'b0;
            prechg_return <= 2'd2;
            `SDRAM_GO(ST_PRECHG_WAIT)
        end else begin
`ifdef INCLUDE_SDRAM_TIMING
            `SDRAM_BA addr[24:23];
`endif
            `SDRAM_GO(ST_BURSTWR_0)
        end
    end


    // Open-page: wait tRP after precharge, then dispatch
    ST_PRECHG_WAIT: begin
        if(`SDRAM_WAITED(WAIT_RP)) begin
            case(prechg_return)
                2'd0: begin
                    `SDRAM_BA `SDRAM_REQ_BANK;
                    `SDRAM_GO(ST_READ_0)
                end
                2'd1: begin
                    `SDRAM_BA `SDRAM_REQ_BANK;
                    `SDRAM_GO(ST_WRITE_0)
                end
                2'd2: begin
                    `SDRAM_BA addr[24:23];
                    `SDRAM_GO(ST_BURSTWR_0)
                end
                2'd3: `SDRAM_GO(ST_REFRESH_0)
            endcase
        end
    end

    // Open-page: row-hit write DQ setup (1 cycle for tristate turn-on)
    ST_WRITE_HIT: begin

        phy_dq_oe <= 1;
        `SDRAM_GO(ST_WRITE_2)
    end


    ST_WRITE_0: begin
        `SDRAM_WAIT_FOR(WAIT_RCD);

        `SDRAM_CMD_AT CMD_ACT;

        // Track open row (per-bank).  phy_ba is re-driven from addr so a
        // row-crossing resume that lands in a new bank (16MB boundary)
        // activates the correct bank.
        `SDRAM_BA addr[24:23];
        row_open_v[trk(addr[24:23])] <= 1'b1;
        open_row[trk(addr[24:23])] <= addr[22:10];
        open_bank <= addr[24:23];

        `SDRAM_GO(ST_WRITE_1)
    end
    ST_WRITE_1: begin

        if(`SDRAM_WAITED(WAIT_RCD)) begin
            `SDRAM_WAIT_FOR(0);
            phy_dq_oe <= 1;
            `SDRAM_GO(ST_WRITE_2)
        end
    end
    ST_WRITE_2: begin
        `SDRAM_WAIT_FOR(0);

        `SDRAM_CMD_AT CMD_WRITE;
        phy_dq_oe <= 1;
`ifdef INCLUDE_FASTPATH
`ifndef INCLUDE_SDRAM_SHORT
        phy_dq_out <= wr_cur_data[15:0];
`endif
        phy_dqm <= ~wr_cur_strb[1:0];

        // Rolling preload: capture the beat requested by the PREVIOUS
        // WRITE_2's pull into the preload slot (freed by last WRITE_3's
        // shift), and pull the beat after the one in the preload slot.
        // A pull is only needed while at least two beats remain after the
        // current one (the next beat is already preloaded).
        if (pull_inflight) begin
            if (WR_DATA_LATCH) begin
                wx_next_data <= burst_wr_direct_data;
                wx_next_strb <= burst_wr_direct_strb;
            end else begin
`else
        phy_dq_out <= word_data_captured[15:0];
        phy_dqm <= ~word_wstrb_captured[1:0];

        // Rolling preload: capture the beat requested by the PREVIOUS
        // WRITE_2's pull into the preload slot (freed by last WRITE_3's
        // shift), and pull the beat after the one in the preload slot.
        // A pull is only needed while at least two beats remain after the
        // current one (the next beat is already preloaded).
        if (pull_inflight) begin
`endif
                word_data_next_captured <= burst_wr_direct_data;
                word_wstrb_next_captured <= burst_wr_direct_strb;
`ifdef INCLUDE_FASTPATH
            end
`endif
        end
        if (wr_burst_remaining >= 4'd2)
            word_wr_data_next <= 1;
        pull_inflight <= (wr_burst_remaining >= 4'd2);

        `SDRAM_GO(ST_WRITE_3)
    end
    ST_WRITE_3: begin
        `SDRAM_WAIT_FOR(wr_more ? TIMING_WRITE : TIMING_WRITE-1);

        phy_dq_oe <= 1;
`ifdef INCLUDE_FASTPATH
`ifndef INCLUDE_SDRAM_SHORT
        phy_dq_out <= wr_cur_data[31:16];
`endif
        phy_dqm <= ~wr_cur_strb[3:2];
`else
        phy_dq_out <= word_data_captured[31:16];
        phy_dqm <= ~word_wstrb_captured[3:2];
`endif

        if (wr_more) begin
            wr_burst_remaining <= wr_burst_remaining - 4'd1;
            addr <= addr + 2'd2;
            // Shift preload->active: the continuation beat is already in
            // controller registers, so the next BL=2 write issues on the
            // very next cycle — no cross-module pull/capture bubble.
`ifdef INCLUDE_FASTPATH
            if (WR_DATA_LATCH) begin
                wx_data <= wx_next_data;
                wx_strb <= wx_next_strb;
            end else begin
`endif
                word_data_captured <= word_data_next_captured;
                word_wstrb_captured <= word_wstrb_next_captured;
`ifdef INCLUDE_FASTPATH
            end
`endif
            if (wr_row_end) begin
                // Next write would cross SDRAM row boundary.
                // Must finish current write, precharge, activate
                // new row, then continue burst.  Stash the bank being
                // written NOW (pre-increment addr): if the crossing also
                // crosses a 16MB bank boundary, that is the bank the
                // precharge must target, not the new one.
                nr_prechg_bank <= addr[24:23];
                `SDRAM_GO(ST_WRITE_4_NEWROW)
            end else begin
                `SDRAM_GO(ST_WRITE_2)
            end
        end else begin
            `SDRAM_GO(ST_WRITE_4)
        end
    end
    ST_WRITE_4: begin
        phy_dqm <= 2'b00;
        // tWR budget: last data beat lands on the bus one cycle into this
        // state; every precharge that can follow goes through ST_IDLE
        // dispatch (+1 cycle registered cmd) or ST_REQ_* first, so exiting
        // at WAIT_WR still leaves >=1 cycle of tWR margin on the
        // earliest same-bank precharge (refresh precharge-all).  Only
        // ST_WRITE_4_NEWROW issues CMD_PRECHG directly from its own state
        // and keeps the extra cycle.
        if(`SDRAM_WAITED(TIMING_WRITE-1)) begin
            `SDRAM_GO(ST_IDLE)
            word_wr_done <= 1;  // Slave-issued word write committed: pulse so axi_sdram_slave can release bvalid without polling !word_busy across unrelated io_sdram activity (scanout burst_rd, autorefresh, etc.)
        end
    end
    // Row-crossing for burst writes: finish tWR, precharge, activate new row, resume.
    // Crossing banks may enter a bank with a different row still open.
    // Precharge all banks on that rare boundary before the unconditional
    // ACT below. Same-bank crossings retain the single-bank precharge.
    ST_WRITE_4_NEWROW: begin
        phy_dqm <= 2'b00;
        if(`SDRAM_WAITED(TIMING_WRITE-1+1)) begin
            // Precharge the old row, or all banks when entering another bank.
            `SDRAM_CMD CMD_PRECHG;

            `SDRAM_BA nr_prechg_bank;
`ifdef INCLUDE_SDRAM_TIMING
            if (nr_other_bank)
`else
            if ((BANK_ROW_TRACK != 0) && (nr_prechg_bank != addr[24:23]))
`endif
                row_open_v <= 4'd0;
            else
                row_open_v[trk(nr_prechg_bank)] <= 1'b0;
            `SDRAM_WAIT_FOR(TIMING_PRECHARGE-1);
            `SDRAM_GO(ST_WRITE_4_NR_PRECHG)
        end
    end
    ST_WRITE_4_NR_PRECHG: begin
        if(`SDRAM_WAITED(TIMING_PRECHARGE-1)) begin
            // Activate new row (addr already points into it; re-drive
            // phy_ba in case the crossing entered a new bank)

            `SDRAM_BA addr[24:23];
            `SDRAM_CMD CMD_ACT;
            row_open_v[trk(addr[24:23])] <= 1'b1;
            open_row[trk(addr[24:23])] <= addr[22:10];
            open_bank <= addr[24:23];
            `SDRAM_WAIT_FOR(WAIT_RCD);
            `SDRAM_GO(ST_WRITE_4_NR_ACT)
        end
    end
    ST_WRITE_4_NR_ACT: begin

        if(`SDRAM_WAITED(WAIT_RCD)) begin
            `SDRAM_WAIT_FOR(0);
            // The resume beat was already shifted into word_data_captured
            // by ST_WRITE_3 before the crossing.  Complete any outstanding
            // pull here: the slave holds the selected beat stable on
            // burst_wr_direct_* until the next pull, so capturing it during
            // the precharge/activate pause is always safe.
            if (pull_inflight) begin
`ifdef INCLUDE_FASTPATH
                if (WR_DATA_LATCH) begin
                    wx_next_data <= burst_wr_direct_data;
                    wx_next_strb <= burst_wr_direct_strb;
                end else begin
`endif
                    word_data_next_captured <= burst_wr_direct_data;
                    word_wstrb_next_captured <= burst_wr_direct_strb;
`ifdef INCLUDE_FASTPATH
                end
`endif
                pull_inflight <= 0;
            end
            phy_dq_oe <= 1;
            `SDRAM_GO(ST_WRITE_2)
        end
    end


    ST_READ_0: begin
        `SDRAM_WAIT_FOR(WAIT_RCD);

        `SDRAM_CMD_AT CMD_ACT;

        // Track open row (per-bank).  phy_ba is re-driven from addr so a
        // row-crossing resume that lands in a new bank (16MB boundary)
        // activates the correct bank.
        `SDRAM_BA addr[24:23];
        row_open_v[trk(addr[24:23])] <= 1'b1;
        open_row[trk(addr[24:23])] <= addr[22:10];
        open_bank <= addr[24:23];

        `SDRAM_GO(ST_READ_1)
    end
    ST_READ_1: begin

`ifndef INCLUDE_SDRAM_OVERLAP
        enable_dq_read_toggle <= 0;
`endif
        if(`SDRAM_WAITED(WAIT_RCD)) begin
            `SDRAM_WAIT_FOR(0);
            `SDRAM_GO(ST_READ_2)
        end
    end
    ST_READ_2: begin

        `SDRAM_CMD_AT CMD_READ;

        enable_dq_read <= 1;  // First BL=2 data beat

        length <= length - 1'b1;
`ifdef INCLUDE_LINE_WRAP
        if (rd_wrap) addr[4:1] <= addr[4:1] + 4'd1; else
`endif
        addr <= addr + 2'd2;  // BL=2: skip 2 half-word addresses per READ

        // Always go to ST_READ_3 for second BL=2 data beat
        `SDRAM_GO(ST_READ_3)
    end
    ST_READ_3: begin
        // Second BL=2 data beat
        enable_dq_read <= 1;

`ifdef INCLUDE_SDRAM_SHORT3
        if(rd_len_end) begin
`else
        if(length == 0) begin
`endif
            // All READs issued, drain pipeline
            read_newrow <= 0;
`ifdef INCLUDE_SDRAM_OVERLAP
            // A word read needs no drain: precharge two cycles after the last
            // READ still delivers both beats (CL=3, BL=2).
            `SDRAM_GO(word_op ? ST_IDLE : ST_READ_5)
`else
            `SDRAM_GO(ST_READ_5)
`endif
`ifdef INCLUDE_SDRAM_SHORT3
        end else if(rd_row_end) begin
`elsif INCLUDE_LINE_WRAP
        end else if(!rd_wrap && addr[9:0] <= 10'd1) begin
`else
        end else if(addr[9:0] <= 10'd1) begin
`endif
            // Near end of row, need to activate next row
            read_newrow <= 1;
            `SDRAM_GO(ST_READ_5)
        end else begin
            // More READs needed (burst mode)
            `SDRAM_GO(ST_READ_2)
        end
    end
    ST_READ_5: begin
`ifdef INCLUDE_OS30_SDRAM_FAST
        // One more drain cycle when the capture pipeline is a cycle longer.
        if ((FAST_RD_HALF & 2) != 0 && !rd_drain_extra) begin
            rd_drain_extra <= 1;
        end else begin
            rd_drain_extra <= 0;
            `SDRAM_GO(ST_READ_8)
        end
`else
        `SDRAM_GO(ST_READ_8)
`endif
    end
    ST_READ_8: begin
        `SDRAM_GO(ST_READ_9)
    end
    ST_READ_9: begin
        `SDRAM_GO(ST_READ_6)
    end
    ST_READ_6: begin
        if(!read_newrow && !word_op) enable_data_done <= 1;
        `SDRAM_WAIT_FOR(WAIT_RP);

        if(!read_newrow) begin
            // No row crossing: leave row open, return to IDLE
            // (applies to both word and burst reads)
            `SDRAM_GO(ST_IDLE)
        end else begin
            // Row-crossing: precharge and activate next row.  phy_ba still
            // holds the bank of the row being read (set at dispatch or the
            // last ST_READ_0 ACT), which is exactly the precharge target —
            // addr has already advanced and may point into a new bank.
            `SDRAM_CMD CMD_PRECHG;

            // The destination bank can already have a row open, too.
`ifdef INCLUDE_SDRAM_TIMING
            if (rd_other_bank)
`else
            if ((BANK_ROW_TRACK != 0) && (phy_ba != addr[24:23]))
`endif
                row_open_v <= 4'd0;
            else
    row_open_v[trk(`SDRAM_RD_BANK)] <= 1'b0;
            `SDRAM_GO(ST_READ_7)
        end
    end
    ST_READ_7: begin
        if(`SDRAM_WAITED(WAIT_RP)) begin
            if(read_newrow)
                `SDRAM_GO(ST_READ_0)
            else
                `SDRAM_GO(ST_IDLE)
        end
    end

    ST_BURSTWR_0: begin

        `SDRAM_CMD CMD_ACT;
        `SDRAM_GO(ST_BURSTWR_1)
    end
    ST_BURSTWR_1: begin
        `SDRAM_CMD CMD_NOP;
        `SDRAM_GO(ST_BURSTWR_2)
    end
    ST_BURSTWR_2: begin
        `SDRAM_CMD CMD_NOP;
        `SDRAM_GO(ST_BURSTWR_3)
    end
    ST_BURSTWR_3: begin
        burstwr_ready <= 1;

        if(burstwr_strobe) begin

            `SDRAM_CMD CMD_WRITE;
            phy_dq_oe <= 1;
`ifndef INCLUDE_SDRAM_SHORT   // this port is tied off in core_top.v
            phy_dq_out <= burstwr_data;
`endif

            addr <= addr + 1'b1;
        end
        if(burstwr_strobe | burstwr_done) begin
            `SDRAM_GO(ST_BURSTWR_4)
        end
    end
    ST_BURSTWR_4: begin
        `SDRAM_CMD CMD_NOP;
        if (FAST_166) dc <= 0;
        phy_dqm <= 2'b11;  // Mask unwanted second BL=2 data beat
        `SDRAM_GO(ST_BURSTWR_5)
    end
    ST_BURSTWR_5: begin
      // Wait five cycles after WRITE, covering both tWR and tRAS even
      // when the first strobe follows ACT immediately. Count from the
      // write tail so an arbitrarily delayed strobe cannot wrap the timer.
      if (!FAST_166 || dc >= 4'd3) begin
        if (FAST_166) dc <= 0;
        `SDRAM_CMD CMD_PRECHG;

        phy_dqm <= 2'b00;  // Restore DQM for future operations
        row_open_v[trk(addr[24:23])] <= 1'b0;  // Track bank close (burstwr never crosses banks)
        `SDRAM_GO(ST_BURSTWR_6)
      end
    end
    ST_BURSTWR_6: begin
        `SDRAM_CMD CMD_NOP;
        if (!FAST_166 || dc >= TIMING_PRECHARGE-2)
            `SDRAM_GO(ST_BURSTWR_7)
    end
    ST_BURSTWR_7: begin
        `SDRAM_CMD CMD_NOP;
        `SDRAM_GO(ST_IDLE)
    end


    ST_REFRESH_0: begin
        // autorefresh — refresh_pending is decremented by the generator below
        // (state==ST_REFRESH_0 this cycle).
        `SDRAM_CMD_AT CMD_AUTOREF;
        `SDRAM_WAIT_FOR(WAIT_RFC);
        `SDRAM_GO(ST_REFRESH_1)
    end
    ST_REFRESH_1: begin
        if(`SDRAM_WAITED(WAIT_RFC))  begin
            `SDRAM_GO(ST_IDLE)
        end
    end


    // Unencoded state (SEU / marginal state-bit capture): recover instead of
    // parking forever with word_busy stuck high (blank screen + fabric hang).
    // word_busy self-heals at the next dispatch/completion.
    default: `SDRAM_GO(ST_IDLE)

    endcase


    // catch incoming events if fsm is busy
    // Same clock domain - capture directly on pulse
    if(word_wr) begin
        word_wr_queue <= 1;
        word_addr_captured <= word_addr;
        word_data_captured <= word_data;
        word_wstrb_captured <= word_wstrb;
        word_data_next_captured <= word_data_next;
        word_wstrb_next_captured <= word_wstrb_next;
        word_burst_wr_len_captured <= word_burst_wr_len;
`ifdef INCLUDE_FASTPATH
    end else if(word_rd && !rd_bypass) begin
`else
    end else if(word_rd) begin
`endif
        word_rd_queue <= 1;
        word_addr_captured <= word_addr;
        word_burst_len_captured <= word_burst_len;
`ifdef INCLUDE_LINE_WRAP
        word_wrap_captured <= word_burst_wr_len[0];
`endif
    end
    if(burst_rd) begin
        burst_rd_queue <= 1;
        // word_rd/word_wr cover a request pulse landing on this same edge;
        // the *_queue flags cover one already accepted on an earlier edge.
        burst_defer_word <= word_rd | word_wr | word_rd_queue | word_wr_queue;
    end
    if(burstwr) begin
        burstwr_queue <= 1;
    end

    // autorefresh generator
    // every REFRESH_INTERVAL cycles; see the declaration comment for the
    // spec margin.
    refresh_count <= refresh_count + 1'b1;
    if(refresh_count == REFRESH_INTERVAL - 1)
        refresh_count <= 0;
    // A refresh tick (counter wrap) increments the pending count; issuing one
    // in ST_REFRESH_0 decrements it.  Combined into a single assignment so a
    // simultaneous tick+issue nets correctly — the old single flag dropped the
    // second tick in that case.
    refresh_pending <= refresh_pending
                     + ((refresh_count == REFRESH_INTERVAL - 1) ? 3'd1 : 3'd0)
                     - ((state == ST_REFRESH_0) ? 3'd1 : 3'd0);

    if(~reset_n_s) begin
        // reset
        `SDRAM_GO(ST_RESET)
        refresh_count <= 0;
        refresh_pending <= 3'd0;
        word_rd_queue <= 0;
        word_wr_queue <= 0;
        burst_rd_queue <= 0;
        burst_defer_word <= 0;
        burstwr_queue <= 0;
        word_addr_captured <= 0;
        word_data_captured <= 0;
        word_wstrb_captured <= 0;
        word_data_next_captured <= 0;
        word_wstrb_next_captured <= 0;
        word_burst_len_captured <= 0;
        word_burst_wr_len_captured <= 0;
        wr_burst_remaining <= 0;
        pull_inflight <= 0;
`ifndef INCLUDE_SDRAM_SHORT3
        word_q <= 0;
`endif
        word_busy <= 0;
        word_q_valid <= 0;
        word_wr_data_next <= 0;
        word_wr_done <= 0;
        enable_dq_read_toggle <= 0;
        row_open_v <= 4'd0;
        open_bank <= 2'd0;
        prechg_return <= 2'd0;
        req_row_hit <= 0;
        req_need_prechg <= 0;
        req_bank <= 0;
        req_prechg_bank <= 0;
        nr_prechg_bank <= 0;
    end
`ifdef INCLUDE_SDRAM_SHORT3
`ifndef INCLUDE_SDRAM_STATE_COPY
    state  <= ns;
`endif
    // st_req is high in ST_REQ_READ, ST_REQ_WRITE and ST_REQ_BURST_READ. Written out, so that it does not wait for ns.
    st_req <= reset_n_s && ((state == ST_IDLE && refresh_pending == 3'd0 && (burst_rd_queue || word_rd_queue || word_wr_queue || word_rd)) ||
              (st_req && (req_row_hit ? (state == ST_REQ_WRITE) && (enable_dq_read | enable_dq_read_1 | enable_dq_read_2) : req_need_prechg && pre_wait)));
`ifdef CHECK_ST_REQ
    st_req_chk <= (ns == ST_REQ_READ) || (ns == ST_REQ_WRITE) || (ns == ST_REQ_BURST_READ); ns_chk <= ns; chk_on <= 1'b1;
    if (chk_on && (st_req != st_req_chk || state != ns_chk)) begin $display("%%Error: ST_REQ differs, state %0d", state); $finish; end
`endif
    // The command that the next cycle gives. A wait that ends with dc_oh[n] is seen one cycle early in dc_oh[n-1].
    // A pending refresh keeps ST_IDLE, so ref_ok needs no look at the state in the next cycle.
    cmd_at <= CMD_NOP;
    if (n_read0 || n_write0 || (state == ST_WRITE_4_NR_PRECHG && dc_oh[14])) cmd_at <= CMD_ACT;
    if (n_read2)    cmd_at <= CMD_READ;
    if (n_write2)   cmd_at <= CMD_WRITE;
    if (n_refresh0 || ((state == ST_BOOT_1 || state == ST_BOOT_2) && dc_oh[14])) cmd_at <= CMD_AUTOREF;
    if ((state == ST_BOOT_0 && boot_last) || (state == ST_READ_9 && read_newrow) || (state == ST_WRITE_4_NEWROW && dc_oh[14])) cmd_at <= CMD_PRECHG;
    if ((state == ST_BOOT_3 || state == ST_BOOT_4) && dc_oh[14]) cmd_at <= CMD_LMR;
    ref_ok  <= (state == ST_IDLE) && (refresh_pending != 3'd0) && !row_young[1] && !ref_ok;
    ref_pre <= (state == ST_IDLE) && (refresh_pending != 3'd0) && !row_young[1] && !ref_ok && (row_open_v != 4'd0);
    cmd     <= ((st_req && req_need_prechg && !row_young[0]) || ref_pre) ? (cmd_at & CMD_PRECHG) : cmd_at;
    oe_at   <= n_writehit || n_write2 || n_write3 ||
               ((state == ST_WRITE_1 || state == ST_WRITE_4_NR_ACT) && dc_oh[14]);
    phy_dq_oe <= oe_at;
`ifdef INCLUDE_TIMING_158
    dqm_at  <= n_write2 || n_write3;     // the mask's own copy of the state: one gate in front of the pin register
    phy_dqm <= dqm_at ? ~(hi_at ? wr_cur_strb[3:2] : wr_cur_strb[1:0]) : 2'b00;
`else
    phy_dqm <= (state == ST_WRITE_2) ? ~wr_cur_strb[1:0] : (state == ST_WRITE_3) ? ~wr_cur_strb[3:2] : 2'b00;
`endif
    // The mode register values wait in addr, so the pins need no path of their own for them.
    if (state == ST_BOOT_2) addr <= {2'b00, 13'b000000_011_0_001, 10'd0};
    if (state == ST_BOOT_3 && `SDRAM_WAITED(TIMING_AUTOREFRESH-1)) addr <= {2'b10, 13'b00000_010_00_000, 10'd0};
    phy_ba <= ba_old_at ? rd_bank : addr[24:23];
    ba_old_at <= (state == ST_WRITE_4_NEWROW) || (state == ST_READ_9);   // looked at only when a PRECHG leaves
    hi_at    <= n_write3;
    a_row_at <= n_read0 || n_write0 || (state == ST_WRITE_4_NR_PRECHG);
    a_col_at <= n_write2 || n_read2;
    a10_at   <= (state == ST_IDLE && refresh_pending != 3'd0) || (state == ST_BOOT_0) || (state == ST_WRITE_4_NEWROW && nr_other_bank && !dc_oh[15]) || (state == ST_READ_9 && rd_other_bank);
`endif
end

`ifdef INCLUDE_OS30_SDRAM_FAST
generate if (FAST_CLKOUT != 0) begin : g_clk_ddio
`ifdef ALTERA_RESERVED_QIS
    altddio_out #(
        .width                 (1),
        .intended_device_family("Cyclone V"),
        .extend_oe_disable     ("OFF"),
        .invert_output         ("OFF"),
        .lpm_hint              ("UNUSED"),
        .lpm_type              ("altddio_out"),
        .oe_reg                ("UNREGISTERED"),
        .power_up_high         ("OFF")
    ) u_clk_ddio_out (
        .datain_h  ((FAST_CLKOUT == 2) ? 1'b0 : 1'b1),
        .datain_l  ((FAST_CLKOUT == 2) ? 1'b1 : 1'b0),
        .outclock  ((FAST_CLKOUT == 2) ? controller_clk : chip_clk),
        .dataout   (phy_clk),
        .aclr      (1'b0),
        .aset      (1'b0),
        .oe        (1'b1),
        .outclocken(1'b1),
        .sclr      (1'b0),
        .sset      (1'b0)
    );
`else
    assign phy_clk = (FAST_CLKOUT == 2) ? ~controller_clk : chip_clk;
`endif
end else begin : g_clk_direct
    assign phy_clk = chip_clk;
end endgenerate
`else
assign phy_clk = chip_clk;
`endif


// Decode address sources independently from command-valid and delay counters.
// Only address-bearing commands consume these pins; NOP/AUTOREF ignore them.
// PRECHARGE consumes only A10. Its bank selection remains unchanged.
`ifdef INCLUDE_SDRAM_SHORT2
// Timing only: outside a command the chip ignores these pins, and READ and WRITE
// ignore A11 and A12, so each pin only chooses between its row and its column bit.
// A10 is exact in every state. ST_RESET clears addr, so it is 0 while the mode registers are loaded.
`ifdef INCLUDE_SDRAM_SHORT3
always @(posedge controller_clk) begin
    phy_a <= {addr[22:21], a10_at || (a_row_at && addr[20]),
              a_col_at ? addr[9:0] : addr[19:10]};
end
`else
wire a_col = (state == ST_WRITE_2) || (state == ST_READ_2) || (state == ST_BURSTWR_3);
wire a_row = (state == ST_WRITE_0) || (state == ST_WRITE_4_NR_PRECHG) || (state == ST_READ_0) || (state == ST_BURSTWR_0);
always @(posedge controller_clk) begin
    phy_a <= {addr[22:21], 1'b0, addr[19:10]};
    if (a_col) phy_a[9:0] <= addr[9:0];
    phy_a[10] <= (state == ST_BOOT_0) || (state == ST_IDLE) || (a_row && addr[20]) ||
                 (state == ST_WRITE_4_NEWROW && nr_other_bank) || (state == ST_READ_6 && rd_other_bank);
    if (state == ST_BOOT_3) begin phy_a[5:4] <= 2'b11; phy_a[0] <= 1'b1; end
    if (state == ST_BOOT_4) phy_a[6] <= 1'b1;
end
`endif
`else
always @(posedge controller_clk) begin
    case (state)
        ST_BOOT_0, ST_IDLE: phy_a <= 13'h400;
        ST_BOOT_3: phy_a <= 13'b000000_011_0_001;
        ST_BOOT_4: phy_a <= 13'b00000_010_00_000;
        ST_WRITE_0, ST_WRITE_4_NR_PRECHG, ST_READ_0, ST_BURSTWR_0:
            phy_a <= addr[22:10];
        ST_WRITE_2, ST_READ_2, ST_BURSTWR_3:
            phy_a <= {3'd0, addr[9:0]};
        ST_WRITE_4_NEWROW:
`ifdef INCLUDE_SDRAM_TIMING
            phy_a <= {2'd0, nr_other_bank, 10'd0};
`else
            phy_a <= {2'd0, ((BANK_ROW_TRACK != 0) &&
                            (nr_prechg_bank != addr[24:23])), 10'd0};
`endif
        ST_READ_6:
`ifdef INCLUDE_SDRAM_TIMING
            phy_a <= {2'd0, rd_other_bank, 10'd0};
`else
            phy_a <= {2'd0, ((BANK_ROW_TRACK != 0) &&
                            (phy_ba != addr[24:23])), 10'd0};
`endif
        default: phy_a <= 13'd0;
    endcase
end
`endif

endmodule
