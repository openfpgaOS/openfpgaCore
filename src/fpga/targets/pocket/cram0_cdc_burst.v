//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

// CRAM0 CPU bridge with burst reads (INCLUDE_CRAM0_BURST).
//
// Same AXI slave and write path as cram0_cdc.v. Reads differ: CRAM0 is
// uncached, so a copy loop arrives as one-word AXI reads, and each one used
// to pay a full clock crossing plus a chip access. Here a read that misses
// fetches from the requested word to the end of its 128-byte line in one
// chip burst, into a 32-word dual-clock RAM. The CPU takes each word as soon
// as it has crossed; later reads of the line are answered from the RAM.
//
// The buffer is a copy, so it must never outlive the data:
//   - a CPU write to CRAM0 drops it, and waits for a running fill first;
//   - it is dropped for as long as the CPU does not own CRAM0 (cpu_owner = 0);
//     the bridge can write CRAM0 only then.
// A fill can still be running when firmware hands CRAM0 to the bridge (the
// CPU read only part of the line). It is at most one 128-byte burst, its data
// is dropped, and cram1_controller queues the bridge's command behind it.
//
// Crossing: the request crosses as a toggle with stable payload, as before.
// Fill progress crosses as a Gray-coded count of words ever written to the
// RAM. The end of a fill crosses as a toggle with one more synchroniser stage
// than the count, so the count is settled when the CPU side sees the end.

`default_nettype none

module cram0_cdc_burst (
    // ---- CPU side (clk_cpu): AXI4 slave ----
    input  wire        clk_cpu,
    input  wire        reset_n_cpu,
    input  wire        cpu_owner,      // CRAM0_MODE: 1 = CPU owns CRAM0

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

    input  wire        s_axi_wvalid,
    output reg         s_axi_wready,
    input  wire [31:0] s_axi_wdata,
    input  wire [3:0]  s_axi_wstrb,
    input  wire        s_axi_wlast,

    output reg         s_axi_bvalid,
    input  wire        s_axi_bready,
    output reg  [1:0]  s_axi_bresp,

    // ---- Controller side (clk_bridge) ----
    input  wire        clk_bridge,
    input  wire        reset_n_bridge,

    output reg         b_word_wr,
    output reg  [21:0] b_word_addr,
    output reg  [31:0] b_word_wdata,
    output reg  [3:0]  b_word_wstrb,
    input  wire        b_word_busy,

    output reg         b_burst_rd,
    output reg  [4:0]  b_burst_len,    // words - 1
    input  wire [31:0] b_burst_q,
    input  wire        b_burst_q_valid,
    input  wire        b_burst_busy
);

function [6:0] gray2bin(input [6:0] g);
    integer i;
    begin
        gray2bin[6] = g[6];
        for (i = 5; i >= 0; i = i - 1) gray2bin[i] = gray2bin[i+1] ^ g[i];
    end
endfunction

// Line buffer: written in clk_bridge, read in clk_cpu. A word is read only
// after the count that covers it has crossed, so no word is read while it is
// being written.
(* ramstyle = "MLAB, no_rw_check" *) reg [31:0] linebuf [0:31];

// ============================================================
// CPU side
// ============================================================
localparam [2:0] C_IDLE    = 3'd0;
localparam [2:0] C_RD      = 3'd1;  // c_addr valid: answer, wait, or start a fill
localparam [2:0] C_RD_RESP = 3'd2;
localparam [2:0] C_WR_REQ  = 3'd3;
localparam [2:0] C_WR_WAIT = 3'd4;
localparam [2:0] C_WR_RESP = 3'd5;

reg [2:0]  c_state;
reg [23:2] c_addr;
reg [7:0]  c_len;
reg [7:0]  c_beat;
reg [31:0] c_wdata;
reg [3:0]  c_wstrb;
reg        c_is_write;
reg        c_wr_err;
reg        req_toggle_cpu;

// Request payload for a read. Separate from c_addr: the CPU side moves on to
// later beats while the fill still runs.
reg [23:2] req_addr;

reg        line_valid;      // line[] holds (or is receiving) tag's words
reg [23:7] line_tag;
reg [4:0]  line_first;      // first word of the fill
reg [6:0]  line_base;       // word count when the fill started
reg        filling;
reg        fill_error;      // the fill ended by watchdog; answer SLVERR

reg  [6:0] cnt_gray_b;                                  // clk_bridge
(* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED" *)
reg  [6:0] cnt_s1, cnt_s2;
(* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED" *)
reg  [2:0] resp_sync;
reg        resp_prev;
reg        resp_toggle_b, resp_err_b;                   // clk_bridge
reg        err_s1, err_s2;

wire       resp_edge = resp_sync[2] != resp_prev;
wire [6:0] cnt_cpu   = gray2bin(cnt_s2);
wire [6:0] cnt_got   = cnt_cpu - line_base;
wire [4:0] word_idx  = c_addr[6:2];
wire       line_hit  = line_valid && (c_addr[23:7] == line_tag) && (word_idx >= line_first);
wire       word_here = cnt_got > {2'b00, word_idx - line_first};
wire       c_beat_is_last = (c_beat == c_len);

always @(posedge clk_cpu or negedge reset_n_cpu) begin
    if (!reset_n_cpu) begin
        c_state        <= C_IDLE;
        c_addr         <= 22'd0;
        c_len          <= 8'd0;
        c_beat         <= 8'd0;
        c_wdata        <= 32'd0;
        c_wstrb        <= 4'd0;
        c_is_write     <= 1'b0;
        c_wr_err       <= 1'b0;
        req_toggle_cpu <= 1'b0;
        req_addr       <= 22'd0;
        line_valid     <= 1'b0;
        line_tag       <= 17'd0;
        line_first     <= 5'd0;
        line_base      <= 7'd0;
        filling        <= 1'b0;
        fill_error     <= 1'b0;
        cnt_s1 <= 7'd0; cnt_s2 <= 7'd0;
        resp_sync <= 3'd0; resp_prev <= 1'b0;
        err_s1 <= 1'b0; err_s2 <= 1'b0;
        s_axi_arready <= 1'b0; s_axi_awready <= 1'b0; s_axi_wready <= 1'b0;
        s_axi_rvalid  <= 1'b0; s_axi_rdata   <= 32'd0;
        s_axi_rresp   <= 2'b00; s_axi_rlast  <= 1'b0;
        s_axi_bvalid  <= 1'b0; s_axi_bresp   <= 2'b00;
    end else begin
        s_axi_arready <= 1'b0;
        s_axi_awready <= 1'b0;
        s_axi_wready  <= 1'b0;
        if (s_axi_rvalid && s_axi_rready) s_axi_rvalid <= 1'b0;
        if (s_axi_bvalid && s_axi_bready) s_axi_bvalid <= 1'b0;

        cnt_s1 <= cnt_gray_b;  cnt_s2 <= cnt_s1;
        err_s1 <= resp_err_b;  err_s2 <= err_s1;
        resp_sync <= {resp_sync[1:0], resp_toggle_b};
        resp_prev <= resp_sync[2];

        // End of a fill (writes use the same toggle, in C_WR_WAIT, and never
        // overlap a fill).
        if (resp_edge && filling) begin
            filling <= 1'b0;
            if (err_s2) begin
                line_valid <= 1'b0;
                fill_error <= 1'b1;
            end
        end

        case (c_state)
        C_IDLE: begin
            if (s_axi_arvalid) begin
                s_axi_arready <= 1'b1;
                c_addr        <= s_axi_araddr[23:2];
                c_len         <= s_axi_arlen;
                c_beat        <= 8'd0;
                c_state       <= C_RD;
            end else if (s_axi_awvalid) begin
                s_axi_awready <= 1'b1;
                c_addr        <= s_axi_awaddr[23:2];
                c_len         <= s_axi_awlen;
                c_beat        <= 8'd0;
                c_wr_err      <= 1'b0;
                line_valid    <= 1'b0;
                c_state       <= C_WR_REQ;
            end
        end

        C_RD: begin
            if (fill_error) begin
                fill_error   <= 1'b0;
                s_axi_rvalid <= 1'b1;
                s_axi_rdata  <= 32'hDEADC0DE;
                s_axi_rresp  <= 2'b10;
                s_axi_rlast  <= c_beat_is_last;
                c_state      <= C_RD_RESP;
            end else if (line_hit) begin
                if (word_here) begin
                    s_axi_rvalid <= 1'b1;
                    s_axi_rdata  <= linebuf[word_idx];
                    s_axi_rresp  <= 2'b00;
                    s_axi_rlast  <= c_beat_is_last;
                    c_state      <= C_RD_RESP;
                end
            end else if (!filling) begin
                line_valid     <= 1'b1;
                line_tag       <= c_addr[23:7];
                line_first     <= word_idx;
                line_base      <= cnt_cpu;
                filling        <= 1'b1;
                req_addr       <= c_addr;
                c_is_write     <= 1'b0;
                req_toggle_cpu <= ~req_toggle_cpu;
            end
        end

        C_RD_RESP: begin
            if (!s_axi_rvalid) begin
                if (c_beat_is_last) c_state <= C_IDLE;
                else begin
                    c_beat  <= c_beat + 8'd1;
                    c_addr  <= c_addr + 22'd1;
                    c_state <= C_RD;
                end
            end
        end

        C_WR_REQ: begin
            if (s_axi_wvalid && !filling) begin
                s_axi_wready   <= 1'b1;
                c_wdata        <= s_axi_wdata;
                c_wstrb        <= s_axi_wstrb;
                req_addr       <= c_addr;
                c_is_write     <= 1'b1;
                req_toggle_cpu <= ~req_toggle_cpu;
                c_state        <= C_WR_WAIT;
            end
        end

        C_WR_WAIT: begin
            if (resp_edge) begin
                c_wr_err <= c_wr_err | err_s2;
                if (c_beat_is_last) begin
                    s_axi_bvalid <= 1'b1;
                    s_axi_bresp  <= (c_wr_err | err_s2) ? 2'b10 : 2'b00;
                    c_state      <= C_WR_RESP;
                end else begin
                    c_beat  <= c_beat + 8'd1;
                    c_addr  <= c_addr + 22'd1;
                    c_state <= C_WR_REQ;
                end
            end
        end

        C_WR_RESP: if (!s_axi_bvalid) c_state <= C_IDLE;

        default: c_state <= C_IDLE;
        endcase

        // Last, so that it wins over a fill started in this same cycle. Such
        // a read (CPU does not own CRAM0) is never answered by the
        // controller and ends in the watchdog, as with cram0_cdc.
        if (!cpu_owner && !(c_state == C_RD)) line_valid <= 1'b0;
    end
end

// ============================================================
// Controller side
// ============================================================
localparam [1:0] B_IDLE = 2'd0;
localparam [1:0] B_WR   = 2'd1;
localparam [1:0] B_FILL = 2'd2;

// As in cram0_cdc: an access the controller never sees (the bridge owns
// CRAM0) must end as a bus error instead of stopping the machine.
localparam [11:0] B_WAIT_LIMIT = 12'd2048;

reg [1:0]  b_state;
(* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED" *)
reg [2:0]  req_sync;
reg        req_prev;
`ifdef INCLUDE_LEAN_CDC
// The CPU side holds the request until it sees the answer (a fill holds
// req_addr until the line is complete), so its registers are read directly.
wire [21:0] b_addr_s2  = req_addr;
wire [31:0] b_wdata_s2 = c_wdata;
wire [3:0]  b_wstrb_s2 = c_wstrb;
wire        b_iswr_s2  = c_is_write;
`else
reg [21:0] b_addr_s1,  b_addr_s2;
reg [31:0] b_wdata_s1, b_wdata_s2;
reg [3:0]  b_wstrb_s1, b_wstrb_s2;
reg        b_iswr_s1,  b_iswr_s2;
`endif
reg        b_pending;
reg        b_busy_seen;
reg [11:0] b_wait_cnt;
reg [4:0]  b_fill_idx;
reg [6:0]  cnt_bin_b;
wire [6:0] cnt_bin_next = cnt_bin_b + 7'd1;

always @(posedge clk_bridge)
    if (b_state == B_FILL && b_burst_q_valid) linebuf[b_fill_idx] <= b_burst_q;

always @(posedge clk_bridge or negedge reset_n_bridge) begin
    if (!reset_n_bridge) begin
        b_state <= B_IDLE;
        req_sync <= 3'd0; req_prev <= 1'b0;
`ifndef INCLUDE_LEAN_CDC
        b_addr_s1 <= 22'd0; b_addr_s2 <= 22'd0;
        b_wdata_s1 <= 32'd0; b_wdata_s2 <= 32'd0;
        b_wstrb_s1 <= 4'd0; b_wstrb_s2 <= 4'd0;
        b_iswr_s1 <= 1'b0; b_iswr_s2 <= 1'b0;
`endif
        b_pending <= 1'b0; b_busy_seen <= 1'b0; b_wait_cnt <= 12'd0;
        b_word_wr <= 1'b0; b_word_addr <= 22'd0; b_word_wdata <= 32'd0; b_word_wstrb <= 4'd0;
        b_burst_rd <= 1'b0; b_burst_len <= 5'd0; b_fill_idx <= 5'd0;
        cnt_bin_b <= 7'd0; cnt_gray_b <= 7'd0;
        resp_toggle_b <= 1'b0; resp_err_b <= 1'b0;
    end else begin
        b_word_wr  <= 1'b0;
        b_burst_rd <= 1'b0;

        req_sync   <= {req_sync[1:0], req_toggle_cpu};
`ifndef INCLUDE_LEAN_CDC
        b_addr_s1  <= req_addr;   b_addr_s2  <= b_addr_s1;
        b_wdata_s1 <= c_wdata;    b_wdata_s2 <= b_wdata_s1;
        b_wstrb_s1 <= c_wstrb;    b_wstrb_s2 <= b_wstrb_s1;
        b_iswr_s1  <= c_is_write; b_iswr_s2  <= b_iswr_s1;
`endif

        if (req_sync[2] != req_prev) begin
            req_prev  <= req_sync[2];
            b_pending <= 1'b1;
        end

        case (b_state)
        B_IDLE: begin
            b_wait_cnt  <= 12'd0;
            b_busy_seen <= 1'b0;
            if (b_pending && !b_word_busy && !b_burst_busy) begin
                b_pending    <= 1'b0;
                b_word_addr  <= b_addr_s2;
                b_word_wdata <= b_wdata_s2;
                b_word_wstrb <= b_wstrb_s2;
                b_burst_len  <= ~b_addr_s2[4:0];        // to the end of the line
                b_fill_idx   <= b_addr_s2[4:0];
                b_word_wr    <= b_iswr_s2;
                b_burst_rd   <= !b_iswr_s2;
                b_state      <= b_iswr_s2 ? B_WR : B_FILL;
            end
        end

        B_WR: begin
            b_wait_cnt <= b_wait_cnt + 12'd1;
            if (b_word_busy) b_busy_seen <= 1'b1;
            if ((b_busy_seen && !b_word_busy) || b_wait_cnt >= B_WAIT_LIMIT) begin
                resp_err_b    <= !(b_busy_seen && !b_word_busy);
                resp_toggle_b <= ~resp_toggle_b;
                b_state       <= B_IDLE;
            end
        end

        B_FILL: begin
            b_wait_cnt <= b_wait_cnt + 12'd1;
            if (b_burst_q_valid) begin
                cnt_bin_b  <= cnt_bin_next;
                cnt_gray_b <= cnt_bin_next ^ (cnt_bin_next >> 1);
                b_fill_idx <= b_fill_idx + 5'd1;
            end
            if ((b_burst_q_valid && b_fill_idx == 5'd31) || b_wait_cnt >= B_WAIT_LIMIT) begin
                resp_err_b    <= !(b_burst_q_valid && b_fill_idx == 5'd31);
                resp_toggle_b <= ~resp_toggle_b;
                b_state       <= B_IDLE;
            end
        end

        default: b_state <= B_IDLE;
        endcase
    end
end

endmodule
