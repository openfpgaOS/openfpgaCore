// SPDX-License-Identifier: Apache-2.0
// Compact os30 audio mixer from the retained Quake2 release (release/os30-
// quake2), the platform base of the deployed Half-Life core: a scheduled
// position ALU and RAM-backed snapshots replace duplicated registers.
// Ports, voices, formats, loops, ramps, groups and processing match the
// full mixer, including /4 mix-down. All Pocket variants may select
// INCLUDE_AUDIO_MIXER_BANK for one immutable PCM line per voice.
module audio_mixer (
    input wire clk,
    input wire reset_n,

    // Global enable (from MIXER_CTRL MMIO).
    input wire mixer_enable,

    // ------- Voice-table write port (flat MMIO from axi_periph_slave) -------
    // The new flat scheme encodes the voice index in the MMIO address itself.
    // axi_periph_slave decodes addr[10:6] → voice_sel and addr[5:2] → field
    // and pulses voice_wr for one cycle.  No SEL latch state means main
    // thread + ISR can write different voices without race or guard CSRs.
    input wire        voice_wr,
    output wire       voice_wr_ready, // reserve space before a POS/VOL pulse
    input wire [3:0]  voice_field,
    input wire [4:0]  voice_sel,
    input wire [4:0]  voice_sel_rd,    // pos_latch readback select (registered read, 1-cycle latency)
    input wire [31:0] voice_wdata,

    // ------- Group + master volume composition (HW) ----------------
    // Voice's per-channel vol_target is composed in S_WR_VOL with the
    // voice's group volume and the global master volume before the
    // existing per-channel ramp.  Apps write group_vol/master_vol once
    // per change instead of walking 32 voices in firmware.
    //
    // voice_group_packed: 32 voices × 2-bit group index packed LSB-first.
    //                     voice i's group = voice_group_packed[i*2 +: 2]
    input wire  [7:0] master_vol,
    input wire  [7:0] group_vol_0,
    input wire  [7:0] group_vol_1,
    input wire  [7:0] group_vol_2,
    input wire  [7:0] group_vol_3,
    input wire [63:0] voice_group_packed,

    // ------- AXI4 read master → SDRAM arbiter (M3) --------
    // Read-only, 32-bit data, single-beat bursts (ARLEN=0).
    output reg         m_arvalid,
    input  wire        m_arready,
    output reg  [31:0] m_araddr,
    output reg  [7:0]  m_arlen,
    input  wire        m_rvalid,
    input  wire [31:0] m_rdata,
    input  wire [1:0]  m_rresp,
    input  wire        m_rlast,
    output reg         m_rready,

    // ------- Audio FIFO write (into audio_output's dcfifo) --------
    output reg         sample_wr,
    output reg  [31:0] sample_data,  // {left[15:0], right[15:0]}
    input  wire [9:0]  fifo_level,

    // ------- Status + IRQ ----------------------------------------
    output wire [21:0] pos_readback,
    input  wire        irq_clear_wr,
    input  wire [31:0] irq_clear,
    output reg  [31:0] voice_end_pending,
    output wire        voice_end_irq,

    // ------- Status outputs ---------------------------------------
    // voice_active_mask is used by firmware to see which voices the HW
    // mixer still considers active.  (The former active_count /
    // last_sample_data / sample_count diagnostic ports were removed —
    // they were tied to zero and unconnected at every instantiation.)
    output wire [31:0] voice_active_mask
);

// ============================================================
// Packed MMIO voice-field indices
// ============================================================
localparam VTBL_ADDR       = 4'd0;
localparam VTBL_LEN        = 4'd1;
localparam VTBL_RATE       = 4'd2;
localparam VTBL_CTRL       = 4'd3;
localparam VTBL_POS_INT    = 4'd4;
localparam VTBL_POS_FRAC   = 4'd5;
localparam VTBL_VOL_LR     = 4'd6;
localparam VTBL_LOOP_END   = 4'd7;
localparam VTBL_LOOP_START = 4'd8;
localparam VTBL_VOL_TARGET = 4'd9;
localparam VTBL_VOL_RATE   = 4'd10;
localparam VTBL_WPTR       = 4'd11;  // stream-mode producer write pointer (sample/pair index)

// Stream mode (ctrl[3]): the voice is a FIFO fed by the CPU.  The FSM
// refuses to fetch or advance past the published write pointer; below
// STREAM_LOW pairs of backlog it fades the voice toward 0 via the
// existing volume ramp (click-free), and below STREAM_FLOOR it holds
// position in silence until the CPU advances WPTR — so a stalled
// producer (CPU blocked in an SD read) yields ramped silence + seamless
// resume instead of replaying stale ring contents forever.
// STREAM_FLOOR=4 is safe for rates up to 2.0 (firmware clamps).
//
// STREAM-MODE CONTRACT (firmware must honor; nothing enforces it here):
// the backlog math wraps at LENGTH while the advance path wraps at
// LOOP_END back to LOOP_START, so a stream voice MUST be configured
// with loop_start == 0 and loop_end == length == ring size (and
// wptr < length, pos < length).  Any other loop window makes avail
// overestimate the backlog after a wrap and the FSM could fetch past
// WPTR — the exact bug class this mode exists to eliminate.
localparam [21:0] STREAM_LOW   = 22'd256;
localparam [21:0] STREAM_FLOOR = 22'd4;

/* =================================================================
 * Voice table backing store.
 *
 * Keep the hardware in two packed memories instead of many
 * tiny 32xN field memories.  The field-split version reduced logical
 * bits but forced Quartus to spend one RAM block per tiny field on
 * Cyclone V, which made both M10K and LAB packing pressure worse.
 *
 *   vtbl_cpu: CPU-written fields, FSM read-only.
 *   vtbl_fsm: 128x32, four-word stride for the three mutable fields,
 *             FSM read/write plus queued CPU writes for retrigger/start state.
 * ================================================================= */
reg  [8:0]  vtbl_a_addr;
// Committed values remain stable through the following RAM write edge;
// use the registered field address instead of duplicating22 data registers.
wire [31:0] vtbl_a_data = vtbl_a_addr[1:0] == 2'd2 ? {16'd0,cur_vol_r,cur_vol_l} :
                         vtbl_a_addr[1:0] == 2'd1 ? {16'd0,cur_pos_frac} : {10'd0,cur_pos_int};
reg         vtbl_a_wr;
wire [31:0] vtbl_a_q;

wire [31:0] vtbl_cpu_q;
wire [31:0] vtbl_fsm_q;

`ifdef INCLUDE_AUDIO_MIXER_BANK
// Only the position and gain states consume this port.
assign vtbl_a_q = vtbl_fsm_q;
`else
wire is_fsm_field =
    (vtbl_a_addr[3:0] == VTBL_POS_INT)  ||
    (vtbl_a_addr[3:0] == VTBL_POS_FRAC) ||
    (vtbl_a_addr[3:0] == VTBL_VOL_LR);

assign vtbl_a_q = is_fsm_field ? vtbl_fsm_q : vtbl_cpu_q;
`endif
wire [8:0]  vtbl_b_addr = {voice_sel, voice_field};
wire [31:0] vtbl_b_data = voice_wdata;
wire        is_cpu_field =
    (voice_field == VTBL_ADDR)       ||
    (voice_field == VTBL_LEN)        ||
    (voice_field == VTBL_RATE)       ||
    (voice_field == VTBL_CTRL)       ||
    (voice_field == VTBL_LOOP_END)   ||
    (voice_field == VTBL_LOOP_START) ||
    (voice_field == VTBL_VOL_TARGET) ||
    (voice_field == VTBL_VOL_RATE)   ||
    /* WPTR MUST stay on the immediate path, never in cpu_fsm_q: queued
     * writes force-clear the voice's active bit until the queue drains
     * (see voice_active logic below), which would glitch the stream
     * voice inactive on EVERY ring refill.  Immediate is safe: the FSM
     * reads WPTR once per 48 kHz pass and a one-pass-stale value only
     * delays resume by one sample period. */
    (voice_field == VTBL_WPTR);
wire        vtbl_cpu_b_wr = voice_wr && is_cpu_field;

/* MIX_VOICE_POS_WR (VTBL_POS_INT) and MIX_VOICE_VOL_LR (VTBL_VOL_LR)
 * both target FSM-owned state.  Queue those CPU writes and drain them
 * only from S_IDLE.  That keeps CPU note-on/retrigger writes from
 * racing the mixer FSM's POS_INT/POS_FRAC/VOL_LR commits.
 *
 * VOL_LR was previously NOT routed at all — `is_cpu_field` listed
 * only CPU fields, and POS_INT was the only FSM-owned field with a
 * bypass.  Result: program_voice_play's `MIX_VOICE_VOL_LR=0`
 * to start a voice silent was silently dropped, leaving stale vol_lr
 * from the previous occupant of the slot.  On heavy slot turnover
 * (high MIDI notes, rapid retriggers) the new voice's first samples
 * were scaled by the leftover vol_lr — sample-level discontinuity,
 * audible as random crackle exclusively at high pitch where slot
 * reuse is frequent. */
wire        cpu_pos_wr    = voice_wr && (voice_field == VTBL_POS_INT);
wire        cpu_vol_lr_wr = voice_wr && (voice_field == VTBL_VOL_LR);
wire        cpu_fsm_wr    = cpu_pos_wr || cpu_vol_lr_wr;
localparam CPU_FSM_Q_DEPTH  = 64;
localparam CPU_FSM_Q_ADDR_W = 6;
localparam CPU_FSM_Q_DATA_W = 28;
localparam [CPU_FSM_Q_ADDR_W:0] CPU_FSM_Q_COUNT_DEPTH = CPU_FSM_Q_DEPTH;
(* ramstyle = "no_rw_check" *) reg [CPU_FSM_Q_DATA_W-1:0] cpu_fsm_q_mem [0:CPU_FSM_Q_DEPTH-1];
reg [CPU_FSM_Q_ADDR_W-1:0] cpu_fsm_q_wr_ptr;
reg [CPU_FSM_Q_ADDR_W-1:0] cpu_fsm_q_rd_ptr;
reg [CPU_FSM_Q_ADDR_W:0]   cpu_fsm_q_count;

wire cpu_fsm_q_empty = (cpu_fsm_q_count == {CPU_FSM_Q_ADDR_W+1{1'b0}});
wire cpu_fsm_q_full  = (cpu_fsm_q_count == CPU_FSM_Q_COUNT_DEPTH);
reg cpu_fsm_q_new; always @(posedge clk) cpu_fsm_q_new <= cpu_fsm_q_push;
wire cpu_fsm_q_drain = (state == S_IDLE) && !cpu_fsm_q_empty && !cpu_fsm_q_new;
assign voice_wr_ready = !cpu_fsm_q_full || cpu_fsm_q_drain;
wire cpu_fsm_q_push;
assign cpu_fsm_q_push  = cpu_fsm_wr && voice_wr_ready;
reg [CPU_FSM_Q_DATA_W-1:0] cpu_fsm_q_front;
always @(posedge clk) cpu_fsm_q_front <= cpu_fsm_q_mem[cpu_fsm_q_rd_ptr + {{CPU_FSM_Q_ADDR_W-1{1'b0}}, cpu_fsm_q_drain}];
wire [4:0]  cpu_fsm_commit_voice   = cpu_fsm_q_front[27:23];
wire        cpu_fsm_commit_is_vol  = cpu_fsm_q_front[22];
wire [21:0] cpu_fsm_commit_payload = cpu_fsm_q_front[21:0];
wire [3:0]  cpu_fsm_commit_field   = cpu_fsm_commit_is_vol ? VTBL_VOL_LR : VTBL_POS_INT;
wire [8:0]  cpu_fsm_commit_addr    = {cpu_fsm_commit_voice, cpu_fsm_commit_field};
wire [31:0] cpu_fsm_commit_data    =
    cpu_fsm_commit_is_vol ? {16'd0, cpu_fsm_commit_payload[15:0]}
                          : {10'd0, cpu_fsm_commit_payload};
wire        vtbl_fsm_wren_a = cpu_fsm_q_drain ? 1'b1 : vtbl_a_wr;
wire [8:0]  vtbl_fsm_addr_a = cpu_fsm_q_drain ? cpu_fsm_commit_addr : vtbl_a_addr;
wire [31:0] vtbl_fsm_data_a = cpu_fsm_q_drain ? cpu_fsm_commit_data : vtbl_a_data;

always @(posedge clk) begin
    if (!reset_n) begin
        cpu_fsm_q_wr_ptr   <= {CPU_FSM_Q_ADDR_W{1'b0}};
        cpu_fsm_q_rd_ptr   <= {CPU_FSM_Q_ADDR_W{1'b0}};
        cpu_fsm_q_count    <= {CPU_FSM_Q_ADDR_W+1{1'b0}};
    end else begin
        if (cpu_fsm_q_push) begin
            cpu_fsm_q_mem[cpu_fsm_q_wr_ptr] <= {
                voice_sel,
                cpu_vol_lr_wr,
                cpu_vol_lr_wr ? {6'd0, voice_wdata[15:0]} : voice_wdata[21:0]
            };
            cpu_fsm_q_wr_ptr <= cpu_fsm_q_wr_ptr + {{CPU_FSM_Q_ADDR_W-1{1'b0}}, 1'b1};
        end

        if (cpu_fsm_q_drain)
            cpu_fsm_q_rd_ptr <= cpu_fsm_q_rd_ptr + {{CPU_FSM_Q_ADDR_W-1{1'b0}}, 1'b1};

        case ({cpu_fsm_q_push, cpu_fsm_q_drain})
            2'b10: cpu_fsm_q_count <= cpu_fsm_q_count + {{CPU_FSM_Q_ADDR_W{1'b0}}, 1'b1};
            2'b01: cpu_fsm_q_count <= cpu_fsm_q_count - {{CPU_FSM_Q_ADDR_W{1'b0}}, 1'b1};
            default: cpu_fsm_q_count <= cpu_fsm_q_count;
        endcase
    end
end

// OS30 (Pocket Quake/Quake2): MIXER_LITE halves the voice count 32->16.
// The CPU table shrinks 512->256 words and the mutable table 128->64 words.
// The MMIO port widths (voice_sel[4:0], 32-bit masks) are
// unchanged so axi_periph_slave's contract is identical; only voices 0-15
// are functional (the per-sample FSM loop bound below stops at 15) and the
// firmware uses only those slots in lite builds.  Default (macro undefined)
// keeps the full 32-voice CPU table.
`ifdef MIXER_LITE
reg [31:0] vtbl_cpu_mem [0:255] /*verilator public_flat_rw*/;
`else
reg [31:0] vtbl_cpu_mem [0:511] /*verilator public_flat_rw*/;
`endif
always @(posedge clk) begin
    if (vtbl_cpu_b_wr)
        vtbl_cpu_mem[vtbl_b_addr] <= vtbl_b_data;
end
`ifdef INCLUDE_AUDIO_MIXER_BANK
// Explicit synchronous read. Repeat LEN when the stream/loop pipeline
// needs it over several states. The CPU port has write-first behaviour.
reg [3:0] cpu_rd_field;
always @* begin
    case (state)
        S_START_SAMPLE: cpu_rd_field = VTBL_CTRL;
        S_RD_BASE_W: cpu_rd_field = VTBL_VOL_RATE;
        S_RD_VOL_RATE: cpu_rd_field = VTBL_LOOP_END;
        S_RD_LOOP_END: cpu_rd_field = VTBL_LOOP_START;
        S_RD_LSTART_W: cpu_rd_field = cur_stream ? VTBL_WPTR : VTBL_LEN;
        S_FETCH_TAP0_CALC, S_FETCH_TAP0_R: cpu_rd_field = VTBL_ADDR;
        S_LERP_MIX: cpu_rd_field = VTBL_RATE;
        S_RAMP_STEP: cpu_rd_field = VTBL_VOL_TARGET;
        default: cpu_rd_field = VTBL_LEN;
    endcase
end
wire [8:0] cpu_rd_index = {cur_voice,cpu_rd_field};
reg [31:0] cpu_read_q;
reg cpu_forward;
reg [31:0] cpu_wdata_r;
always @(posedge clk) begin
    cpu_read_q <= vtbl_cpu_mem[cpu_rd_index];
    cpu_forward <= vtbl_cpu_b_wr && vtbl_b_addr == cpu_rd_index;
    cpu_wdata_r <= vtbl_b_data;
end
assign vtbl_cpu_q = cpu_forward ? cpu_wdata_r : cpu_read_q;

// A voice owns eight 32-bit sample words. The unused fourth word of its
// mutable record holds the physical SDRAM tag. Both RAMs read in one cycle.
// The FSM and queued CPU writes never use the write port during tag commit.
localparam S_LINE_FILL = 6'd44, S_LINE_TAG = 6'd45;
reg [2:0] fill_index;
reg line_allowed, line_hit, line_cancel;
reg [31:0] line_valid;
reg line_use;
wire line_write = state == S_LINE_FILL && m_rvalid && m_rready;
wire tag_write = state == S_LINE_TAG && !line_cancel && !cur_cancel;
wire invalidate = voice_wr && (voice_field == VTBL_CTRL ||
                               voice_field == VTBL_ADDR || voice_field == VTBL_POS_INT);
wire invalidate_self = invalidate && voice_sel == cur_voice;
wire line_cross = burst_mode_2beat && (&tap_byte_addr[4:2]);
wire can_use_line = line_allowed && !line_cross && !burst_mode_seam &&
                    !line_cancel && !invalidate_self;

// Invalidate on any rebinding, even if the new bank reuses the old address.
// Drain outstanding reads, but never publish a partial or superseded fill.
always @(posedge clk) begin
    if (!reset_n) begin
        line_valid <= 32'd0;
        line_cancel <= 1'b0;
    end else begin
        if (state == S_START_SAMPLE)
            line_cancel <= 1'b0;
        else if (invalidate_self || (line_write &&
                 (m_rresp != 2'b00 || m_rlast != (fill_index == 3'd7))))
            line_cancel <= 1'b1;
        if (line_write) line_valid[cur_voice] <= 1'b0;
        if (tag_write) line_valid[cur_voice] <= 1'b1;
        if (invalidate) line_valid[voice_sel] <= 1'b0;
    end
end

wire [6:0] slot_write = tag_write ? {cur_voice, 2'b11} :
                        {vtbl_fsm_addr_a[8:4], vtbl_fsm_addr_a[1:0]};
wire [31:0] slot_data = tag_write ? {11'd0, tap_byte_addr[25:5]} : vtbl_fsm_data_a;
wire [1:0] slot_read = state == S_CHECK_ACTIVE ? 2'd0 :
                       state == S_RD_POS_W ? 2'd1 : state == S_RD_BASE ? 2'd2 : 2'd3;
wire [2:0] sample_word = tap_byte_addr[4:2];
wire [2:0] next_word = state == S_FETCH_TAP0_R ? sample_word + 1'b1 : sample_word;
(* ramstyle = "M10K, no_rw_check" *) reg [31:0] vtbl_fsm_mem [0:127] /*verilator public_flat_rw*/;
(* ramstyle = "M10K, no_rw_check" *) reg [31:0] pcm [0:255];
reg [31:0] table_result, line_q;
always @(posedge clk) begin
    if (tag_write || vtbl_fsm_wren_a) vtbl_fsm_mem[slot_write] <= slot_data;
    if (line_write) pcm[{cur_voice, fill_index}] <= m_rdata;
    table_result <= vtbl_fsm_mem[{cur_voice, slot_read}];
    line_q <= pcm[{cur_voice, next_word}];
end
assign vtbl_fsm_q = table_result;
wire [31:0] tap_data = line_use ? line_q : m_rdata;
wire draining_line = state == S_LINE_FILL;
`else
assign vtbl_cpu_q = vtbl_cpu_mem[vtbl_a_addr];

// Only POS_INT (4), POS_FRAC (5), and VOL_LR (6) live here. Their low
// two field bits are unique, so the internal four-word stride preserves
// every voice/field while reducing the full mixer from two M10Ks to one.
// Keep the external addresses and queued CPU-write ordering unchanged.
wire [6:0] vtbl_fsm_wr_index = {vtbl_fsm_addr_a[8:4], vtbl_fsm_addr_a[1:0]};
wire [6:0] vtbl_fsm_rd_index = {vtbl_a_addr[8:4], vtbl_a_addr[1:0]};
`ifdef MIXER_LITE
reg [31:0] vtbl_fsm_mem [0:63] /*verilator public_flat_rw*/;
`else
reg [31:0] vtbl_fsm_mem [0:127] /*verilator public_flat_rw*/;
`endif
always @(posedge clk) begin
    if (vtbl_fsm_wren_a)
        vtbl_fsm_mem[vtbl_fsm_wr_index] <= vtbl_fsm_data_a;
end
assign vtbl_fsm_q = vtbl_fsm_mem[vtbl_fsm_rd_index];
wire line_use = 1'b0;
wire draining_line = 1'b0;
wire [31:0] tap_data = m_rdata;
`endif

// Shadow active bit — updated when CPU writes CTRL (bit 0), or when
// the FSM retires a one-shot voice (voice_end_clear_mask pulses high
// for one cycle with bit `cur_voice` set).  CTRL active writes are
// deferred until queued POS/VOL writes have drained so note-on starts
// with a coherent position/current-volume tuple.
reg [31:0] voice_active;
reg [31:0] voice_start_pending;
// Clear and IRQ-set are the same one-cycle end event. Decode the current
// voice once; cur_voice remains stable through the following NEXT_VOICE edge.
reg voice_end_event;
wire [31:0] voice_end_clear_mask = voice_end_event ? (32'd1 << cur_voice) : 32'd0;
always @(posedge clk) begin
    if (!reset_n) begin
        voice_active <= 32'd0;
        voice_start_pending <= 32'd0;
    end else begin
        // Start from "clear any bits the FSM flagged this cycle".
        reg [31:0] next_active;
        reg [31:0] next_pending;
        next_active = voice_active & ~voice_end_clear_mask;
        next_pending = voice_start_pending;

        // A CPU write to FSM-owned start state is part of a re-arm /
        // retrigger sequence.  Keep the voice silent until the queued
        // write is applied and the following CTRL active write commits.
        if (cpu_fsm_wr)
            next_active[voice_sel] = 1'b0;

        if (voice_wr && voice_field == VTBL_CTRL) begin
            if (voice_wdata[0])
                next_pending[voice_sel] = 1'b1;
            else begin
                next_active[voice_sel] = 1'b0;
                next_pending[voice_sel] = 1'b0;
            end
        end

        if (cpu_fsm_q_empty && !cpu_fsm_wr) begin
            next_active = next_active | next_pending;
            next_pending = 32'd0;
        end

        voice_active <= next_active;
        voice_start_pending <= next_pending;
    end
end

assign voice_end_irq = |voice_end_pending;

assign voice_active_mask = voice_active;

// Position readback — per-voice snapshot bank for CPU MMIO reads.
//
// SYNCHRONOUS read (MLAB) by design: voice_sel_rd derives from the
// periph's REGISTERED req_addr, and the read FSM routes mixer reads
// through an extra S_PERIPH_RD_LATCH state — so the select is stable
// for two full cycles before periph_rd_data_r captures.  The free-
// running registered read below lands one cycle in, with a cycle of
// margin (tb_axi_periph's pos_read_registered_boundary test pins this
// contract, including back-to-back different-voice reads).  An async
// read here would burn ~700 FFs + a 32:1 mux for slack we already have.
//
// INTEGRATION CONTRACT: this register is the ONLY stage allowed on the
// select-dependent path.  core_top/emu must wire pos_readback straight
// to the periph's mix_pos_readback port — adding a boundary register
// there consumes the margin cycle and every MIX_VOICE_POS read returns
// the PREVIOUS transaction's voice index (shipped broken 2026-06-06..09).
// OS30 MIXER_LITE: pos_latch readback array tracks the active voice count.
`ifdef MIXER_LITE
(* ramstyle = "MLAB" *) reg [21:0] pos_latch [0:15];
`else
(* ramstyle = "M10K" *) reg [21:0] pos_latch [0:31];
`endif
reg [21:0] pos_readback_r;
always @(posedge clk)
    pos_readback_r <= pos_latch[voice_sel_rd];
assign pos_readback = pos_readback_r;

// Voice-end IRQ pending with W1C (write-one-to-clear) support.
wire [31:0] voice_end_set_mask = voice_end_clear_mask;
always @(posedge clk) begin
    if (!reset_n)
        voice_end_pending <= 32'd0;
    else begin
        voice_end_pending <= (voice_end_pending | voice_end_set_mask)
                           & (irq_clear_wr ? ~irq_clear : 32'hFFFFFFFF);
    end
end

// ============================================================
// Group × master pre-composition (PIPELINED)
// ============================================================
// gxm_<g>_r = (group_vol[g] * master_vol) >> 8, registered.
//
// Why registered, not combinational: master_vol/group_vol drive the
// per-voice S_WR_VOL composition (raw × gxm), which then feeds the
// vol-ramp logic and the current-volume write.  When gxm was a wire,
// the chain was: master_vol_reg → MULT1 → 4-way MUX → MULT2 → ramp →
// storage write control — 21 ns combinational, blowing the 10 ns budget by
// 7 ns (Quartus STA mp_ram general[0]: -7.64 ns slack).
//
// Registering gxm splits MULT1 into its own cycle.  Adds 1 cycle of
// latency on master/group volume CHANGES — invisible at 100 MHz vs.
// the ms-scale rate at which apps actually fade volume.
//
// >>8 keeps the result 8-bit; the per-voice multiply against vol_target
// gives 16 bits, then >>8 again gives 8-bit final.  Total attenuation
// is (target/255 × group/255 × master/255) ≈ (t × g × m) / 65536, off
// by ~0.78% from a pure ratio — imperceptible on an 8-bit PCM target.
reg [1:0] gain_group; reg [7:0] gain_vol; reg [7:0] cur_gxm_r;
always @(posedge clk) begin
    gain_group <= voice_group_packed[cur_voice * 2 +: 2];
    case (gain_group) 2'd0: gain_vol <= group_vol_0; 2'd1: gain_vol <= group_vol_1; 2'd2: gain_vol <= group_vol_2; default: gain_vol <= group_vol_3; endcase
    cur_gxm_r <= ({8'd0, gain_vol} * {8'd0, master_vol}) >> 8;
end

// ============================================================
// Sample extraction / address helpers
// ============================================================
function signed [15:0] extract_sample16;
    input [31:0] word;
    input        low_half;   // 0 = lo word, 1 = hi word
    begin
        extract_sample16 = low_half ? $signed(word[31:16])
                                    : $signed(word[15:0]);
    end
endfunction

// Compute the SDRAM byte address for sample index `idx` given the
// voice's absolute SDRAM byte address and its stereo flag.  Stride:
// 2 bytes mono, 4 bytes stereo (L+R 16-bit interleaved).
function [31:0] sample_byte_addr;
    input [31:0] vbase;
    input [21:0] idx;
    input        stereo;
    begin
        sample_byte_addr = vbase + (stereo ? {8'd0, idx, 2'b00}    // idx * 4
                                           : {9'd0, idx, 1'b0});   // idx * 2
    end
endfunction

// Word-align an SDRAM byte address to a 4-byte fetch.  The returned
// low bit tells us which 16-bit half inside the fetched word holds
// the sample.  For stereo mono-interleaved, bit 1 of the byte
// address picks L vs R within the 32-bit word.
function [31:0] word_aligned;
    input [31:0] byte_addr;
    begin
        word_aligned = byte_addr & 32'hFFFFFFFC;
    end
endfunction

// ============================================================
// FSM
// ============================================================
localparam S_IDLE           = 5'd0;
localparam S_START_SAMPLE   = 5'd1;   // begin a new stereo-out sample period
localparam S_ADV_COMPUTE    = 5'd2;
localparam S_RD_CTRL_W      = 5'd3;
localparam S_CHECK_ACTIVE   = 5'd4;
localparam S_FETCH_TAP1_NXT_CALC = 5'd5;
localparam S_RD_POS_W       = 5'd6;
localparam S_RD_BASE        = 5'd7;
localparam S_RD_BASE_W      = 5'd8;
localparam S_RD_RATE_W      = 5'd10;
localparam S_FETCH_SEAM_R   = 5'd11;  // receive tap1 fetched from cur_loop_start
localparam S_RD_LEN_W       = 5'd12;
localparam S_RD_LOOP_END    = 5'd13;  // captures LOOP_END (does NOT read volume)
localparam S_RD_VOL_W       = 5'd14;
localparam S_FETCH_TAP0_CALC = 5'd29;  // register byte addr (adder cycle)
localparam S_FETCH_TAP0_AR  = 5'd15;    // drive m_araddr from registered addr
localparam S_FETCH_TAP0_R   = 5'd16;
localparam S_WR_VOL_RAMP     = 5'd31;   // register ramp_step output
localparam S_FETCH_SEAM_AR  = 5'd30;  // issue tap1 fetch at cur_loop_start
localparam S_RD_VOL_RATE    = 5'd17;  // capture VOL_RATE field
localparam S_FETCH_TAP1_R   = 5'd18;
localparam S_LERP_INTERP    = 5'd19;   // stage 1: diff, mult by pos_frac, + tap0
localparam S_LERP_MIX       = 5'd20;   // stage 2: * vol, accumulate
localparam S_ADVANCE        = 5'd21;
localparam S_WR_VOL_MULT    = 5'd22;  // register raw × cur_gxm output
localparam S_WR_POS_FRAC    = 5'd23;
localparam S_NEXT_VOICE     = 5'd24;
localparam S_OUTPUT         = 5'd25;
localparam S_RAMP_STEP      = 5'd26;
localparam S_WR_VOL         = 5'd27;
localparam S_VOICE_END      = 5'd28;
localparam S_ADV_WRAP       = 6'd32;
localparam S_ADV_CHECK      = 6'd33;
localparam S_ADV_COMMIT     = 6'd34;
localparam S_FETCH_TAP1_MODE = 6'd35;  // second half of burst-mode decision
localparam S_WR_VOL_RAMP_R = 6'd36;
localparam S_WR_VOL_LOAD   = 6'd37;  // latch VOL_TARGET read data before target multiply
localparam S_RD_LSTART_W   = 6'd38;  // capture LOOP_START (moved out of S_FETCH_TAP0_CALC); queue WPTR read
localparam S_STREAM_WPTR_W = 6'd39;  // capture WPTR; register both ring-distance adder cones
localparam S_STREAM_WRAP   = 6'd41;
localparam S_FETCH_BASE = 6'd42;
localparam S_ADV_FRAC = 6'd43;
localparam S_STREAM_CHK    = 6'd40;  // backlog thresholds; hold-branch for a starved stream voice

reg [5:0] state;
reg [4:0] cur_voice;
reg cur_cancelled;
wire cur_cancel_write = voice_wr && (voice_sel == cur_voice) &&
    (cpu_fsm_wr || (voice_field == VTBL_CTRL && !voice_wdata[0]));
wire cur_cancel = cur_cancelled || cur_cancel_write;
always @(posedge clk) begin
    if (!reset_n || state == S_NEXT_VOICE || state == S_IDLE)
        cur_cancelled <= 1'b0;
    else if (cur_cancel_write)
        cur_cancelled <= 1'b1;
end

// Per-voice cached fields for the current pass.
wire [31:0] voice_base = vtbl_cpu_q; // scheduled BASE read
wire [21:0] cur_length = vtbl_cpu_q[21:0]; // scheduled LENGTH read
wire [31:0] cur_rate = vtbl_cpu_q; // scheduled RATE read
reg [3:0]  cur_ctrl;        // {stream, loop, stereo, active}
reg [21:0] cur_pos_int;
reg [15:0] cur_pos_frac;
reg [7:0]  cur_vol_l, cur_vol_r;
reg [21:0] cur_loop_end, cur_loop_start;
// Loop length reuses tap_nxt_raw after the fetch decision has consumed it.
reg        cur_loop_valid;
reg [7:0]  cur_vol_rate;
/* Per-voice volume-write pipeline (6 states):
 *   S_RAMP_STEP    → cur_gxm_r ← pick_gxm(voice→group)         (mux only)
 *   S_WR_VOL_LOAD  → latch raw target from VTBL_VOL_TARGET      (RAM read)
 *   S_WR_VOL_MULT  → tgt_*_r ← raw × cur_gxm_r                 (DSP only)
 *   S_WR_VOL_RAMP  → nxt_l_r ← ramp_step(cur_vol_l, tgt_l_r,...) (compare chain)
 *   S_WR_VOL_RAMP_R→ nxt_r_r ← ramp_step(cur_vol_r, tgt_r_r,...) (same chain)
 *   S_WR_VOL       → write VTBL_VOL_LR if nxt != cur           (storage write)
 *
 * Each cycle isolates one of the long combinational chunks.  The
 * monolithic version (everything in S_WR_VOL) chained DSP +
 * 3-comparator ramp + write-mux + storage setup ≈ 7+ ns
 * combinational — broke 100 MHz once clock skew was added.
 *
 * These six scheduled states are included in the throughput measurement;
 * available headroom also depends on SDRAM latency and active voice count. */
reg [7:0]  vol_raw_l_r, vol_raw_r_r;
wire [7:0] tgt_l_r = vol_raw_l_r, tgt_r_r = vol_raw_r_r;
`ifdef INCLUDE_MIX_GAIN_STEP
// Timing: the products of volume and gain get a register of their own, one clock more per voice.
localparam S_WR_VOL_GAIN = 6'd46;
reg  [15:0] gain_l, gain_r;
always @(posedge clk) begin gain_l <= vol_raw_l_r * cur_gxm_r; gain_r <= vol_raw_r_r * cur_gxm_r; end
`endif
// Ramped samples replace cur_vol_l/r after the current sample is mixed.

wire cur_stereo = cur_ctrl[1];
wire cur_loop   = cur_ctrl[2];
wire cur_stream = cur_ctrl[3];

// Stream-mode pipeline registers (one job per cycle, same discipline as
// the advance/volume pipelines): S_STREAM_WPTR_W registers the two
// parallel ring-distance cones off the WPTR RAM read; S_STREAM_CHK
// muxes them (conditional-add modular distance — no power-of-2 length
// contract) and branches.  stream_quiet is consumed later in the SAME
// voice pass by S_WR_VOL_MULT; it is re-assigned on every pass through
// S_STREAM_CHK (0 for non-stream voices), so it can never leak across
// voices.
// Streaming availability is consumed before the tap-next decision starts;
// both then expire before loop length occupies the same scheduled scratch.
reg [22:0] stream_d0;
reg        stream_quiet;   // backlog < STREAM_LOW → fade volume target to 0

// Tap fetch state — linear interp needs 2 consecutive samples.
reg signed [15:0] tap0_l, tap0_r;
reg signed [15:0] tap1_l, tap1_r;
reg [31:0] tap_byte_addr;
wire [21:0] tap_nxt_raw = stream_d0[21:0];
reg        tap_wrap_only;  // registered loop-wrap decision.
// Burst-mode flags decided across S_FETCH_TAP1_NXT_CALC / S_FETCH_TAP1_MODE and
// consumed in S_FETCH_TAP0_AR / S_FETCH_TAP0_R.  Four mutually-
// exclusive modes:
//
//   2-beat  : pos+1 is contiguous (no wrap, no clamp), and tap1 lives
//             in a different word than tap0 (stereo, or mono pos_odd).
//             ARLEN=1 burst, beat 1 holds tap1.
//   share   : pos+1 contiguous, mono pos_even — tap1 is the other
//             half of beat 0's word.  ARLEN=0, single beat.
//   seam    : cur_loop && pos+1 wraps loop_end → tap1 must come from
//             cur_loop_start.  Issue a SECOND single-beat AR after
//             beat 0 (state S_FETCH_SEAM_AR / _R).  Preserves
//             interpolation across the loop seam.  Without this,
//             every loop wrap dropped a sample of interp → audible
//             "buzz" at high pitches where wraps are frequent
//             (loop-cycle freq × pitch ratio).
//   dup     : pos+1 clamps to length (one-shot voice ending) — tap1
//             = tap0.  No interp needed; voice will end this sample.
//
// Encoded as two flags (mutually disjoint): _2beat covers 2-beat;
// _seam covers the loop wrap case; _dup covers the clamp case;
// (_2beat == 0 && _seam == 0 && _dup == 0) is the share case.
reg burst_mode_2beat;
reg burst_mode_seam;
reg burst_mode_dup;

// Pipeline register between S_LERP_INTERP and S_LERP_MIX — holds the
// post-interp, pre-volume sample so the multiplier chain is split
// across two cycles.  Without this the tap1→accum combinational path
// is 2×mult + 3×add = ~25 ns, violating the 100 MHz budget.
// Once the difference multiply is registered, tap1 is dead. Reuse its
// storage for the interpolated samples during the following phase.
wire signed [15:0] lerp_l_reg = tap1_l, lerp_r_reg = tap1_r;

// Pipeline register between LERP phase-0 (diff*frac multiply) and
// phase-1 (tap0 + delta>>>16 add).  Without this split the multiplier
// output feeds the +tap0 add in the same cycle, blowing the 100 MHz
// timing budget by ~1 ns (tap1 → Mult → lerp_l_reg = 11 ns route).
// With it the multiplier hits the DSP slice's built-in output reg
// and cycle 2 is just a 17-bit add (~3 ns).
reg signed [32:0] delta_l_reg, delta_r_reg;
// 0 = compute delta = diff * pos_frac (this cycle), 1 = compute
// lerp_l_reg = tap0 + (delta_*_reg >>> 16).  Costs +1 cycle in the
// per-voice loop (~50 cycles × 24 voices × 1 kHz = 1.2 % of available
// 100 MHz cycles — invisible).
reg lerp_phase;

// Pipeline registers for the advance path.  Keep each cycle to one
// simple job:
//   S_ADV_COMPUTE -> raw pos/frac add
//   S_ADVANCE     -> first boundary decision / optional one loop subtract
//   S_ADV_CHECK   -> repeat-wrap or end/commit decision
//   S_ADV_WRAP    -> one more loop subtract when rate skips many loops
//   S_ADV_COMMIT  -> position/POS_LATCH write setup
//
// The previous S_ADVANCE/S_ADV_WRAP implementation let cur_loop_start /
// cur_loop_end feed compare + subtract-add + repeat-wrap check + write
// address muxing in one cycle, which became the 100 MHz critical path.
reg        adv_voice_ended;
reg        adv_check_wrap;

// Stereo accumulators for the current output sample.  32 saturated s16
// voices need 21 signed bits exactly:
//   +32767 * 32 = +1048544, -32768 * 32 = -1048576.
localparam ACCUM_W = 21;
localparam signed [ACCUM_W-1:0] ACCUM_OUT_MAX = 32767;
localparam signed [ACCUM_W-1:0] ACCUM_OUT_MIN = -32768;
reg signed [ACCUM_W-1:0] accum_l, accum_r;

function [7:0] ramp_step;
    input [7:0] cur;
    input [7:0] tgt;
    input [7:0] step;
    reg [8:0] up, dn;
    reg take_up, take_dn;
    begin
        up = {1'b0, cur} + {1'b0, step};
        dn = {1'b0, cur} - {1'b0, step};
        // A non-wrapping up<tgt already implies cur<tgt. Likewise,
        // a non-borrowing dn>tgt implies cur>tgt. These choices cannot
        // both be true; all overshoot/equality/step-zero cases yield tgt.
        take_up = (step != 8'd0) && (up < {1'b0, tgt});
        take_dn = (step != 8'd0) && !dn[8] && (dn[7:0] > tgt);
        ramp_step = take_up ? up[7:0] : take_dn ? dn[7:0] : tgt;
    end
endfunction

// ============================================================
// Shared serial-FSM arithmetic cones
// ============================================================
// (1) ramp_step: S_WR_VOL_RAMP (left) and S_WR_VOL_RAMP_R (right) are
// sequential states by design ("one ramp_step compare chain per cycle"),
// but two textual function calls still synthesized two add/compare/mux
// chains.  One instance with 8-bit operand muxes keyed on the state bit
// serves both; results steer to nxt_l_r/nxt_r_r via the existing state
// enables.  The 2:1 mux adds one LUT level ahead of a compare chain the
// 4-stage volume pipeline already made short.
`ifdef INCLUDE_SHORT_PATHS
// S_WR_VOL_MULT is always followed by S_WR_VOL_RAMP and then S_WR_VOL_RAMP_R, the only two users of the select.
(* preserve, dont_retime *) reg ramp_is_l;
always @(posedge clk) ramp_is_l <= (state == S_WR_VOL_MULT);
`ifdef VERILATOR
always @(posedge clk) if (reset_n && (state == S_WR_VOL_RAMP || state == S_WR_VOL_RAMP_R) && ramp_is_l != (state == S_WR_VOL_RAMP))
    $fatal(1, "MISMATCH ramp select");
`endif
`else
wire       ramp_is_l = (state == S_WR_VOL_RAMP);
`endif
wire [7:0] ramp_cur  = ramp_is_l ? cur_vol_l : cur_vol_r;
wire [7:0] ramp_tgt  = ramp_is_l ? tgt_l_r   : tgt_r_r;
wire [7:0] ramp_out  = ramp_step(ramp_cur, ramp_tgt, cur_vol_rate);

// (2) sample_byte_addr: S_FETCH_TAP0_CALC computes the tap0 address from
// cur_pos_int, S_FETCH_SEAM_AR recomputes it from cur_loop_start —
// voice_base and cur_stereo are identical in both, and both consumers
// latch the same registers.  Share the 32-bit add through a 22-bit index
// mux keyed on the state.
wire [21:0] samp_idx = (state == S_FETCH_SEAM_AR) ? cur_loop_start
                                                  : cur_pos_int;
wire [31:0] samp_addr_shared = sample_byte_addr(voice_base, samp_idx,
                                                cur_stereo);

// One scheduled23-bit add/subtract serves all length/loop/stream decisions
// and integer position advance. Operands are bounded to22 bits for compare
// states, so result[22] is exactly unsigned borrow. Stream correction ignores
// the top bit and preserves the original modular result.
reg [22:0] position_a, position_b;
reg position_sub;
wire [16:0] frac_sum = {1'b0,cur_pos_frac} + {1'b0,cur_rate[15:0]};
// The rate integer reuses cur_loop_start after all fetch/loop-length work.
reg adv_frac_carry;
wire position_carry = (state == S_ADV_COMPUTE) ? adv_frac_carry : position_sub;
wire [22:0] position_b_signed = position_b ^ {23{position_sub}};
wire [22:0] position_alu = position_a + position_b_signed + position_carry;
always @(*) begin
    position_a = {1'b0,cur_pos_int};
    position_b = {1'b0,cur_length};
    position_sub = 1'b1;
    case (state)
        S_STREAM_WPTR_W: begin
            position_a = {1'b0,vtbl_cpu_q[21:0]};
            position_b = {1'b0,cur_pos_int};
        end
        S_STREAM_WRAP: begin
            position_a = stream_d0;
            position_b = stream_d0[22] ? {1'b0,cur_length} : 23'd0;
            position_sub = 1'b0;
        end
        S_FETCH_TAP1_NXT_CALC: begin
            position_a = {1'b0,tap_nxt_raw};
            position_b = {1'b0,cur_loop_end};
        end
        S_FETCH_TAP1_MODE: position_a = {1'b0,tap_nxt_raw};
        S_ADV_COMPUTE: begin
            position_b = {7'd0,cur_loop_start[15:0]};
            position_sub = 1'b0;
        end
        S_ADVANCE: position_b = cur_loop ? {1'b0,cur_loop_end} : {1'b0,cur_length};
        S_ADV_CHECK: position_b = {1'b0,cur_loop_end};
        S_ADV_WRAP: position_b = {1'b0,tap_nxt_raw};
        S_LERP_INTERP: begin
            position_a = {1'b0,cur_loop_end};
            position_b = {1'b0,cur_loop_start};
        end
        default: begin end
    endcase
end

// ============================================================
// FSM body
// ============================================================
always @(posedge clk) begin
    // Defaults each cycle.
    vtbl_a_wr            <= 1'b0;
    voice_end_event     <= 1'b0;
    sample_wr            <= 1'b0;

    if (!reset_n) begin
        state            <= S_IDLE;
        cur_voice        <= 5'd0;
`ifdef INCLUDE_AUDIO_MIXER_BANK
        line_use <= 1'b0;
        fill_index <= 3'd0;
`endif
        accum_l          <= {ACCUM_W{1'b0}};
        accum_r          <= {ACCUM_W{1'b0}};
        m_arvalid        <= 1'b0;
        m_rready         <= 1'b0;
        m_araddr         <= 32'd0;
        m_arlen          <= 8'd0;
        lerp_phase       <= 1'b0;
        tap_wrap_only    <= 1'b0;
        burst_mode_2beat <= 1'b0;
        burst_mode_seam  <= 1'b0;
        burst_mode_dup   <= 1'b0;
        vol_raw_l_r      <= 8'd0;
        vol_raw_r_r      <= 8'd0;
        stream_d0        <= 23'd0;
        stream_quiet     <= 1'b0;
    end else if (cur_cancel && state != S_IDLE && state != S_START_SAMPLE &&
                 state != S_NEXT_VOICE && state != S_OUTPUT &&
                 state != S_FETCH_TAP0_R && state != S_FETCH_TAP1_R &&
                 state != S_FETCH_SEAM_R && !draining_line) begin
        // Drain any issued AXI read before discarding a stopped/rearmed pass.
        // Queued start state is committed only after the scan reaches IDLE.
        state <= S_NEXT_VOICE;
        lerp_phase <= 1'b0;
    end else case (state)

    // ---- Idle: wait for FIFO to drop below half, then start new sample ----
    S_IDLE: begin
        if (!cpu_fsm_q_empty || cpu_fsm_wr) begin
            state <= S_IDLE;
        end else if (mixer_enable && fifo_level[9:8] != 2'b11) begin
            // fifo < 768 entries → room for another ~256 samples.  Begin.
            accum_l    <= {ACCUM_W{1'b0}};
            accum_r    <= {ACCUM_W{1'b0}};
            cur_voice  <= 5'd0;
            state      <= S_START_SAMPLE;
        end
    end

    S_START_SAMPLE: begin
        // Early-out for idle slots: the voice_active shadow is a flop and is
        // combinationally available here, so an inactive voice can skip the
        // CTRL fetch (S_RD_CTRL_W) and S_CHECK_ACTIVE entirely — its CTRL
        // stereo/loop bits are only consumed on the active path.  Saves 2
        // cycles per idle voice.  The active path still re-checks the shadow
        // in S_CHECK_ACTIVE, so a CPU deactivate mid-walk is still caught.
        if (!voice_active[cur_voice]) begin
            state <= S_NEXT_VOICE;
        end else begin
            vtbl_a_addr <= {cur_voice, VTBL_CTRL};
            state       <= S_RD_CTRL_W;
        end
    end

    // Voice-field read pipeline. The packed table keeps the public
    // 16-word-per-voice ABI while avoiding one physical RAM per field.
    S_RD_CTRL_W: begin
`ifdef INCLUDE_AUDIO_MIXER_BANK
        // CTRL[4] is opt-in. Never retain producer-owned ring data.
        line_allowed <= vtbl_cpu_q[4] && !vtbl_cpu_q[3];
`endif
        cur_ctrl <= vtbl_cpu_q[3:0];
        state    <= S_CHECK_ACTIVE;
    end

    S_CHECK_ACTIVE: begin
        /* Check the shadow ONLY — the FSM does not write CTRL storage.
         * The shadow `voice_active` is the source of truth. */
        if (!voice_active[cur_voice]) begin
            state <= S_NEXT_VOICE;
        end else begin
            vtbl_a_addr <= {cur_voice, VTBL_POS_INT};
            state       <= S_RD_POS_W;
        end
    end

    S_RD_POS_W: begin
        cur_pos_int <= vtbl_a_q[21:0];
        vtbl_a_addr <= {cur_voice, VTBL_POS_FRAC};
        state       <= S_RD_BASE;
    end

    S_RD_BASE: begin
        cur_pos_frac <= vtbl_a_q[15:0];
        vtbl_a_addr  <= {cur_voice, VTBL_VOL_LR};
        state        <= S_RD_BASE_W;
    end

    S_RD_BASE_W: begin
        cur_vol_l <= vtbl_a_q[7:0];
        cur_vol_r <= vtbl_a_q[15:8];
        vtbl_a_addr <= {cur_voice, VTBL_VOL_RATE};
        state <= S_RD_VOL_RATE;
    end

    S_RD_VOL_RATE: begin
        cur_vol_rate <= vtbl_cpu_q[7:0];
        vtbl_a_addr  <= {cur_voice, VTBL_LOOP_END};
        state        <= S_RD_LOOP_END;
    end

    S_RD_LOOP_END: begin
        cur_loop_end <= vtbl_cpu_q[21:0];
        vtbl_a_addr  <= {cur_voice, VTBL_LOOP_START};
        state        <= S_RD_LSTART_W;
    end

    // Capture LOOP_START (moved here from S_FETCH_TAP0_CALC so the
    // stream-mode states can slot in before the fetch), queue the WPTR
    // read, and precompute (length - pos) so S_STREAM_WPTR_W's d1 cone
    // is a single adder off the RAM read.
    S_RD_LSTART_W: begin
        cur_loop_start <= vtbl_cpu_q[21:0];
        if (cur_stream) begin
            vtbl_a_addr <= {cur_voice, VTBL_WPTR};
            state       <= S_STREAM_WPTR_W;
        end else begin
            // Ordinary voices have no ring producer. Skip both backlog
            // states and clear any quiet flag left by the preceding stream.
            stream_quiet <= 1'b0;
            vtbl_a_addr <= {cur_voice, VTBL_LEN};
            state        <= S_FETCH_TAP0_CALC;
        end
    end

    // Two PARALLEL ring-distance cones registered straight off the WPTR
    // RAM read (conditional-add modular distance — no power-of-2 length
    // contract baked into silicon).  d1 is only consumed when wptr < pos,
    // where it provably fits 22 bits (wptr < pos ⇒ d1 < length).
    S_STREAM_WPTR_W: begin
        stream_d0 <= position_alu;
        vtbl_a_addr <= {cur_voice, VTBL_LEN};
        state     <= S_STREAM_WRAP;
    end

    // Reuse the same position ALU for the conditional modular-distance
    // correction. Low22 bits preserve the previous arbitrary-length math.
    S_STREAM_WRAP: begin
        stream_d0 <= position_alu;
        state <= S_STREAM_CHK;
    end

    // Backlog thresholds.  stream_quiet (re-assigned EVERY pass, 0 for
    // non-stream voices) fades the volume target to 0 via the existing
    // ramp hardware while real samples still play — click-free — and
    // ramps back up automatically once the backlog recovers.  Below
    // STREAM_FLOOR the voice is held: no fetch, no advance, no position
    // commit; the volume pipeline still runs so ramps progress, and the
    // next 48 kHz pass re-reads WPTR (resume needs zero CPU help).
    S_STREAM_CHK: begin : stream_chk_blk
        reg [21:0] avail;
        avail = stream_d0[21:0];
        stream_quiet <= cur_stream && (avail < STREAM_LOW);
        if (cur_stream && (avail < STREAM_FLOOR))
            state <= S_RAMP_STEP;     // starved: silence + hold position
        else
            state <= S_FETCH_TAP0_CALC;
    end

    // ---- Fetch tap0 + tap1 with one ARLEN=1 burst when safe ----
    //
    // The previous FSM issued two single-beat reads per voice per
    // sample: 64 SDRAM transactions per 48 kHz output sample, each
    // paying full arbiter + SDRAM round-trip latency.  Under heavy
    // CPU/GPU contention the resulting tail dominated the per-voice
    // budget and drained the output dcfifo (framerate-correlated
    // clicks).
    //
    // New flow: one ARLEN=1 burst per voice when consecutive
    // (tap0=pos, tap1=pos+1, no loop wrap, no length clamp).  The
    // sub-modes are selected by a two-cycle decision pipeline:
    //
    //   2-beat       : stereo OR (mono && pos[0]==1)         — beat 0 = tap0
    //                                                          beat 1 = tap1
    //   1-beat-share : mono && pos[0]==0, no wrap            — both taps in
    //                                                          beat 0 (high+low
    //                                                          halves of one word)
    //   1-beat-dup   : pos+1 wraps loop / clamps to length   — tap1 = tap0
    //                                                          (sample-and-hold
    //                                                          at boundary; one
    //                                                          sample of distortion
    //                                                          at the wrap, fine)
    //
    // CALC cycle: latch tap0 byte addr + register pos+1 raw.
    // WRAP cycle: apply loop wrap and register the wrap decision.
    // MODE cycle: apply length clamp, pick mode, register flags.
    // TAP0_AR / TAP0_R / TAP1_R: drive AR with chosen ARLEN, receive
    //                            beat 0, optionally receive beat 1.
    S_FETCH_TAP0_CALC: begin
`ifdef INCLUDE_AUDIO_MIXER_BANK
        // A 32-byte refill stays inside the sample even at unaligned ends
        // if at least 16 mono frames precede and follow the current frame.
        // position_alu = pos - length. [-16,-1] has all ones in [22:4].
        line_allowed <= line_allowed && (|cur_pos_int[21:4]) && !(&position_alu[22:4]);
`endif
        // LOOP_START and LOOP_END are already captured. The first consumer
        // is two states later; stream starvation skips every consumer.
        // Keep RAM bypass and shared-ALU selection out of this comparison.
        cur_loop_valid <= cur_loop_end > cur_loop_start;
        // Terminating voices do not consume this speculative read. Avoid
        // length-comparison feedback into the inferred RAM read enable.
        vtbl_a_addr <= {cur_voice, VTBL_ADDR};
        if (!position_alu[22]) begin
            state <= S_VOICE_END;
        end else begin
            stream_d0 <= {1'b0,cur_pos_int + 22'd1};
            state <= S_FETCH_BASE;
        end
    end
    S_FETCH_BASE: begin
`ifdef INCLUDE_AUDIO_MIXER_BANK
        line_allowed <= line_allowed && voice_base[1:0] == 2'b00;
`endif
        tap_byte_addr <= samp_addr_shared;
        m_araddr <= word_aligned(samp_addr_shared);
        vtbl_a_addr <= {cur_voice, VTBL_LEN};
        state <= S_FETCH_TAP1_NXT_CALC;
    end

    // WRAP — repurposed S_FETCH_TAP1_NXT_CALC slot.  Keep the loop wrap
    // compare/mux in its own cycle; the following MODE state handles
    // length clamp and mode flags.  This removes the 22-bit wrap compare
    // -> mux -> 22-bit clamp compare -> mode flag chain from the critical
    // path and gives the fitter much more freedom around this FSM.
    S_FETCH_TAP1_NXT_CALC: begin : burst_wrap_blk
        reg        wrap_only;
        wrap_only = cur_loop && cur_loop_valid && (!position_alu[22]);
        tap_wrap_only   <= wrap_only;
        stream_d0 <= {1'b0,wrap_only ? cur_loop_start : tap_nxt_raw};
        state           <= S_FETCH_TAP1_MODE;
    end

    // MODE — apply the post-wrap length clamp, then register the mutually
    // exclusive burst-mode flags.  A loop-wrap fetches cur_loop_start as
    // tap1; a clamp at the real sample end duplicates tap0 and lets the
    // advance path end the voice.
    S_FETCH_TAP1_MODE: begin : burst_mode_blk
        reg clamp_after_wrap;
`ifdef INCLUDE_AUDIO_MIXER_BANK
        // With zero fraction tap1 contributes nothing, even on a loop seam.
        clamp_after_wrap = !position_alu[22] || cur_pos_frac == 16'd0;
        line_hit <= line_valid[cur_voice] && vtbl_fsm_q[20:0] == tap_byte_addr[25:5];
`else
        clamp_after_wrap = (!position_alu[22]);
`endif
        // Mode encoding (mutually exclusive):
        //   _2beat : contiguous + needs separate words for tap0/tap1
        //   _seam  : loop wrap with valid (in-range) loop_start
        //   _dup   : tap1 is unnecessary
        //   (none) : contiguous + mono lower half (share-from-beat-0)
`ifdef INCLUDE_AUDIO_MIXER_BANK
        // A mono allocation may start in the high half of a word.
        burst_mode_2beat <= !tap_wrap_only && !clamp_after_wrap
                            && (cur_stereo || tap_byte_addr[1]);
`else
        burst_mode_2beat <= !tap_wrap_only && !clamp_after_wrap
                            && (cur_stereo || cur_pos_int[0]);
`endif
        burst_mode_seam  <= tap_wrap_only && !clamp_after_wrap;
        burst_mode_dup   <= clamp_after_wrap;
`ifdef INCLUDE_AUDIO_MIXER_BANK
        // Skip reads only at zero *current* gain. Still advance and ramp.
        state <= (cur_vol_l == 0 && cur_vol_r == 0) ? S_LERP_INTERP : S_FETCH_TAP0_AR;
`else
        state            <= S_FETCH_TAP0_AR;
`endif
    end

    S_FETCH_TAP0_AR: begin
`ifdef INCLUDE_AUDIO_MIXER_BANK
        line_use <= can_use_line;
        if (!can_use_line) begin
            m_arlen <= burst_mode_2beat ? 8'd1 : 8'd0;
            m_arvalid <= 1'b1;
            state <= S_FETCH_TAP0_R;
        end else if (line_hit) begin
            state <= S_FETCH_TAP0_R;
        end else begin
            m_araddr[4:0] <= 5'd0;
            m_arlen <= 8'd7;
            fill_index <= 3'd0;
            m_arvalid <= 1'b1;
            state <= S_LINE_FILL;
        end
    end

    S_LINE_FILL: begin
        if (m_arvalid && m_arready) m_arvalid <= 1'b0;
        m_rready <= 1'b1;
        if (line_write) begin
            fill_index <= fill_index + 1'b1;
            if (m_rlast) begin
                m_rready <= 1'b0;
                state <= S_LINE_TAG;
            end
        end
    end

    // Allow one cycle for the synchronous PCM read after the last write.
    // On a bad fill, line_cancel forces a normal one/two-word read instead.
    S_LINE_TAG: begin
        if (line_cancel) begin
            m_araddr <= word_aligned(tap_byte_addr);
            state <= S_FETCH_TAP0_AR;
        end else begin
            state <= S_FETCH_TAP0_R;
        end
`else
        m_arlen   <= burst_mode_2beat ? 8'd1 : 8'd0;
        m_arvalid <= 1'b1;
        state     <= S_FETCH_TAP0_R;
`endif
    end

    S_FETCH_TAP0_R: begin : fetch_tap0_r_blk
        reg signed [15:0] beat0_l, beat0_r;
        if (m_arvalid && m_arready) m_arvalid <= 1'b0;
        m_rready <= !line_use;
        if (line_use || (m_rvalid && m_rready)) begin
            // Beat 0 always holds tap0.  For mono, low/high half pick by
            // tap_byte_addr[1].  For stereo, low word is L, high word R.
            if (cur_stereo) begin
                beat0_l = $signed(tap_data[15:0]);
                beat0_r = $signed(tap_data[31:16]);
            end else begin
                beat0_l = extract_sample16(tap_data, tap_byte_addr[1]);
                beat0_r = beat0_l;
            end
            tap0_l <= beat0_l;
            tap0_r <= beat0_r;

            if (burst_mode_2beat) begin
                // 2-beat burst — wait for beat 1 in S_FETCH_TAP1_R.
                state <= S_FETCH_TAP1_R;
            end else if (burst_mode_seam) begin
                // Loop wrap — issue a second single-beat fetch for
                // sample[cur_loop_start] so tap1 is the right value
                // and LERP can interpolate across the seam.
                m_rready <= 1'b0;
                vtbl_a_addr <= {cur_voice, VTBL_ADDR};
                state    <= S_FETCH_SEAM_AR;
            end else if (burst_mode_dup) begin
                // Duplicate tap0 for the end clamp or an integral position.
                tap1_l <= beat0_l;
                tap1_r <= beat0_r;
                m_rready <= 1'b0;
                state    <= S_LERP_INTERP;
            end else if (cur_stereo) begin
                // Stereo with no wrap should already set _2beat.
                // Keep this fallback for defensive mode handling.
                tap1_l <= beat0_l;
                tap1_r <= beat0_r;
                m_rready <= 1'b0;
                state    <= S_LERP_INTERP;
            end else begin
                // Mono lower half — tap1 is the OTHER half of beat 0.
                tap1_l <= extract_sample16(tap_data, ~tap_byte_addr[1]);
                tap1_r <= extract_sample16(tap_data, ~tap_byte_addr[1]);
                m_rready <= 1'b0;
                state    <= S_LERP_INTERP;
            end
        end
    end

    // S_FETCH_SEAM_AR — issue a second single-beat AR for tap1 at
    // cur_loop_start (loop wrap case).  byte_addr is recomputed from
    // cur_loop_start so the SEAM_R extract picks the right mono half.
    S_FETCH_SEAM_AR: begin : fetch_seam_ar_blk
        reg [31:0] sample_addr;
        // state==S_FETCH_SEAM_AR ⇒ shared cone carries cur_loop_start.
        sample_addr   = samp_addr_shared;
        tap_byte_addr <= sample_addr;
        m_araddr      <= word_aligned(sample_addr);
        m_arlen       <= 8'd0;
        m_arvalid     <= 1'b1;
        state         <= S_FETCH_SEAM_R;
    end

    // S_FETCH_SEAM_R — receive the loop-start beat as tap1.
    S_FETCH_SEAM_R: begin
        if (m_arvalid && m_arready) m_arvalid <= 1'b0;
        m_rready <= 1'b1;
        if (m_rvalid && m_rready) begin
            if (cur_stereo) begin
                tap1_l <= $signed(m_rdata[15:0]);
                tap1_r <= $signed(m_rdata[31:16]);
            end else begin
                tap1_l <= extract_sample16(m_rdata, tap_byte_addr[1]);
                tap1_r <= extract_sample16(m_rdata, tap_byte_addr[1]);
            end
            m_rready <= 1'b0;
            state    <= S_LERP_INTERP;
        end
    end

    // S_FETCH_TAP1_R — beat 1 of the burst.  Only entered when
    // burst_mode_2beat (stereo or mono upper half, no wrap).
    S_FETCH_TAP1_R: begin
        m_rready <= !line_use;
        if (line_use || (m_rvalid && m_rready)) begin
            if (cur_stereo) begin
                // Beat 1 = stereo pair at pos+1.
                tap1_l <= $signed(tap_data[15:0]);
                tap1_r <= $signed(tap_data[31:16]);
            end else begin
                // The next mono tap is in the low half of the next word.
                tap1_l <= extract_sample16(tap_data, 1'b0);
                tap1_r <= extract_sample16(tap_data, 1'b0);
            end
            m_rready <= 1'b0;
            state    <= S_LERP_INTERP;
        end
    end

    // ---- Stage 1: linear interp, split across two phases ----
    // Phase 0: diff = tap1 - tap0; delta = diff * pos_frac → register.
    // Phase 1: lerp = tap0 + (delta >>> 16) → register, advance state.
    // The multiplier alone is the long route (Quartus packs it into a
    // DSP slice with the output register absorbed); cycle 2's add is
    // a clean 17-bit chain that closes timing easily at 100 MHz.
    S_LERP_INTERP: begin : lerp_interp_blk
        reg signed [16:0] diff_l, diff_r;
        begin
            if (lerp_phase == 1'b0) begin
                // Fetch bookkeeping is dead; retain the loop length here for
                // the later repeated-subtract advance states.
                stream_d0 <= {1'b0,position_alu[21:0]};
                // Phase 0: subtract + multiply, register the 33-bit
                // signed delta into delta_*_reg.  tap0_l/tap0_r hold
                // stable across the next cycle so phase 1 can read them.
                diff_l       = $signed({tap1_l[15], tap1_l}) - $signed({tap0_l[15], tap0_l});
                diff_r       = $signed({tap1_r[15], tap1_r}) - $signed({tap0_r[15], tap0_r});
                delta_l_reg <= diff_l * $signed({1'b0, cur_pos_frac});
                delta_r_reg <= diff_r * $signed({1'b0, cur_pos_frac});
                lerp_phase  <= 1'b1;
            end else begin
                // Phase 1: add the registered delta back onto tap0.
                /* Use arithmetic shift (>>>) so the 33-bit signed `delta`
                 * is sign-extended when we slice off the fractional bits.
                 * A plain bit-slice `delta_l[31:16]` is UNSIGNED in Verilog,
                 * which poisons the whole `+` expression into unsigned and
                 * zero-extends `tap0_l` — for any negative tap0 the result
                 * is off by 65536 (caught by the mixer probe: voices were
                 * active but output was nonsense). */
                tap1_l <= $signed(tap0_l) + (delta_l_reg >>> 16);
                tap1_r <= $signed(tap0_r) + (delta_r_reg >>> 16);
                lerp_phase <= 1'b0;
                state      <= S_LERP_MIX;
            end
        end
    end

    // ---- Stage 2: volume multiply + accumulate ----
    S_LERP_MIX: begin : lerp_mix_blk
        reg signed [23:0] scaled_l, scaled_r;
        begin
            // Convex interpolation and unsigned8 volume prove signed16
            // bounds. No per-voice saturation/magnitude comparators needed.
            scaled_l = lerp_l_reg * $signed({1'b0, cur_vol_l});
            scaled_r = lerp_r_reg * $signed({1'b0, cur_vol_r});
`ifdef INCLUDE_AUDIO_MIXER_BANK
            // Taps can be uninitialized when starting a muted voice.
            if (cur_vol_l != 0) accum_l <= accum_l + $signed(scaled_l[23:8]);
            if (cur_vol_r != 0) accum_r <= accum_r + $signed(scaled_r[23:8]);
`else
            accum_l <= accum_l + $signed(scaled_l[23:8]);
            accum_r <= accum_r + $signed(scaled_r[23:8]);
`endif
            vtbl_a_addr <= {cur_voice, VTBL_RATE};
            state   <= S_ADV_FRAC;
        end
    end

    // ---- Advance phase: stage 1 (raw position + fraction arithmetic) ----
    // Two chained 22-bit adders (pos_frac + rate_low, pos_int + carry +
    // rate_high) land into pipeline registers; the wrap/clamp/write
    // happens in S_ADVANCE next cycle so the pos_latch M10K input isn't
    // on the same path as the adders.
    // The fractional carry is registered before the integer position add.
    // Static RATE comes directly from CPU-owned RAM, so neither the mutable
    // table mux nor two carry chains feed the final position register.
    S_ADV_FRAC: begin
        cur_pos_frac <= frac_sum[15:0];
        adv_frac_carry <= frac_sum[16];
        cur_loop_start <= {6'd0,cur_rate[31:16]};
        state <= S_ADV_COMPUTE;
    end
    S_ADV_COMPUTE: begin
        cur_pos_int <= position_alu[21:0];
        vtbl_a_addr <= {cur_voice, VTBL_LEN};
        state <= S_ADVANCE;
    end

    // ---- Advance phase: stage 2 (first boundary decision) ----
    S_ADVANCE: begin : adv_a_blk
        begin
            adv_voice_ended <= 1'b0;
            adv_check_wrap  <= 1'b0;

            if (cur_loop) begin
                if (!cur_loop_valid) begin
                    adv_voice_ended <= 1'b1;
                end else if (!position_alu[22]) begin
                    adv_check_wrap <= 1'b1;
                end
            end else begin
                if (!position_alu[22])
                    adv_voice_ended <= 1'b1;
            end
            state <= S_ADV_CHECK;
        end
    end

    // Stage 3: compare only.  This decides whether a very high rate
    // skipped more than one loop length.  The position write is deliberately
    // in S_ADV_COMMIT so cur_loop_end does not feed the write-address mux.
    S_ADV_CHECK: begin
        if (adv_voice_ended) begin
            state       <= S_VOICE_END;
        end else if (adv_check_wrap && (!position_alu[22])) begin
            state <= S_ADV_WRAP;
        end else begin
            state <= S_ADV_COMMIT;
        end
    end

    // Stage 4: one loop-length subtract per pass for extreme rates.
    S_ADV_WRAP: begin
        cur_pos_int   <= position_alu[21:0];
        adv_check_wrap <= 1'b1;
        state          <= S_ADV_CHECK;
    end

    // Stage 5: unconditional commit.  No loop compare or subtract feeds
    // the position storage setup path in this cycle.
    S_ADV_COMMIT: begin
        vtbl_a_addr           <= {cur_voice, VTBL_POS_INT};
        vtbl_a_wr             <= 1'b1;
        pos_latch[cur_voice]  <= cur_pos_int;
        state                 <= S_WR_POS_FRAC;
    end

    S_WR_POS_FRAC: begin
        vtbl_a_addr <= {cur_voice, VTBL_POS_FRAC};
        vtbl_a_wr   <= 1'b1;
        // Fall through to ramp.
        state       <= S_RAMP_STEP;
    end

    // ---- Volume ramp step ----
    // Six-state pipeline to keep the per-voice path inside 10 ns:
    //   S_RAMP_STEP    → pick gxm for cur_voice (cur_voice → voice_group
    //                    → pick_gxm), queue VTBL_VOL_TARGET read
    //   S_WR_VOL_LOAD  → latch raw target from VTBL_VOL_TARGET
    //   S_WR_VOL_MULT  → latch raw × cur_gxm_r into tgt_*_r (DSP cycle); if the
    //                    voice already sits on this fresh target, fast-path
    //                    straight to S_NEXT_VOICE (skips the 3 stages below)
    //   S_WR_VOL_RAMP  → ramp left channel
    //   S_WR_VOL_RAMP_R→ ramp right channel
    //   S_WR_VOL       → write VTBL_VOL_LR if needed
    // Adds a few cycles per voice over the original.  The monolithic chain was
    //   target → MULT (3.5 ns) → ramp (2 ns) → write control (1 ns)
    // = 6.5 ns combinational, which with ~3 ns clock skew + ~2 ns
    // setup blew the 10 ns budget — −4.29 ns slack pre-fix.
    S_RAMP_STEP: begin
        vtbl_a_addr <= {cur_voice, VTBL_VOL_TARGET};
        state       <= S_WR_VOL_LOAD;
    end

    S_WR_VOL_LOAD: begin
        // stream_quiet substitutes a raw target of 0 here (a 2:1 mux on
        // the RAM capture — cheaper than muxing the DSP output in
        // S_WR_VOL_MULT).  0 × gxm = 0, so the existing ramp fades the
        // starving stream voice out, and back in on recovery, with the
        // app's programmed VOL_TARGET untouched in storage.
        vol_raw_l_r <= stream_quiet ? 8'd0 : vtbl_cpu_q[7:0];
        vol_raw_r_r <= stream_quiet ? 8'd0 : vtbl_cpu_q[15:8];
`ifdef INCLUDE_MIX_GAIN_STEP
        state       <= S_WR_VOL_GAIN;
    end

    // The product goes into gain_l/gain_r, S_WR_VOL_MULT takes it from there.
    S_WR_VOL_GAIN: begin
`endif
        state       <= S_WR_VOL_MULT;
    end

    S_WR_VOL_MULT: begin : compose_blk
        reg [15:0] tgt_l_x, tgt_r_x;
        reg [7:0]  tgt_l_b, tgt_r_b;
        begin
            // Only thing we do here is the 8x8 multiply against the registered
            // cur_gxm_r — DSP block in isolation, no downstream logic
            // on the same cycle.
`ifdef INCLUDE_MIX_GAIN_STEP
            tgt_l_x = gain_l;
            tgt_r_x = gain_r;
`else
            tgt_l_x = vol_raw_l_r * cur_gxm_r;
            tgt_r_x = vol_raw_r_r * cur_gxm_r;
`endif
            tgt_l_b = tgt_l_x[15:8];
            tgt_r_b = tgt_r_x[15:8];
            vol_raw_l_r <= tgt_l_b;
            vol_raw_r_r <= tgt_r_b;
            // Settled fast-path: the target is recomputed every pass from the
            // CURRENT gxm (group×master), so when both channels already sit on
            // that fresh target, ramp_step() is a no-op and S_WR_VOL would
            // write nothing — skip the 3-cycle ramp/write tail.  This needs no
            // gxm-dirty tracking: a master/group fade changes gxm, hence the
            // target, so cur_vol != target and the normal ramp runs (covered
            // by tb test_master_fade_tracks_settled_voice).
            if (cur_vol_l == tgt_l_b && cur_vol_r == tgt_r_b)
                state <= S_NEXT_VOICE;
            else
                state <= S_WR_VOL_RAMP;
        end
    end

    S_WR_VOL_RAMP: begin
        // Run one ramp_step compare chain per cycle.  Sharing the left
        // and right ramp hardware costs one extra active-voice cycle
        // but avoids duplicating the add/compare/mux chain in ALMs.
        // ramp_out is the SHARED cone (see above the FSM): in this state
        // its operand muxes select the left channel.
        cur_vol_l <= ramp_out;
        state   <= S_WR_VOL_RAMP_R;
    end

    S_WR_VOL_RAMP_R: begin
        // Shared cone again — operand muxes now select the right channel.
        cur_vol_r <= ramp_out;
        state   <= S_WR_VOL;
    end

    S_WR_VOL: begin
        // The settled-target branch skipped this state when neither channel
        // changes. Otherwise ramp_step changes at least one channel, so the
        // original write-if-changed predicate is provably always true here.
        vtbl_a_addr <= {cur_voice, VTBL_VOL_LR};
        vtbl_a_wr <= 1'b1;
        state <= S_NEXT_VOICE;
    end

    // ---- Voice-end path (one-shot) ----
    S_VOICE_END: begin
        /* Signal active-bit clear (in the shadow) and set the IRQ bit.
         * No VTBL_CTRL write here: CTRL is CPU-owned storage.  The shadow clear makes
         * S_CHECK_ACTIVE skip this voice on every subsequent pass until
         * CPU re-arms it with a fresh CTRL write. */
        voice_end_event <= 1'b1;
        state       <= S_NEXT_VOICE;
    end

    S_NEXT_VOICE: begin
        // OS30 MIXER_LITE: per-sample voice-scan loop bound.  Lite walks
        // voices 0-15; the full build walks 0-31.
`ifdef MIXER_LITE
        if (cur_voice == 5'd15) begin
`else
        if (cur_voice == 5'd31) begin
`endif
            state <= S_OUTPUT;
        end else begin
            cur_voice <= cur_voice + 5'd1;
            state     <= S_START_SAMPLE;
        end
    end

    // ---- Saturate + push stereo pair to FIFO ----
    S_OUTPUT: begin : out_blk
        reg [15:0] out_l, out_r;
        reg signed [ACCUM_W-1:0] mix_l, mix_r;
        begin
            /* Mix-down /4, as the HEAD mixer (API 0.9.1): one full-scale
             * voice lands at 1/4 of s16; four coherent full-scale voices
             * reach the clamp.  audio_output is a clean passthrough. */
            mix_l = accum_l >>> 2;
            mix_r = accum_r >>> 2;
            out_l = (mix_l > ACCUM_OUT_MAX) ? 16'h7FFF :
                    (mix_l < ACCUM_OUT_MIN) ? 16'h8000 :
                                             mix_l[15:0];
            out_r = (mix_r > ACCUM_OUT_MAX) ? 16'h7FFF :
                    (mix_r < ACCUM_OUT_MIN) ? 16'h8000 :
                                             mix_r[15:0];
            sample_data <= {out_l, out_r};
            sample_wr   <= 1'b1;
            state       <= S_IDLE;
        end
    end

    default: state <= S_IDLE;

    endcase
end

endmodule
