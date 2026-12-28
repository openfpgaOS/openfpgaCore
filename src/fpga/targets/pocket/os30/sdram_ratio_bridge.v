//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

// sdram_ratio_bridge.v: AXI subset between the SDRAM arbiter (s_clk, 95 MHz) and the SDRAM slave (m_clk, 142.5 MHz), both clocks from one PLL
// at the fixed ratio 2:3. The clocks are related, so every crossing is a plain register-to-register path that timing analysis
// covers; one register per pointer instead of Gray code and two synchronisers. Reads and writes stay in order in one command queue, which the early write
// acknowledge needs. scan_req and scan_done are pulses. wx and rx are second copies of the pointers that drive only the register on the other side.
//
// 4:3: edges of m_clk e0..e3 at 0, 7.9, 15.8, 23.7 ns, of s_clk s0..s2 at 0, 10.5, 21.1 ns, then again. Two pairs are only 2.6 ns apart: e1 to s1 and s2 to
// e3. The fast side knows where it is in this pattern and leaves these two out: it does not change a pointer copy at e1 (it follows at e2 and arrives at s2)
// and does not take one at e3 (it comes at e0). All crossings then have 5.26 ns; the constraints say so (set_max_delay). Only ph_tog to ph_t1, which finds
// the pattern, has to make 2.6 ns: one bit, one hop.
`default_nettype none
module sdram_ratio_fifo #(parameter WIDTH = 32, parameter ADDR_BITS = 3, parameter WFAST = 0, parameter HEAD = 0) (
    input wire wclk, rclk, reset_n, input wire f_launch, f_capture,   // fast side (the writer with WFAST = 1): pointer copies may change, may be taken at the coming edge
    input wire wvalid, output wire wready, input wire [WIDTH-1:0] wdata,
    output wire rvalid, input wire rready, output wire [WIDTH-1:0] rdata);
    (* ramstyle = "MLAB, no_rw_check" *) reg [WIDTH-1:0] mem [0:(1<<ADDR_BITS)-1];
    (* preserve *) reg [ADDR_BITS:0] wbin, rbin, rq_w, wq_r;
    (* preserve, dont_replicate *) reg [ADDR_BITS:0] wx, rx;
    (* preserve *) reg wrst, rrst;
    wire w_launch = WFAST ? f_launch : 1'b1, w_capture = WFAST ? f_capture : 1'b1, r_launch = WFAST ? 1'b1 : f_launch, r_capture = WFAST ? 1'b1 : f_capture;
    wire push = wvalid && wready, pop = rvalid && rready; wire [ADDR_BITS:0] wnext = wbin + push, rnext = rbin + pop; wire [ADDR_BITS:0] used = wbin - wq_r;
    assign wready = !used[ADDR_BITS];
    // HEAD: valid and the top HEAD bits of the word come from registers that hold what the compare and the memory would give in this cycle.
    // These bits have ordinary registers as storage: they are written together with wx and have the same time to the reader (set_max_delay).
    // The other bits stay in the MLAB, which writes half a clock later, and are read as before, one more m_clk after the pointer.
    generate if (HEAD) begin : g_head
        reg rv_r; reg [ADDR_BITS:0] rbin_p1; reg [HEAD-1:0] hd_r;
        (* ramstyle = "logic" *) reg [HEAD-1:0] hm [0:(1<<ADDR_BITS)-1];
        wire [ADDR_BITS:0] rq_n = r_capture ? wx : rq_w;
        always @(posedge wclk) if (push) hm[wbin[ADDR_BITS-1:0]] <= wdata[WIDTH-1 -: HEAD];
        always @(posedge rclk) begin
            if (!rrst) begin rv_r <= 1'b0; rbin_p1 <= 1; end
            else begin rv_r <= pop ? (rq_n != rbin_p1) : (rq_n != rbin); if (pop) rbin_p1 <= rbin_p1 + 1'b1; end
            hd_r <= hm[pop ? rbin_p1[ADDR_BITS-1:0] : rbin[ADDR_BITS-1:0]];
`ifdef TEST_HEAD_RACE
            if (HEAD != `TEST_HEAD_RACE)
            // Test: a slot that has just been written, or is written at this edge, reads as rubbish while its pointer has not arrived. Nothing may change.
            if (pop ? (rq_n == rbin_p1) : (rq_n == rbin)) hd_r <= {HEAD{1'b1}} ^ hm[pop ? rbin_p1[ADDR_BITS-1:0] : rbin[ADDR_BITS-1:0]];
`endif
        end
        wire [WIDTH-1:0] rd_m = mem[rbin[ADDR_BITS-1:0]];
        assign rvalid = rv_r; assign rdata = {hd_r, rd_m[WIDTH-HEAD-1:0]};
`ifdef VERILATOR
        always @(posedge rclk) if (rrst) begin
            if (rv_r != (rq_w != rbin)) $fatal(1, "MISMATCH fifo head valid");
            if (rv_r && hd_r != rd_m[WIDTH-1 -: HEAD]) $fatal(1, "MISMATCH fifo head data");
        end
`endif
    end else begin : g_plain
        assign rvalid = rq_w != rbin; assign rdata = mem[rbin[ADDR_BITS-1:0]];
    end endgenerate
    always @(posedge wclk) if (push) mem[wbin[ADDR_BITS-1:0]] <= wdata;
    always @(posedge wclk) begin wrst <= reset_n; if (!wrst) begin wbin <= 0; wx <= 0; wq_r <= 0; end else begin if (w_capture) wq_r <= rx; wbin <= wnext; if (w_launch) wx <= wnext; end end
    always @(posedge rclk) begin rrst <= reset_n; if (!rrst) begin rbin <= 0; rx <= 0; rq_w <= 0; end else begin if (r_capture) rq_w <= wx; rbin <= rnext; if (r_launch) rx <= rnext; end end
endmodule
module sdram_ratio_bridge (
    input wire s_clk, m_clk, reset_n,
`ifdef SDRAM_FRAME_CLK
    input wire frame_clk,   // rises where the edges of both clocks meet
`endif
    input wire s_arvalid, output wire s_arready, input wire [31:0] s_araddr, input wire [7:0] s_arlen,
    output wire s_rvalid, input wire s_rready, output wire [31:0] s_rdata, output wire [1:0] s_rresp, output wire s_rlast,
    input wire s_awvalid, output wire s_awready, input wire [31:0] s_awaddr, input wire [7:0] s_awlen, input wire s_wcont,
    input wire s_wvalid, output wire s_wready, input wire [31:0] s_wdata, input wire [3:0] s_wstrb, input wire s_wlast,
    output wire s_bvalid, output wire [1:0] s_bresp, output wire s_bcommit,
    output wire m_arvalid, input wire m_arready, output wire [31:0] m_araddr, output wire [7:0] m_arlen,
    input wire m_rvalid, output wire m_rready, input wire [31:0] m_rdata, input wire [1:0] m_rresp, input wire m_rlast,
    output wire m_awvalid, input wire m_awready, output wire [31:0] m_awaddr, output wire [7:0] m_awlen, output wire m_wcont,
    output wire m_wvalid, input wire m_wready, output wire [31:0] m_wdata, output wire [3:0] m_wstrb, output wire m_wlast,
    input wire m_bvalid, input wire [1:0] m_bresp, input wire m_bcommit,
    input wire scan_req, output wire m_scan_req, input wire m_scan_done, output wire scan_done,
    output wire m_capture);   // registers on m_clk may take values of s_clk registers at the coming edge
    wire f_launch, f_capture; assign m_capture = f_capture;
    // Edges of m_clk e0..e2 at 0, 7.0, 14.0 ns, of s_clk s0, s1 at 0, 10.5 ns, then again. e1 to s1 and s1 to e2 are only 3.5 ns apart, so no
    // pointer copy changes at e1 and none is taken at e2. All other crossings have 7.0 ns (set_max_delay in core_constraints.sdc).
    // at = one hot, the coming edge of m_clk. ph_tog changes at every edge of s_clk, so of its samples only e2 and the following e0 are
    // equal. ph_tog to ph_t1 has to make 3.5 ns.
    // Single bits, not a counter: Quartus 25.1 takes the counter for a state machine and stops with an internal error.
`ifdef SDRAM_FRAME_CLK
    // Other ratios N:M (N edges of m_clk e0..eN-1 to M edges of s_clk). The PLL gives a third clock with one edge per pattern, at e0 = s0.
    // frame_tog changes there and has a whole m_clk period to frame_1. LAUNCH and CAPTURE have a bit per edge of m_clk: a pointer copy may
    // change at e(i) if the next edge of s_clk is at least one m_clk period away, and may be taken at e(i) if the last edge of s_clk is.
`ifdef SDRAM_RATIO_7_4      // s_clk at 0, 1.75, 3.5, 5.25 periods of m_clk
    localparam N = 7; localparam [N-1:0] LAUNCH = 7'b1010101, CAPTURE = 7'b0101011;
`elsif SDRAM_RATIO_5_3      // 0, 1.67, 3.33
    localparam N = 5; localparam [N-1:0] LAUNCH = 5'b10101, CAPTURE = 5'b01011;
`else                       // 8:5, 0, 1.6, 3.2, 4.8, 6.4
    localparam N = 8; localparam [N-1:0] LAUNCH = 8'b10100101, CAPTURE = 8'b01001011;
`endif
    generate if (1) begin : g_frame
        (* preserve, dont_replicate *) reg frame_tog, frame_1; reg frame_2; reg [N-1:0] la, ca;   // bit 0: the coming edge of m_clk
        initial begin frame_tog = 1'b0; frame_1 = 1'b0; frame_2 = 1'b0; la = 0; ca = 0; end
        always @(posedge frame_clk) frame_tog <= !frame_tog;
        always @(posedge m_clk) begin
            frame_1 <= frame_tog; frame_2 <= frame_1;       // frame_1 changes at e1, so the two differ before e2
            if (frame_1 != frame_2) begin la <= {LAUNCH[2:0], LAUNCH[N-1:3]}; ca <= {CAPTURE[2:0], CAPTURE[N-1:3]}; end
            else begin la <= {la[0], la[N-1:1]}; ca <= {ca[0], ca[N-1:1]}; end
        end
        assign f_launch = la[0], f_capture = ca[0];
    end endgenerate
`else
    generate if (1) begin : g_phase32
        (* preserve, dont_replicate *) reg ph_tog, ph_t1; reg ph_t2, ok_launch, ok_capture, at0, at1, at2;
        wire found = (ph_t1 == ph_t2);
        initial begin ph_tog = 1'b0; ph_t1 = 1'b0; ph_t2 = 1'b0; at0 = 1'b0; at1 = 1'b0; at2 = 1'b0; ok_launch = 1'b0; ok_capture = 1'b0; end
        always @(posedge s_clk) ph_tog <= !ph_tog;
        always @(posedge m_clk) begin
            ph_t1 <= ph_tog; ph_t2 <= ph_t1;
            at0 <= at2 && !found; at1 <= at0 && !found; at2 <= at1 || found;
            ok_launch <= !(at0 && !found); ok_capture <= !(at1 || found);
        end
        assign f_launch = ok_launch, f_capture = ok_capture;
    end endgenerate
`endif
    wire cmd_ready, cmd_valid, cmd_wr, cmd_cont; wire [31:0] cmd_addr; wire [7:0] cmd_len;
`ifdef INCLUDE_SDRAM_SHORT4
    localparam HEAD_C = 10, HEAD_W = 1;
`else
    localparam HEAD_C = 0, HEAD_W = 0;
`endif
    assign s_arready = cmd_ready; assign s_awready = cmd_ready && !s_arvalid;
    sdram_ratio_fifo #(.WIDTH(42), .ADDR_BITS(2), .WFAST(0), .HEAD(HEAD_C)) c (.wclk(s_clk), .rclk(m_clk), .reset_n(reset_n), .f_launch(f_launch), .f_capture(f_capture), .wvalid(s_arvalid || s_awvalid), .wready(cmd_ready),
        .wdata(s_arvalid ? {1'b0, 1'b0, s_arlen, s_araddr} : {s_wcont, 1'b1, s_awlen, s_awaddr}), .rvalid(cmd_valid), .rready(cmd_wr ? m_awready : m_arready), .rdata({cmd_cont, cmd_wr, cmd_len, cmd_addr}));
    assign m_arvalid = cmd_valid && !cmd_wr; assign m_awvalid = cmd_valid && cmd_wr; assign m_wcont = cmd_cont && m_awvalid;
    assign m_araddr = cmd_addr; assign m_awaddr = cmd_addr; assign m_arlen = cmd_len; assign m_awlen = cmd_len;
    sdram_ratio_fifo #(.WIDTH(37), .ADDR_BITS(5), .WFAST(0), .HEAD(HEAD_W)) w (.wclk(s_clk), .rclk(m_clk), .reset_n(reset_n), .f_launch(f_launch), .f_capture(f_capture), .wvalid(s_wvalid), .wready(s_wready), .wdata({s_wlast, s_wstrb, s_wdata}),
        .rvalid(m_wvalid), .rready(m_wready), .rdata({m_wlast, m_wstrb, m_wdata}));
    assign m_rready = 1'b1;
    sdram_ratio_fifo #(.WIDTH(35), .ADDR_BITS(5), .WFAST(1)) r (.wclk(m_clk), .rclk(s_clk), .reset_n(reset_n), .f_launch(f_launch), .f_capture(f_capture), .wvalid(m_rvalid), .wready(), .wdata({m_rlast, m_rresp, m_rdata}),
        .rvalid(s_rvalid), .rready(s_rready), .rdata({s_rlast, s_rresp, s_rdata}));
    sdram_ratio_fifo #(.WIDTH(2), .ADDR_BITS(3), .WFAST(1)) b (.wclk(m_clk), .rclk(s_clk), .reset_n(reset_n), .f_launch(f_launch), .f_capture(f_capture), .wvalid(m_bvalid), .wready(), .wdata(m_bresp), .rvalid(s_bvalid), .rready(1'b1), .rdata(s_bresp));
    wire k_dummy, q_dummy, d_dummy;
    sdram_ratio_fifo #(.WIDTH(1), .ADDR_BITS(3), .WFAST(1)) k (.wclk(m_clk), .rclk(s_clk), .reset_n(reset_n), .f_launch(f_launch), .f_capture(f_capture), .wvalid(m_bcommit), .wready(), .wdata(1'b1), .rvalid(s_bcommit), .rready(1'b1), .rdata(k_dummy));
    sdram_ratio_fifo #(.WIDTH(1), .ADDR_BITS(2), .WFAST(0)) q (.wclk(s_clk), .rclk(m_clk), .reset_n(reset_n), .f_launch(f_launch), .f_capture(f_capture), .wvalid(scan_req), .wready(), .wdata(1'b1), .rvalid(m_scan_req), .rready(1'b1), .rdata(q_dummy));
    sdram_ratio_fifo #(.WIDTH(1), .ADDR_BITS(2), .WFAST(1)) d (.wclk(m_clk), .rclk(s_clk), .reset_n(reset_n), .f_launch(f_launch), .f_capture(f_capture), .wvalid(m_scan_done), .wready(), .wdata(1'b1), .rvalid(scan_done), .rready(1'b1), .rdata(d_dummy));
endmodule
`default_nettype wire
