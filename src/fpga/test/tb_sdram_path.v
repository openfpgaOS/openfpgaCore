//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
//
// The SDRAM path of the os30 core at 142.5 MHz, without the CPU and the GPU:
//   four AXI masters and the picture output (driven by tb_sdram_path_main.cpp)
//     -> axi_sdram_arbiter (95 MHz) -> sdram_ratio_bridge -> axi_sdram_slave
//     -> pulse adapter (as in targets/pocket/os30/core_top.v)
//     -> targets/pocket/os30/io_sdram.v -> sdram_model_full (142.5 MHz)
// with the timing checker of the chip next to it.  Test only.
//
`ifndef TB_MHZ
`define TB_MHZ 143
`define TB_REFRESH 1050
`define TB_RD 1
`endif
`default_nettype none

module tb_sdram_path (
    input  wire        clk,             // 95 MHz
`ifdef SDRAM_FRAME_CLK
    input  wire        clk_frame,
`endif
    input  wire        clk_ram,         // 142.5 MHz, rises with clk at every second edge of clk
    input  wire        reset_n,
    input  wire        gpu_behind,

    // M0: GPU, M1: CPU, M2: bridge or geometry fetch, M3: audio
    input  wire        m0_arvalid, output wire m0_arready, input wire [31:0] m0_araddr, input wire [7:0] m0_arlen,
    output wire        m0_rvalid, output wire [31:0] m0_rdata, output wire m0_rlast,
    input  wire        m0_awvalid, output wire m0_awready, input wire [31:0] m0_awaddr, input wire [7:0] m0_awlen,
    input  wire        m0_wvalid, output wire m0_wready, input wire [31:0] m0_wdata, input wire [3:0] m0_wstrb, input wire m0_wlast,
    output wire        m0_bvalid,

    input  wire        m1_arvalid, output wire m1_arready, input wire [31:0] m1_araddr, input wire [7:0] m1_arlen,
    output wire        m1_rvalid, output wire [31:0] m1_rdata, output wire m1_rlast, input wire m1_rready,
    input  wire        m1_awvalid, output wire m1_awready, input wire [31:0] m1_awaddr, input wire [7:0] m1_awlen,
    input  wire        m1_wvalid, output wire m1_wready, input wire [31:0] m1_wdata, input wire [3:0] m1_wstrb, input wire m1_wlast,
    output wire        m1_bvalid, output wire [1:0] m1_bresp,

    input  wire        m2_arvalid, output wire m2_arready, input wire [31:0] m2_araddr, input wire [7:0] m2_arlen,
    output wire        m2_rvalid, output wire [31:0] m2_rdata, output wire m2_rlast, input wire m2_rready,
    input  wire        m2_awvalid, output wire m2_awready, input wire [31:0] m2_awaddr, input wire [7:0] m2_awlen,
    input  wire        m2_wvalid, output wire m2_wready, input wire [31:0] m2_wdata, input wire [3:0] m2_wstrb, input wire m2_wlast,
    output wire        m2_bvalid, output wire [1:0] m2_bresp,

    input  wire        m3_arvalid, output wire m3_arready, input wire [31:0] m3_araddr, input wire [7:0] m3_arlen,
    output wire        m3_rvalid, output wire [31:0] m3_rdata, output wire m3_rlast, input wire m3_rready,

    // picture output, on clk_ram: one pulse per burst, the length in 32-bit words
    input  wire        scan_rd, input wire [24:0] scan_addr, input wire [10:0] scan_len,
    output wire [31:0] scan_data, output wire scan_valid, output wire scan_done,

    // lose the first word of the next two-word GPU group on its way to the bridge: the slave has to refuse that group
    input  wire        drop_en, output wire drop_now,

    // memory: preload port, every halfword the chip takes, errors
    input  wire        bd_we, input wire [23:0] bd_addr, input wire [31:0] bd_data,
    output wire        wr_evt, output wire [24:0] wr_evt_addr, output wire [1:0] wr_evt_dqm, output wire [15:0] wr_evt_data,
    output wire [31:0] chip_errors, output wire [31:0] limit_errors, output reg [31:0] bridge_errors,

    // state for the test's own books
    output wire        tap_group,       // a GPU group leaves the arbiter
    output wire        tap_quiet        // nothing on its way anywhere
);

wire        s_arvalid, s_arready, s_rvalid, s_rready, s_rlast, s_awvalid, s_awready, s_wvalid, s_wready, s_wlast, s_bvalid, s_wcont, s_bcommit;
wire [31:0] s_araddr, s_rdata, s_awaddr, s_wdata;
wire [7:0]  s_arlen, s_awlen;
wire [1:0]  s_rresp, s_bresp;
wire [3:0]  s_wstrb;

localparam SDRAM_WRITE_PIPE = `ifdef INCLUDE_SDRAM_WRITE_PIPE 1 `else 0 `endif;
axi_sdram_arbiter #(
    .GPU_COMMIT_B(SDRAM_WRITE_PIPE), .GPU_WQ_MASKED_MERGE(1), .GPU_WQ_WHOLE_BURST(1),
    .GPU_WRITE_QUEUE_DEPTH(`ifdef GPU_WQ_ENTRIES `GPU_WQ_ENTRIES `else 8 `endif), .BUFFERED_SLAVE(1'b1)
) sdram_arb (
    .clk(clk), .reset_n(reset_n),
    .m0_arvalid(m0_arvalid), .m0_arready(m0_arready), .m0_araddr(m0_araddr), .m0_arlen(m0_arlen),
    .m0_rvalid(m0_rvalid), .m0_rdata(m0_rdata), .m0_rresp(), .m0_rlast(m0_rlast),
    .m0_awvalid(m0_awvalid), .m0_awready(m0_awready), .m0_awaddr(m0_awaddr), .m0_awlen(m0_awlen),
    .m0_wvalid(m0_wvalid), .m0_wready(m0_wready), .m0_wdata(m0_wdata), .m0_wstrb(m0_wstrb), .m0_wlast(m0_wlast),
    .m0_bvalid(m0_bvalid), .m0_bresp(),
    .m1_arvalid(m1_arvalid), .m1_arready(m1_arready), .m1_araddr(m1_araddr), .m1_arlen(m1_arlen),
    .m1_rvalid(m1_rvalid), .m1_rdata(m1_rdata), .m1_rresp(), .m1_rlast(m1_rlast), .m1_rready(m1_rready),
    .m1_awvalid(m1_awvalid), .m1_awready(m1_awready), .m1_awaddr(m1_awaddr), .m1_awlen(m1_awlen),
    .m1_wvalid(m1_wvalid), .m1_wready(m1_wready), .m1_wdata(m1_wdata), .m1_wstrb(m1_wstrb), .m1_wlast(m1_wlast),
    .m1_bvalid(m1_bvalid), .m1_bresp(m1_bresp),
    .m2_arvalid(m2_arvalid), .m2_arready(m2_arready), .m2_araddr(m2_araddr), .m2_arlen(m2_arlen),
    .m2_rvalid(m2_rvalid), .m2_rdata(m2_rdata), .m2_rresp(), .m2_rlast(m2_rlast), .m2_rready(m2_rready),
    .m2_awvalid(m2_awvalid), .m2_awready(m2_awready), .m2_awaddr(m2_awaddr), .m2_awlen(m2_awlen),
    .m2_wvalid(m2_wvalid), .m2_wready(m2_wready), .m2_wdata(m2_wdata), .m2_wstrb(m2_wstrb), .m2_wlast(m2_wlast),
    .m2_bvalid(m2_bvalid), .m2_bresp(m2_bresp),
    .m3_arvalid(m3_arvalid), .m3_arready(m3_arready), .m3_araddr(m3_araddr), .m3_arlen(m3_arlen),
    .m3_rvalid(m3_rvalid), .m3_rdata(m3_rdata), .m3_rresp(), .m3_rlast(m3_rlast), .m3_rready(m3_rready),
    .s_arvalid(s_arvalid), .s_arready(s_arready), .s_araddr(s_araddr), .s_arlen(s_arlen),
    .s_rvalid(s_rvalid), .s_rready(s_rready), .s_rdata(s_rdata), .s_rresp(s_rresp), .s_rlast(s_rlast),
    .s_awvalid(s_awvalid), .s_awready(s_awready), .s_awaddr(s_awaddr), .s_awlen(s_awlen),
    .s_wvalid(s_wvalid), .s_wready(s_wready), .s_wdata(s_wdata), .s_wstrb(s_wstrb), .s_wlast(s_wlast),
    .s_bvalid(s_bvalid), .s_bresp(s_bresp), .s_bcommit(s_bcommit), .s_wcont(s_wcont),
`ifdef GC_ADAPTIVE_ARB
    .gpu_behind(gpu_behind),
`endif
    .dbg_arb_state(), .dbg_cpu_pending(), .dbg_grant()
);

// A lost word: the arbiter sees it accepted, the bridge never gets it.
wire b_wready;
assign drop_now = drop_en && s_wvalid && sdram_arb.active_wr_gpuq && sdram_arb.active_gpuq_awlen == 1 && sdram_arb.gpuq_w_idx == 0;
assign s_wready = b_wready || drop_now;

wire        r_arvalid, r_arready, r_rvalid, r_rready, r_rlast, r_awvalid, r_awready, r_wvalid, r_wready, r_wlast, r_bvalid, r_wcont, r_bcommit;
wire [31:0] r_araddr, r_rdata, r_awaddr, r_wdata;
wire [7:0]  r_arlen, r_awlen;
wire [1:0]  r_rresp, r_bresp;
wire [3:0]  r_wstrb;
sdram_ratio_bridge ram_bridge (
    .s_clk(clk), .m_clk(clk_ram), .reset_n(reset_n),
`ifdef SDRAM_FRAME_CLK
    .frame_clk(clk_frame),
`endif
    .s_arvalid(s_arvalid), .s_arready(s_arready), .s_araddr(s_araddr), .s_arlen(s_arlen),
    .s_rvalid(s_rvalid), .s_rready(s_rready), .s_rdata(s_rdata), .s_rresp(s_rresp), .s_rlast(s_rlast),
    .s_awvalid(s_awvalid), .s_awready(s_awready), .s_awaddr(s_awaddr), .s_awlen(s_awlen), .s_wcont(s_wcont),
    .s_wvalid(s_wvalid && !drop_now), .s_wready(b_wready), .s_wdata(s_wdata), .s_wstrb(s_wstrb), .s_wlast(s_wlast),
    .s_bvalid(s_bvalid), .s_bresp(s_bresp), .s_bcommit(s_bcommit),
    .m_arvalid(r_arvalid), .m_arready(r_arready), .m_araddr(r_araddr), .m_arlen(r_arlen),
    .m_rvalid(r_rvalid), .m_rready(r_rready), .m_rdata(r_rdata), .m_rresp(r_rresp), .m_rlast(r_rlast),
    .m_awvalid(r_awvalid), .m_awready(r_awready), .m_awaddr(r_awaddr), .m_awlen(r_awlen), .m_wcont(r_wcont),
    .m_wvalid(r_wvalid), .m_wready(r_wready), .m_wdata(r_wdata), .m_wstrb(r_wstrb), .m_wlast(r_wlast),
    .m_bvalid(r_bvalid), .m_bresp(r_bresp), .m_bcommit(r_bcommit),
    .scan_req(1'b0), .m_scan_req(), .m_scan_done(1'b0), .scan_done(), .m_capture()
);

wire        sl_rd, sl_wr, sl_pull, sl_wr_done, q_pending, q_valid, w_busy;
wire [23:0] sl_addr;
wire [31:0] sl_wdata, sl_next_wdata, sl_pre_wdata, q_data;
wire [3:0]  sl_wstrb, sl_next_wstrb, sl_pre_wstrb, sl_len, sl_wr_len;
reg         cmd_accepted, cmd_forwarded;
axi_sdram_slave #(.SERIALIZE_WRITE_BURSTS(1'b0), .MAX_NATIVE_WRITE_BURST_LEN(8'd15), .EARLY_WRITE_ACK(SDRAM_WRITE_PIPE)) slave (
    .clk(clk_ram), .reset_n(reset_n),
    .s_axi_arvalid(r_arvalid), .s_axi_arready(r_arready), .s_axi_araddr(r_araddr), .s_axi_arlen(r_arlen),
    .s_axi_rvalid(r_rvalid), .s_axi_rready(r_rready), .s_axi_rdata(r_rdata), .s_axi_rresp(r_rresp), .s_axi_rlast(r_rlast),
    .s_axi_awvalid(r_awvalid), .s_axi_awready(r_awready), .s_axi_awaddr(r_awaddr), .s_axi_awlen(r_awlen),
    .s_axi_wvalid(r_wvalid), .s_axi_wready(r_wready), .s_axi_wdata(r_wdata), .s_axi_wstrb(r_wstrb), .s_axi_wlast(r_wlast),
    .s_axi_bvalid(r_bvalid), .s_axi_bready(1'b1), .s_axi_bresp(r_bresp), .s_axi_wcont(r_wcont), .s_axi_bcommit(r_bcommit),
    .sdram_rd(sl_rd), .sdram_wr(sl_wr), .sdram_addr(sl_addr), .sdram_wdata(sl_wdata), .sdram_wstrb(sl_wstrb),
    .sdram_burst_len(sl_len), .sdram_burst_wr_len(sl_wr_len), .sdram_rdata(q_data), .sdram_busy(q_pending),
    .sdram_accepted(cmd_accepted), .sdram_rdata_valid(q_valid), .sdram_wr_data_next(sl_pull), .sdram_wr_done(sl_wr_done),
    .sdram_next_wdata(sl_next_wdata), .sdram_next_wstrb(sl_next_wstrb), .sdram_preload_wdata(sl_pre_wdata), .sdram_preload_wstrb(sl_pre_wstrb)
);

// Pulse adapter with INCLUDE_SDRAM_FASTCMD, as in core_top.v
wire cmd_take = !q_pending && !cmd_forwarded && reset_n && (sl_rd || sl_wr);
always @(posedge clk_ram) begin
    cmd_accepted <= cmd_take;
    if (!reset_n)              cmd_forwarded <= 0;
    else if (cmd_take)         cmd_forwarded <= 1;
    else if (!sl_rd && !sl_wr) cmd_forwarded <= 0;
end

wire        phy_cke, phy_clk, phy_cas, phy_ras, phy_we, dq_oe, chip_oe;
wire [1:0]  phy_ba, phy_dqm;
wire [12:0] phy_a;
wire [15:0] dq_out, chip_dq;
io_sdram #(.BANK_ROW_TRACK(1), .FAST_166(1), .REFRESH_INTERVAL(`TB_REFRESH), .FAST_RD_HALF(`TB_RD), .FAST_CLKOUT(1), .WR_DATA_LATCH(SDRAM_WRITE_PIPE)) sdram_ctrl (
    .controller_clk(clk_ram), .chip_clk(clk_ram), .clk_90(clk_ram), .reset_n(reset_n),
    .phy_cke(phy_cke), .phy_clk(phy_clk), .phy_cas(phy_cas), .phy_ras(phy_ras), .phy_we(phy_we), .phy_ba(phy_ba), .phy_a(phy_a),
    .phy_dq_in(chip_oe ? chip_dq : 16'h0), .phy_dq_out_port(dq_out), .phy_dq_oe_port(dq_oe), .phy_dqm(phy_dqm),
    .burst_rd(scan_rd), .burst_addr(scan_addr), .burst_len(scan_len), .burst_32bit(1'b1),
    .burst_data(scan_data), .burst_data_valid(scan_valid), .burst_data_done(scan_done),
    .burstwr(1'b0), .burstwr_addr(25'b0), .burstwr_ready(), .burstwr_strobe(1'b0), .burstwr_data(16'b0), .burstwr_done(1'b0),
    .word_rd(cmd_take && sl_rd), .word_wr(cmd_take && sl_wr), .word_addr(sl_addr), .word_data(sl_wdata), .word_wstrb(sl_wstrb),
    .word_data_next(sl_pre_wdata), .word_wstrb_next(sl_pre_wstrb), .word_burst_len(sl_len), .word_burst_wr_len(sl_wr_len),
    .word_q(q_data), .word_busy(w_busy), .word_q_valid(q_valid), .word_wr_data_next(sl_pull), .word_wr_done(sl_wr_done), .word_queue_pending(q_pending),
    .burst_wr_direct_data(sl_next_wdata), .burst_wr_direct_strb(sl_next_wstrb), .dbg_io()
);
sdram_model_full chip (
    .clk(phy_clk), .cke(phy_cke), .cs_n(1'b0), .ras_n(phy_ras), .cas_n(phy_cas), .we_n(phy_we), .ba(phy_ba), .a(phy_a),
    .dq_in(dq_out), .dq_out(chip_dq), .dq_oe(chip_oe), .dqm(phy_dqm),
    .bd_we(bd_we), .bd_word_addr(bd_addr), .bd_wdata(bd_data), .bd_rd_word_addr(24'd0), .bd_rd_data(),
    .wr_evt(wr_evt), .wr_evt_hw_addr(wr_evt_addr), .wr_evt_dqm(wr_evt_dqm), .wr_evt_data(wr_evt_data)
);
integer limits;
pocket_sdram_timing_checker #(.MHZ(`TB_MHZ)) sdram_limits (.clk(clk_ram), .cke(phy_cke), .cmd({phy_ras, phy_cas, phy_we}), .bank(phy_ba), .address(phy_a), .errors(limits));
assign limit_errors = limits;
assign chip_errors  = chip.errors;

// The bridge has no way to stop the slave: its queues for read data, answers and commit pulses must never be full.
initial bridge_errors = 0;
always @(posedge clk_ram) if (reset_n && ((ram_bridge.r.wvalid && !ram_bridge.r.wready) || (ram_bridge.b.wvalid && !ram_bridge.b.wready) || (ram_bridge.k.wvalid && !ram_bridge.k.wready))) bridge_errors <= bridge_errors + 1;

// +TA=first +TZ=last: one line per grant decision
integer ta = 0, tz = 0; reg [31:0] cyc = 0;
initial begin if (!$value$plusargs("TA=%d", ta)) ta = 0; if (!$value$plusargs("TZ=%d", tz)) tz = 0; end
always @(posedge clk) begin
    cyc <= reset_n ? cyc + 1 : 0;
    if (cyc >= ta && cyc < tz && (sdram_arb.arb_state == 0 || sdram_arb.gpu_wq_pop))
        $display("G %0d st%0d g%0d ok%b room%b gcb%0d def%0d behind%b | ar %b%b%b%b aw %b%b%b wq%0d turn%b pop%b",
            cyc, sdram_arb.arb_state, sdram_arb.grant, sdram_arb.grant_ok, sdram_arb.gcb_room, sdram_arb.gcb_count, sdram_arb.gpu_deficit, gpu_behind,
            m0_arvalid, m1_arvalid, m2_arvalid, m3_arvalid, m0_awvalid, m1_awvalid, m2_awvalid, sdram_arb.gpu_wq_count, sdram_arb.m1_wr_turn, sdram_arb.gpu_wq_pop);
end

assign tap_group = sdram_arb.gpu_wq_pop;
assign tap_quiet = sdram_arb.gpu_wq_empty && sdram_arb.arb_state == 2'd0 && !m0_awvalid && !m0_wvalid
`ifdef INCLUDE_WR_OVERLAP
                   && sdram_arb.gpub_owed == 3'd0
`endif
                   && sdram_arb.gcb_count == 3'd0 && slave.state == 4'd0 && slave.b_owed == 2'd0 && !w_busy && !q_pending;
endmodule
`default_nettype wire
