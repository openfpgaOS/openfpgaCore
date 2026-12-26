//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

//
// blit2d -- run-length sprite blitter (INCLUDE_BLIT2D, feature bit 5).
//
// Draws 8-bit sprites from SDRAM into an 8-bit picture in SDRAM: skips, fills
// and literal runs, rows from bottom to top, clipping, an optional 256-byte
// colour table and an optional 64 KB blend table (Diablo's CLX sprites and its
// dungeon cells composed as such sprites).
//
// Registers (GPU region + 0x40):
//   0x40 CTRL   write 1: reset (counters to 0 after the current memory accesses)
//   0x44 RING   address of 2048 commands of 32 bytes, 64 KB aligned
//   0x48 TAIL   commands issued (16 bits)
//   0x4C DONE   read: [15:0] commands whose pixels are in memory, [31] busy
//   0x50 BLEND  address of the blend table, 256-byte aligned
//
// Command n (32 bytes at ring + 32 * (n mod 2048)):
//   w0  0xB2D50000 | n[15:0]; a command with another tag is read again, so the
//       CPU may write TAIL before its cache line has reached memory
//   w1  colour table address (256-byte aligned) | 1 use it | 2 blend |
//       4 colour or blend tables have changed: drop what is stored of them |
//       8 pixels of value 0 are holes
//   w2  address of the bottom left pixel
//   w3  width [9:0], first visible column [19:10], end of them [29:20]
//   w4  first visible row [9:0], end of them [19:10], pitch in bytes [31:20]
//   w5  bytes of run data [15:0]
//   w6  address of the run data
//   w7  not used
//
// Run data: 00-7F skip n pixels (may pass row ends), 80-BE the next byte
// BF-n times, BF-FF 100-n literal pixels.  A run that passes the row end stays
// on its row; the next one starts as many pixels into the following row.
//
// Pixel = blend[table[v]][pixel in memory].  Two stages work at the same time:
//   1  fetch -> run decoder -> colour table -> packer: one pixel per clock
//   2  groups of up to 8 words within 32 bytes -> blend -> memory
// They are joined by a queue of 32 words.  A blended command waits until all
// earlier pixels are in memory before it reads its first ones.
//
// The memory port belongs to the GPU: req asks for it, gnt says that it is
// ours, and req stays high until the last write has been answered.
//
`default_nettype none

module blit2d #(
    parameter SRC_LINE_BITS = 4          // log2 of the words per source read (4: 64 bytes)
) (
    input  wire        clk,
    input  wire        reset_n,          // reset of the SDRAM path
    input  wire        cpu_reset_n,      // reset of the CPU: stop, but finish the memory accesses

    input  wire        reg_wr,
    input  wire [2:0]  reg_addr,
    input  wire [31:0] reg_wdata,
    output wire [31:0] reg_done,

    output wire        req,
    input  wire        gnt,

    output reg         m_arvalid,
    input  wire        m_arready,
    output reg  [25:0] m_araddr,
    output reg  [7:0]  m_arlen,
    input  wire        m_rvalid,
    input  wire [31:0] m_rdata,
    input  wire        m_rlast,

    output reg         m_awvalid,
    input  wire        m_awready,
    output wire [25:0] m_awaddr,
    output wire [7:0]  m_awlen,
    output reg         m_wvalid,
    input  wire        m_wready,
    output reg  [31:0] m_wdata,
    output reg  [3:0]  m_wstrb,
    output reg         m_wlast,
    input  wire        m_bvalid
);

localparam LB = SRC_LINE_BITS;
localparam [15:0] TAG_HIGH = 16'hB2D5;

// ---- registers ---------------------------------------------------------------
reg [25:16] ring_base;
reg [25:8]  blend_base;
reg [15:0]  tail;                        // commands issued
reg [15:0]  head;                        // commands whose pixels have all left the first stage
reg [15:0]  done;                        // commands whose pixels are in memory
reg         halt;                        // stop: no new command, the running one ends early
reg         more;                        // registered: head != tail
wire        quiet;                       // nothing runs, waits or is outstanding

always @(posedge clk) if (reg_wr) begin
    if (reg_addr == 3'd1) ring_base  <= reg_wdata[25:16];
    if (reg_addr == 3'd4) blend_base <= reg_wdata[25:8];
end
always @(posedge clk or negedge reset_n)
    if (!reset_n) begin
        tail <= 16'd0;
        halt <= 1'b1;
    end else begin
        if (halt && quiet) halt <= 1'b0;
        if (reg_wr && reg_addr == 3'd2) tail <= reg_wdata[15:0];
        if (!cpu_reset_n || (reg_wr && reg_addr == 3'd0 && reg_wdata[0])) begin
            tail <= 16'd0;
            halt <= 1'b1;
        end
    end

assign reg_done = {req, 15'd0, halt ? 16'd0 : done};
assign req      = !quiet || (more && !halt);

// ---- command sequencer -------------------------------------------------------
localparam [2:0] C_IDLE  = 3'd0,
                 C_WORDS = 3'd1,         // the words of the command
                 C_TAB   = 3'd2,         // drop the tables, look for the colour table
                 C_LOAD  = 3'd3,         // load the colour table
                 C_RUN   = 3'd4,         // decode
                 C_END   = 3'd5,         // empty the pipeline and the source queue
                 C_RETRY = 3'd6;         // wrong tag: wait, then read the command again
reg [2:0]  cs;
reg [2:0]  cw;                           // word of the command
reg [7:0]  cnt;                          // sweep and retry counter
reg        sweep;                        // tables to be dropped
reg        retry;                        // the command was not in memory yet
reg [25:8] map_a;
reg        use_map, blend, hole;
reg [9:0]  width, x0, x1;
reg [13:0] row_step;                     // -(width + pitch)

// ---- source fetch: words f_a, f_n more of them, into the source queue or the colour table store ----
reg [25:2]   f_a;
reg [14:0]   f_n;
reg          f_map;                      // destination: colour table store
reg [LB:0]   f_len;
reg          f_rq;                       // a read of f_len words is ready to go
reg          f_out;                      // one is outstanding
wire         f_idle = (f_n == 15'd0) && !f_rq && !f_out;
reg          f_room;
wire [LB:0]  f_line = {1'b1, {LB{1'b0}}} - {1'b0, f_a[LB+1:2]};           // words up to the end of the line
wire         f_short = (f_n[14:LB+1] == 0) && (f_n[LB:0] < f_line);

// ---- read channel: one read at a time ----
localparam [1:0] R_FETCH = 2'd0, R_DST = 2'd1, R_BLEND = 2'd2;
reg          rd_busy;
reg [1:0]    rd_own;
reg          d_rq, b_rq;                 // second stage: destination words, blend table line
wire         rd_beat = rd_busy && m_rvalid;
wire         rd_last = rd_beat && m_rlast;
wire         ar_free = gnt && !m_arvalid && (!rd_busy || rd_last);
wire         b_go    = ar_free && b_rq;
wire         d_go    = ar_free && !b_rq && d_rq;
wire         f_go    = ar_free && !b_rq && !d_rq && f_rq;
wire         f_beat  = rd_beat && (rd_own == R_FETCH);
wire         d_beat  = rd_beat && (rd_own == R_DST);
wire         b_beat  = rd_beat && (rd_own == R_BLEND);

// ---- source queue, 256 words ----
(* ramstyle = "M10K, no_rw_check" *) reg [31:0] sq_mem [0:255];
reg [31:0]   sq;                         // its next word
reg          sq_v;
reg [7:0]    sq_wp, sq_rp;
reg [7:0]    sq_rsv;                     // write pointer after all reads that have been issued
wire         sq_take;
wire [7:0]   sq_rpn = sq_rp + {7'd0, sq_take};
reg          sq_clear;
always @(posedge clk) begin
    if (f_beat && !f_map) sq_mem[sq_wp] <= m_rdata;
    sq <= sq_mem[sq_rpn];
end

wire cmd_word = (cs == C_WORDS) && sq_v;
wire sr_load;                            // the decoder takes a word
assign sq_take = cmd_word || sr_load;

// ---- second stage: status the sequencer needs ----
wire         stage2_empty;               // no word in the queue or on the way to memory

// ---- colour table store: 8 tables, chosen by the low address bits ----
(* ramstyle = "M10K, no_rw_check" *) reg [31:0] map_mem [0:511];
(* ramstyle = "MLAB, no_rw_check" *) reg [15:0] map_tag [0:7];            // valid, address bits 25:11
reg [31:0]   map_q;
reg [5:0]    map_w;
wire [15:0]  map_tag_q = map_tag[map_a[10:8]];
reg          map_hit;
wire         map_tag_we = (cs == C_TAB && sweep && stage2_empty) || (cs == C_LOAD && f_idle);
always @(posedge clk) if (map_tag_we)
    map_tag[(cs == C_TAB) ? cnt[2:0] : map_a[10:8]] <= (cs == C_TAB) ? 16'd0 : {1'b1, map_a[25:11]};

wire         dec_end;                    // the decoder has finished the command
wire         stage1_empty;               // no pixel between decoder and packer
wire         pack_open;                  // the packer holds a word
wire         pack_flush = (cs == C_END) && stage1_empty;

always @(posedge clk or negedge reset_n)
    if (!reset_n) begin
        cs <= C_IDLE; cw <= 3'd0; cnt <= 8'd0; sweep <= 1'b1; retry <= 1'b0;
        head <= 16'd0; done <= 16'd0; more <= 1'b0; sq_clear <= 1'b1;
        f_n <= 15'd0; f_rq <= 1'b0; f_out <= 1'b0; f_map <= 1'b0; f_room <= 1'b0;
        sq_v <= 1'b0; sq_wp <= 8'd0; sq_rp <= 8'd0; sq_rsv <= 8'd0;
    end else begin
        more <= (head != tail);
        if (stage2_empty && !pack_open && stage1_empty) done <= head;
        sq_clear <= 1'b0;

        // source queue pointers; a word written now is visible one clock later
        sq_rp <= sq_rpn;
        sq_v  <= (sq_rpn != sq_wp);
        if (f_beat && !f_map) sq_wp <= sq_wp + 8'd1;
        if (f_go && !f_map)   sq_rsv <= sq_rsv + {{(7-LB){1'b0}}, f_len};
        // registered, so one read may be on its way that it does not count yet
        f_room <= f_map || ((sq_rsv - sq_rp) < (8'd255 - (8'd2 << LB)));

        // fetch: the length of the next read first, then the request
        if (f_go) begin
            f_rq  <= 1'b0;
            f_n   <= f_n - {{(14-LB){1'b0}}, f_len};
            f_out <= 1'b1;
        end else begin
            if (f_out && rd_last) f_out <= 1'b0;
            if (!f_rq && f_n != 15'd0 && f_room) f_rq <= 1'b1;
        end

        case (cs)
        C_IDLE: begin
            cw <= 3'd0;
            if (more && !halt && gnt) begin
                f_n   <= 15'd8;
                f_map <= 1'b0;
                cs    <= C_WORDS;
            end
        end
        C_WORDS: begin
            if (cmd_word) begin
                cw <= cw + 3'd1;
                if (cw == 3'd0 && sq != {TAG_HIGH, head}) begin
                    retry <= 1'b1;
                    cs    <= C_END;
                end
                if (cw == 3'd1) begin
                    if (sq[2]) sweep <= 1'b1;
                    cs <= C_TAB;
                end
                if (cw == 3'd6) f_n <= ({1'b0, left[15:2]} + {14'd0, |{left[1:0], sq[1:0]}} +
                                        {14'd0, ({1'b0, left[1:0]} + {1'b0, sq[1:0]}) > 3'd4});
                if (cw == 3'd7) cs <= C_RUN;
            end
            if (halt) cs <= C_END;
        end
        C_TAB: begin
            // the blend unit must not use its table store while that is swept
            if (sweep) begin
                if (stage2_empty) begin
                    cnt <= cnt + 8'd1;
                    if (cnt == 8'hFF) sweep <= 1'b0;
                end
            end else if (!cnt[0]) cnt <= cnt + 8'd1;              // one clock for map_hit
            else if (!use_map || map_hit) begin
                cnt <= 8'd0;
                cs  <= C_WORDS;
            end else if (f_idle) begin
                cnt   <= 8'd0;
                f_n   <= 15'd64;
                f_map <= 1'b1;
                cs    <= C_LOAD;
            end
        end
        C_LOAD: if (f_idle) begin
            f_map <= 1'b0;
            cs    <= halt ? C_END : C_WORDS;
        end
        C_RUN: if (dec_end || halt) cs <= C_END;
        C_END: begin
            f_n <= 15'd0;                                         // drop what has not been asked for
            if (!f_go) f_rq <= 1'b0;
            if (stage1_empty && !pack_open && !f_out && !f_rq && f_n == 15'd0) begin
                sq_clear <= 1'b1;
                if (retry && !halt) cs <= C_RETRY;
                else begin
                    if (!halt) head <= head + 16'd1;
                    more <= 1'b0;                                 // compared with the new head one clock later
                    cs   <= C_IDLE;
                end
                retry <= 1'b0;
            end
        end
        C_RETRY: begin
            cnt <= cnt + 8'd1;
            if (cnt[5:0] == 6'h3F || halt) begin
                cnt <= 8'd0;
                cs  <= C_IDLE;
            end
        end
        default: cs <= C_IDLE;
        endcase
        if (sq_clear) begin
            sq_wp <= 8'd0; sq_rp <= 8'd0; sq_rsv <= 8'd0; sq_v <= 1'b0;
        end
        if (halt && quiet) begin
            head <= 16'd0; done <= 16'd0; more <= 1'b0; sweep <= 1'b1; cnt <= 8'd0;
        end
    end

// data registers of the sequencer and of the fetch
always @(posedge clk) begin
    if (!f_rq) f_len <= f_short ? f_n[LB:0] : f_line;
    if (f_go) f_a <= f_a + {{(23-LB){1'b0}}, f_len};
    if (cs == C_IDLE) f_a <= {ring_base, head[10:0], 3'd0};
    if (cs == C_TAB)  f_a <= {map_a, 6'd0};
    map_hit <= (map_tag_q == {1'b1, map_a[25:11]});
    if (f_beat && f_map) begin
        map_mem[{map_a[10:8], map_w}] <= m_rdata;
        map_w <= map_w + 6'd1;
    end
    if (cs == C_TAB) map_w <= 6'd0;
    if (cmd_word) case (cw)
        3'd1: begin map_a <= sq[25:8]; use_map <= sq[0]; blend <= sq[1]; hole <= sq[3]; end
        3'd3: begin width <= sq[9:0]; x0 <= sq[19:10]; x1 <= sq[29:20]; end
        3'd4: row_step <= ~({4'd0, width} + {2'd0, sq[31:20]}) + 14'd1;
        3'd6: f_a <= sq[25:2];
        default: ;
    endcase
end

// ---- run decoder ---------------------------------------------------------------
reg [31:0]  sr;                          // bytes at hand, the next one in the low bits
reg [3:0]   sr_z;                        // which of them are 0
reg [2:0]   sr_n;
reg [1:0]   drop;                        // bytes of the first word in front of the data
reg [15:0]  left;                        // bytes of run data not taken yet
reg         left_z;
reg [6:0]   run;                         // pixels of the run still to come
reg         run_nz, fill, need_val;
reg         in_run;                      // the run has drawn its first pixel: it stays on its row
reg [7:0]   fill_v;
reg         fill_z;
reg [10:0]  x;
reg [25:0]  a;                           // address of column x of the row
reg [9:0]   y0c, y1c;                    // rows up to the first visible one and up to their end
reg         y_vis, y_end;
reg         jump;                        // a new row since the last visible pixel
reg         q_full;                      // registered: the queue between the stages has no room to spare

wire        dec    = (cs == C_RUN) && !q_full && !y_end;
wire        byte_v = (sr_n != 3'd0) && (drop == 2'd0) && !left_z;
wire [7:0]  b      = sr[7:0];
wire        skip   = !b[7];
wire [11:0] x_w    = {1'b0, x} - {2'b0, width};
wire        past   = !x_w[11];                                    // x >= width
wire        wrap   = dec && past && !in_run;
wire        ctl    = dec && byte_v && !run_nz && !need_val && !(skip && past);
wire        val    = dec && byte_v && need_val;
wire        emit   = dec && run_nz && !need_val && (in_run || !past) && (fill || byte_v);
wire        take   = ctl || val || (emit && !fill) || ((cs == C_RUN) && (drop != 2'd0) && (sr_n != 3'd0));
wire        do_skip = ctl && skip;
wire        is_fill = (b[7:6] == 2'b10) && (b[5:0] != 6'h3F);
wire [7:0]  v      = fill ? fill_v : b;
wire        shown  = emit && y_vis && (x >= {1'b0, x0}) && (x < {1'b0, x1}) && !(hole && (fill ? fill_z : sr_z[0]));

assign sr_load = (cs == C_RUN) && sq_v && (sr_n == 3'd0 || (sr_n == 3'd1 && take));
assign dec_end = y_end || (left_z && !(run_nz && fill && !need_val));

always @(posedge clk) begin
    if (sr_load) begin
        sr   <= sq;
        sr_z <= {sq[31:24] == 8'd0, sq[23:16] == 8'd0, sq[15:8] == 8'd0, sq[7:0] == 8'd0};
    end else if (take) begin
        sr   <= {8'd0, sr[31:8]};
        sr_z <= {1'b0, sr_z[3:1]};
    end
    if (cs != C_RUN)  sr_n <= 3'd0;
    else if (sr_load) sr_n <= 3'd4;
    else if (take)    sr_n <= sr_n - 3'd1;

    if (cmd_word && cw == 3'd5) begin
        left   <= sq[15:0];
        left_z <= (sq[15:0] == 16'd0);
    end else if (take && drop == 2'd0) begin
        left   <= left - 16'd1;
        left_z <= (left == 16'd1);
    end
    if (cmd_word && cw == 3'd6)          drop <= sq[1:0];
    else if (take && drop != 2'd0)       drop <= drop - 2'd1;

    if (ctl && !skip) begin
        run      <= is_fill ? {1'b0, ~b[5:0]} : (~b[6:0] + 7'd1);
        fill     <= is_fill;
    end else if (emit) run <= run - 7'd1;
    if (cs != C_RUN) begin
        run_nz <= 1'b0; need_val <= 1'b0; in_run <= 1'b0;
    end else begin
        if (ctl && !skip) begin
            run_nz   <= 1'b1;
            need_val <= is_fill;
        end else begin
            if (emit && run == 7'd1) run_nz <= 1'b0;
            if (val) need_val <= 1'b0;
        end
        if (emit) in_run <= (run != 7'd1);
    end
    if (val) begin fill_v <= b; fill_z <= sr_z[0]; end

    if (cmd_word && cw == 3'd2) begin
        x <= 11'd0;
        a <= sq[25:0];
    end else begin
        if (wrap)                 x <= x_w[10:0];
        else if (emit || do_skip) x <= x + (do_skip ? {4'd0, b[6:0]} : 11'd1);
        if (wrap || emit || do_skip)
            a <= a + (wrap ? {{12{row_step[13]}}, row_step} : do_skip ? {19'd0, b[6:0]} : 26'd1);
    end
    if (cmd_word && cw == 3'd4) begin
        y0c   <= sq[9:0];
        y1c   <= sq[19:10];
        y_vis <= (sq[9:0] == 10'd0);
        y_end <= (sq[19:10] == 10'd0);
    end else if (wrap) begin
        y0c   <= y0c - 10'd1;
        y1c   <= y1c - 10'd1;
        y_vis <= y_vis || (y0c == 10'd1);
        y_end <= (y1c == 10'd1);
    end
    if (cs != C_RUN || wrap) jump <= 1'b1;
    else if (shown)          jump <= 1'b0;
end

// ---- colour table and packer -----------------------------------------------------
reg         p_v, p_jump;
reg [7:0]   p_val;
reg [25:0]  p_a;
always @(posedge clk) begin
    map_q  <= map_mem[{map_a[10:8], v[7:2]}];
    p_v    <= shown;
    p_val  <= v;
    p_a    <= a;
    p_jump <= jump;
end
assign stage1_empty = !p_v;
wire [7:0]  p_map = p_val[1] ? (p_val[0] ? map_q[31:24] : map_q[23:16]) : (p_val[0] ? map_q[15:8] : map_q[7:0]);
wire [7:0]  p_px  = use_map ? p_map : p_val;
wire [3:0]  p_lane = 4'd1 << p_a[1:0];

reg         k_v;                         // a word is open
reg [31:0]  k_data;
reg [3:0]   k_strb;
reg [25:2]  k_a;
reg [4:2]   k_first;                     // first word of the group
reg         k_barrier;                   // first group of a blended command
wire        same_block = k_v && !p_jump && (p_a[11:5] == k_a[11:5]);
wire        same_word  = same_block && (p_a[4:2] == k_a[4:2]);
wire        next_word  = same_block && ({1'b0, p_a[4:2]} == {1'b0, k_a[4:2]} + 4'd1);
wire        k_push     = k_v && (p_v ? !same_word : pack_flush);
wire        k_last     = !(p_v && next_word);
assign pack_open = k_v;

integer i;
always @(posedge clk or negedge reset_n)
    if (!reset_n) begin
        k_v <= 1'b0; k_barrier <= 1'b0;
    end else begin
        if (p_v) k_v <= 1'b1; else if (pack_flush) k_v <= 1'b0;
        if (cs == C_WORDS) k_barrier <= 1'b1; else if (k_push && k_last) k_barrier <= 1'b0;
    end
always @(posedge clk) if (p_v) begin
    for (i = 0; i < 4; i = i + 1) if (p_lane[i]) k_data[8*i +: 8] <= p_px;
    k_strb <= same_word ? (k_strb | p_lane) : p_lane;
    k_a    <= p_a[25:2];
    if (!same_word && !next_word) k_first <= p_a[4:2];
end

// ---- queue between the stages ------------------------------------------------------
(* ramstyle = "MLAB, no_rw_check" *) reg [35:0] g_mem [0:31];              // strobes, word
(* ramstyle = "MLAB, no_rw_check" *) reg [28:0] h_mem [0:31];              // barrier, blend, block, first word, last word
reg [4:0]   g_wp, g_rp, h_wp, h_rp;
reg [5:0]   g_n;
wire        g_pop;
wire [35:0] g_q = g_mem[g_rp];
wire [28:0] h_q = h_mem[h_rp];
wire        h_v = (h_wp != h_rp);
wire        h_pop;
always @(posedge clk) begin
    if (k_push)           g_mem[g_wp] <= {k_strb, k_data};
    if (k_push && k_last) h_mem[h_wp] <= {k_barrier && blend, blend, k_a[25:5], k_first, k_a[4:2]};
end
always @(posedge clk or negedge reset_n)
    if (!reset_n) begin
        g_wp <= 5'd0; g_rp <= 5'd0; h_wp <= 5'd0; h_rp <= 5'd0; g_n <= 6'd0; q_full <= 1'b0;
    end else begin
        if (k_push)           g_wp <= g_wp + 5'd1;
        if (k_push && k_last) h_wp <= h_wp + 5'd1;
        if (g_pop)            g_rp <= g_rp + 5'd1;
        if (h_pop)            h_rp <= h_rp + 5'd1;
        g_n    <= g_n + {5'd0, k_push} - {5'd0, g_pop};
        q_full <= (g_n >= 6'd27);
    end

// ---- second stage: groups to memory ---------------------------------------------------
// h_* is the group at hand, n_* the one after it.  The destination words of the next group are read while the group at
// hand is blended: groups of one command have no pixel in common, and the first group of a command (barrier) waits.
localparam [1:0] W_IDLE = 2'd0, W_WAIT = 2'd1, W_ADDR = 2'd2, W_DATA = 2'd3;
reg [1:0]   ws;
reg         n_v, n_bar, n_blend, n_rd;   // next group: valid, barrier, blended, its destination words have been asked for
reg [25:5]  n_block;
reg [4:2]   n_first;
reg [2:0]   n_len;
reg         h_bar, h_blend;
reg         h_slot;                      // destination buffer of the group at hand; the next one has the other
reg [25:5]  h_block;
reg [4:2]   h_first;
reg [2:0]   h_len;                       // words of the group - 1
reg [2:0]   w_i;                         // word of the group
reg [5:0]   b_open;                      // writes not answered yet
reg         b_open_nz;
wire        w_free = !m_wvalid || m_wready;
wire        w_plain = (ws == W_DATA) && !h_blend && w_free;
wire        w_blend;                     // a blended word is complete
wire        l_word;                      // the blend unit has read a word of the queue
wire [31:0] w_blend_data;
wire [3:0]  w_blend_strb;
wire        w_end = (w_plain || w_blend) && (w_i == h_len);
wire        n_take  = n_v && (ws == W_IDLE);
wire        n_early = n_v && n_blend && !n_bar && !n_rd && !d_rq && (ws == W_ADDR || ws == W_DATA);   // not past a barrier that waits
assign h_pop    = h_v && gnt && (!n_v || n_take);
assign g_pop    = w_plain || l_word;
assign m_awaddr = {h_block, h_first, 2'b00};
assign m_awlen  = {5'd0, h_len};
assign stage2_empty = (g_n == 6'd0) && (ws == W_IDLE) && !m_wvalid && !b_open_nz && !h_v && !n_v;
assign quiet    = (cs == C_IDLE) && stage2_empty && stage1_empty && !pack_open && !rd_busy && !m_arvalid;

wire [5:0]  b_open_n = b_open + {5'd0, m_awvalid && m_awready} - {5'd0, m_bvalid && b_open_nz};
always @(posedge clk or negedge reset_n)
    if (!reset_n) begin
        ws <= W_IDLE; m_awvalid <= 1'b0; m_wvalid <= 1'b0; d_rq <= 1'b0; b_open <= 6'd0; b_open_nz <= 1'b0;
        n_v <= 1'b0; n_rd <= 1'b0;
    end else begin
        if (h_pop) n_v <= 1'b1; else if (n_take) n_v <= 1'b0;
        if (h_pop) n_rd <= 1'b0; else if (n_early) n_rd <= 1'b1;
        b_open    <= b_open_n;
        b_open_nz <= (b_open_n != 6'd0);
        if (d_go) d_rq <= 1'b0;
        if (n_early) d_rq <= 1'b1;
        if (m_wready) m_wvalid <= 1'b0;
        if (w_plain || w_blend) m_wvalid <= 1'b1;
        case (ws)
        W_IDLE: if (n_take) begin
            ws        <= (n_blend && !n_rd) ? W_WAIT : W_ADDR;
            m_awvalid <= !(n_blend && !n_rd);
        end
        W_WAIT: if ((!h_bar || !b_open_nz) && !d_rq) begin
            d_rq      <= 1'b1;
            m_awvalid <= 1'b1;
            ws        <= W_ADDR;
        end
        W_ADDR: if (m_awready) begin
            m_awvalid <= 1'b0;
            ws        <= W_DATA;
        end
        W_DATA: if (w_end) ws <= W_IDLE;
        endcase
    end
always @(posedge clk) begin
    if (h_pop) begin
        {n_bar, n_blend, n_block, n_first} <= h_q[28:3];
        n_len <= h_q[2:0] - h_q[5:3];
    end
    if (n_take) begin
        {h_bar, h_blend, h_block, h_first, h_len} <= {n_bar, n_blend, n_block, n_first, n_len};
        h_slot <= !h_slot;
    end
    if (ws != W_DATA) w_i <= 3'd0; else if (w_plain || w_blend) w_i <= w_i + 3'd1;
    if (w_plain || w_blend) begin
        m_wdata <= h_blend ? w_blend_data : g_q[31:0];
        m_wstrb <= h_blend ? w_blend_strb : g_q[35:32];
        m_wlast <= (w_i == h_len);
    end
end

// ---- blend unit ---------------------------------------------------------------------------
// Store of the blend table: 2 x 256 lines of 8 bytes, line = {row, column[7:3]}, set = its low bits ^ the row.
(* ramstyle = "MLAB, no_rw_check" *) reg [31:0] d_mem [0:15];               // destination words of two groups
reg [3:0]   d_n [0:1];                   // of them have arrived
reg [25:2]  d_a;                         // read of destination words: address, words - 1, buffer
reg [2:0]   d_len;
reg         d_slot, rd_slot;
reg [2:0]   l_i;                         // word and byte that enter the unit
reg [1:0]   l_b;
reg         l_all;                       // the last byte of the group has entered
wire        l_v0 = (ws == W_DATA) && h_blend && !l_all && ({1'b0, l_i} < d_n[h_slot]);
wire        l_adv;
wire [31:0] d_q  = d_mem[{h_slot, l_i}];
wire [7:0]  l_s0 = l_b[1] ? (l_b[0] ? g_q[31:24] : g_q[23:16]) : (l_b[0] ? g_q[15:8] : g_q[7:0]);
wire [7:0]  l_d0 = l_b[1] ? (l_b[0] ? d_q[31:24] : d_q[23:16]) : (l_b[0] ? d_q[15:8] : d_q[7:0]);
assign      l_word = l_v0 && l_adv && (l_b == 2'd3);

reg         l_v, l_st;                   // looked up: valid, pixel is drawn
reg [1:0]   l_lane;
reg [7:0]   l_s, l_d;
reg         l_fill;                      // its line is being read
reg         l_way;                       // way of the next line
reg         l_beat;
wire        l_last = l_v && (l_lane == 2'd3);
(* ramstyle = "M10K, no_rw_check" *) reg [31:0] t_mem0 [0:511];
(* ramstyle = "M10K, no_rw_check" *) reg [31:0] t_mem1 [0:511];
(* ramstyle = "M10K, no_rw_check" *) reg [11:0] t_tag [0:255];              // per way: valid, row[7:3]
reg [31:0]  t_q0, t_q1;
reg [11:0]  t_tq;
wire [7:0]  l_set1 = {l_s[2:0], l_d[7:3]} ^ l_s;
wire [7:0]  l_set0 = {l_s0[2:0], l_d0[7:3]} ^ l_s0;
wire [8:0]  t_ra   = l_fill ? {l_set1, l_d[2]} : {l_set0, l_d0[2]};
wire        t_sweep = (cs == C_TAB) && sweep && stage2_empty;
wire        t_end  = b_beat && m_rlast;
wire [5:0]  t_new  = {1'b1, l_s[7:3]};
wire        t_en   = l_fill || w_free || !l_last;                 // a finished word that has to wait keeps its data
always @(posedge clk) begin
    if (t_en) begin
        t_q0 <= t_mem0[t_ra];
        t_q1 <= t_mem1[t_ra];
        t_tq <= t_tag[t_ra[8:1]];
    end
    if (b_beat && !l_way) t_mem0[{l_set1, l_beat}] <= m_rdata;
    if (b_beat &&  l_way) t_mem1[{l_set1, l_beat}] <= m_rdata;
    if (t_sweep || t_end) t_tag[t_sweep ? cnt : l_set1] <= t_sweep ? 12'd0 : l_way ? {t_new, t_tq[5:0]} : {t_tq[11:6], t_new};
end
wire        hit0 = (t_tq[5:0]  == t_new);
wire        hit1 = (t_tq[11:6] == t_new);
wire        l_wait = l_v && l_st && !hit0 && !hit1;
assign      l_adv  = !l_fill && !l_wait && !(l_last && !w_free);
wire [31:0] t_w  = hit1 ? t_q1 : t_q0;
wire [7:0]  t_b  = l_d[1] ? (l_d[0] ? t_w[31:24] : t_w[23:16]) : (l_d[0] ? t_w[15:8] : t_w[7:0]);
reg [23:0]  o_data;
reg [2:0]   o_strb;
assign      w_blend = l_last && l_adv;
assign      w_blend_data = {t_b, o_data};
assign      w_blend_strb = {l_st, o_strb};
reg         l_tail;                      // the line has been written, one more clock to read it back

always @(posedge clk or negedge reset_n)
    if (!reset_n) begin
        l_v <= 1'b0; l_fill <= 1'b0; l_way <= 1'b0; b_rq <= 1'b0; l_tail <= 1'b0; l_beat <= 1'b0;
    end else begin
        if (l_adv) l_v <= l_v0;
        if (b_go) b_rq <= 1'b0;
        if (l_wait && !l_fill) begin
            l_fill <= 1'b1;
            b_rq   <= 1'b1;
            l_beat <= 1'b0;
        end
        if (b_beat) l_beat <= 1'b1;
        l_tail <= t_end;
        if (t_end) l_way <= !l_way;
        if (l_tail) l_fill <= 1'b0;
    end
always @(posedge clk) begin
    if (d_beat) begin
        d_mem[{rd_slot, d_n[rd_slot][2:0]}] <= m_rdata;
        d_n[rd_slot] <= d_n[rd_slot] + 4'd1;
    end
    if (d_go) rd_slot <= d_slot;
    if (n_early) begin
        d_a <= {n_block, n_first}; d_len <= n_len; d_slot <= !h_slot; d_n[!h_slot] <= 4'd0;
    end else if (ws == W_WAIT && !d_rq) begin
        d_a <= {h_block, h_first}; d_len <= h_len; d_slot <= h_slot; d_n[h_slot] <= 4'd0;
    end
    if (ws != W_DATA) begin
        l_i <= 3'd0; l_b <= 2'd0; l_all <= 1'b0;
    end else if (l_v0 && l_adv) begin
        l_b <= l_b + 2'd1;
        if (l_b == 2'd3) begin
            l_i <= l_i + 3'd1;
            if (l_i == h_len) l_all <= 1'b1;
        end
    end
    if (l_adv) begin
        l_s <= l_s0; l_d <= l_d0; l_lane <= l_b;
        l_st <= l_b[1] ? (l_b[0] ? g_q[35] : g_q[34]) : (l_b[0] ? g_q[33] : g_q[32]);
        if (l_v) begin
            if (l_lane == 2'd0) begin o_data[7:0]   <= t_b; o_strb[0] <= l_st; end
            if (l_lane == 2'd1) begin o_data[15:8]  <= t_b; o_strb[1] <= l_st; end
            if (l_lane == 2'd2) begin o_data[23:16] <= t_b; o_strb[2] <= l_st; end
        end
    end
end

// ---- read channel ---------------------------------------------------------------------------
wire [25:8] b_row = blend_base + {10'd0, l_s};
always @(posedge clk or negedge reset_n)
    if (!reset_n) begin
        m_arvalid <= 1'b0; rd_busy <= 1'b0;
    end else begin
        if (m_arready) m_arvalid <= 1'b0;
        if (rd_last)   rd_busy <= 1'b0;
        if (b_go || d_go || f_go) begin
            m_arvalid <= 1'b1;
            rd_busy   <= 1'b1;
        end
    end
always @(posedge clk) if (ar_free) begin
    rd_own   <= b_rq ? R_BLEND : d_rq ? R_DST : R_FETCH;
    m_araddr <= b_rq ? {b_row, l_d[7:3], 3'd0} : d_rq ? {d_a, 2'b00} : {f_a, 2'b00};
    m_arlen  <= b_rq ? 8'd1 : d_rq ? {5'd0, d_len} : {{(7-LB){1'b0}}, f_len} - 8'd1;
end

`ifdef BLIT_PROBE
// ---- simulation only: what the two stages wait for, printed when the last command is done ----
reg [31:0] pr [0:31]; reg pr_on = 1'b0; integer pi;
initial for (pi = 0; pi < 32; pi = pi + 1) pr[pi] = 0;
always @(posedge clk) begin
    if (req) begin
        pr_on <= 1'b1; pr[0] <= pr[0] + 1;
        case (cs)
        C_IDLE: pr[1] <= pr[1] + 1;                                   // no command
        C_WORDS: pr[2] <= pr[2] + 1;                                  // reading the command
        C_TAB: if (sweep) pr[3] <= pr[3] + 1; else pr[4] <= pr[4] + 1; // tables dropped, looked up
        C_LOAD: pr[5] <= pr[5] + 1;                                   // colour table load
        C_RUN: if (q_full) pr[6] <= pr[6] + 1;                        // second stage behind
               else if (y_end || dec_end) pr[7] <= pr[7] + 1;
               else if (emit) pr[8] <= pr[8] + 1;                     // a pixel
               else if (ctl || val || wrap) pr[9] <= pr[9] + 1;       // control byte, new row
               else pr[10] <= pr[10] + 1;                             // no source byte
        default: pr[11] <= pr[11] + 1;                                // end, retry
        endcase
        case (ws)
        W_IDLE: if (h_v) pr[13] <= pr[13] + 1; else pr[12] <= pr[12] + 1; // next group, no group
        W_WAIT: pr[14] <= pr[14] + 1;                                 // barrier
        W_ADDR: pr[15] <= pr[15] + 1;                                 // address not taken
        W_DATA: if (!h_blend) begin if (w_free) pr[16] <= pr[16] + 1; else pr[17] <= pr[17] + 1; end
                else if (l_fill || l_wait) pr[18] <= pr[18] + 1;      // blend table line
                else if (!l_v0 && !l_v && !l_all) pr[19] <= pr[19] + 1; // destination words
                else if (!l_adv) pr[20] <= pr[20] + 1;                // write data not taken
                else pr[21] <= pr[21] + 1;                            // blending
        endcase
        if (rd_busy) pr[22 + rd_own] <= pr[22 + rd_own] + 1;          // read open: fetch, destination, blend table
        if (b_open_nz) pr[25] <= pr[25] + 1;                          // writes open
        if (f_go) pr[26] <= pr[26] + 1; if (d_go) pr[27] <= pr[27] + 1; if (b_go) pr[28] <= pr[28] + 1; if (m_awvalid && m_awready) pr[29] <= pr[29] + 1;
        if (!rd_busy && !b_open_nz) pr[30] <= pr[30] + 1;             // nothing open at the memory
    end else if (pr_on) begin
        pr_on <= 1'b0;
        $display("BLITP total %0d | cs idle %0d words %0d sweep %0d tab %0d load %0d | run full %0d end %0d pixel %0d ctl %0d nosrc %0d | tail %0d", pr[0], pr[1], pr[2], pr[3], pr[4], pr[5], pr[6], pr[7], pr[8], pr[9], pr[10], pr[11]);
        $display("BLITQ ws none %0d next %0d barrier %0d addr %0d data %0d datawait %0d | table %0d dest %0d bwait %0d blend %0d | open fetch %0d dest %0d table %0d writes %0d nothing %0d | n fetch %0d dest %0d table %0d writes %0d", pr[12], pr[13], pr[14], pr[15], pr[16], pr[17], pr[18], pr[19], pr[20], pr[21], pr[22], pr[23], pr[24], pr[25], pr[30], pr[26], pr[27], pr[28], pr[29]);
        for (pi = 0; pi < 32; pi = pi + 1) pr[pi] <= 0;
    end
end
`endif

endmodule
`default_nettype wire
