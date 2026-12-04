//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
// CRAM0 path of os30/core_top.v (cut out verbatim by tb_cram0_burst_section.py:
// BCR setup, ownership mux, bridge write FIFO, controller, CPU bridge) against
// the pin-level chip model. tb_cram0_burst_main.cpp drives the CPU's AXI port
// and the APF bridge at random and checks every word. Builds with and without
// INCLUDE_CRAM0_BURST.
`timescale 1ns/1ps
module tb_cram0_burst #(parameter REFRESH = 0) (
    input wire clk_cpu, input wire clk_74a, input wire reset_n,
    // CPU AXI
    input wire arvalid, output wire arready, input wire [31:0] araddr, input wire [7:0] arlen,
    output wire rvalid, input wire rready, output wire [31:0] rdata, output wire [1:0] rresp, output wire rlast,
    input wire awvalid, output wire awready, input wire [31:0] awaddr, input wire [7:0] awlen,
    input wire wvalid, output wire wready, input wire [31:0] wdata, input wire [3:0] wstrb, input wire wlast,
    output wire bvalid, output wire [1:0] bresp,
    input wire mode_cpu,
    // APF bridge
    input wire [31:0] bridge_addr, input wire bridge_rd, input wire bridge_wr, input wire [31:0] bridge_wr_data,
    output reg [31:0] bridge_rd_data,
    output wire idle_cpu, output wire init_done, output wire overrun, output wire [15:0] chip_errors,
    output wire dbg_ctrl_busy, output wire [31:0] pin_errors
);
wire pll_ram_locked = reset_n;
wire reset_n_cpu_cram = reset_n;
// names the extracted text uses
wire        cpu_cram0_bus_arvalid=arvalid, cpu_cram0_bus_arready; assign arready=cpu_cram0_bus_arready;
wire [31:0] cpu_cram0_bus_araddr=araddr; wire [7:0] cpu_cram0_bus_arlen=arlen;
wire        cpu_cram0_bus_rvalid, cpu_cram0_bus_rready=rready; assign rvalid=cpu_cram0_bus_rvalid;
wire [31:0] cpu_cram0_bus_rdata; assign rdata=cpu_cram0_bus_rdata;
wire [1:0]  cpu_cram0_bus_rresp; assign rresp=cpu_cram0_bus_rresp; wire cpu_cram0_bus_rlast; assign rlast=cpu_cram0_bus_rlast;
wire        cpu_cram0_bus_awvalid=awvalid, cpu_cram0_bus_awready; assign awready=cpu_cram0_bus_awready;
wire [31:0] cpu_cram0_bus_awaddr=awaddr; wire [7:0] cpu_cram0_bus_awlen=awlen;
wire        cpu_cram0_bus_wvalid=wvalid, cpu_cram0_bus_wready; assign wready=cpu_cram0_bus_wready;
wire [31:0] cpu_cram0_bus_wdata=wdata; wire [3:0] cpu_cram0_bus_wstrb=wstrb; wire cpu_cram0_bus_wlast=wlast;
wire        cpu_cram0_bus_bvalid; assign bvalid=cpu_cram0_bus_bvalid; wire [1:0] cpu_cram0_bus_bresp; assign bresp=cpu_cram0_bus_bresp;
wire [21:16] cram0_a; tri [15:0] cram0_dq; wire cram0_wait, cram0_clk, cram0_adv_n, cram0_cre, cram0_ce0_n, cram0_ce1_n, cram0_oe_n, cram0_we_n, cram0_ub_n, cram0_lb_n;
`include "section.vh"
assign cram0_mode_cpu = mode_cpu;
`ifndef INCLUDE_CRAM0_BURST
assign cram0_clk = clk_74a;
wire drive = psram0.psram_inst.data_out_en;
`else
wire drive = cram0_dq_oe;
`endif
assign idle_cpu = bridge_cram0_idle_cpu;
assign init_done = bcr_init_done; assign overrun = bridge_wr_overrun;
`ifdef INCLUDE_CRAM0_BURST
assign dbg_ctrl_busy = ctrl_word_busy | ctrl_burst_busy;
`else
assign dbg_ctrl_busy = ctrl_word_busy;
`endif
always @(posedge clk_74a) if (bridge_addr[31:24]==8'h20 && bridge_cram0_rdata_valid) bridge_rd_data <= bridge_cram0_rdata;

wire [15:0] chip_dq;
assign cram0_dq = drive ? 16'hzzzz : chip_dq;
cram_chip_model #(.POWERUP_CYCLES(4), .CLOCK_MHZ(74.25), .REFRESH_EXTRA_CYCLES(REFRESH),
`ifdef INCLUDE_CRAM0_BURST
 .CHECK_AS1C_TIMING(1)
`else
 .CHECK_AS1C_TIMING(0)
`endif
) chip (.clk(clk_74a), .cram_clk(cram0_clk), .reset_n(reset_n), .cram_a(cram0_a), .cram_dq_in(cram0_dq), .cram_dq_out(chip_dq), .cram_dq_oe(drive),
  .cram_wait_out(cram0_wait), .cram_adv_n(cram0_adv_n), .cram_cre(cram0_cre), .cram_ce0_n(cram0_ce0_n), .cram_ce1_n(cram0_ce1_n), .cram_oe_n(cram0_oe_n),
  .cram_we_n(cram0_we_n), .cram_ub_n(cram0_ub_n), .cram_lb_n(cram0_lb_n), .cram_wr_strobe(1'b0), .bd_we(1'b0), .bd_word_addr(21'd0), .bd_wdata_word(32'd0), .error_count(chip_errors));
// Write waveform at the pins, sampled on the clock the PHY launches from: WE#
// must not be low while ADV# latches the address, its pulse must be 45 ns or
// longer, and the data must be stable 20 ns before it rises.
real    t_we = 0, t_dq = 0, min_wp = 1e9, min_ds = 1e9;
integer we_in_addr = 0, writes = 0, bad_writes = 0;
reg        we_q = 1;
reg        drive_q = 0;
reg [15:0] dq_q = 0;
always @(negedge clk_74a) begin
    we_q <= cram0_we_n; drive_q <= drive; dq_q <= cram0_dq;
    if (!cram0_cre && !cram0_we_n) begin
        if (we_q) t_we = $realtime;
        if (!cram0_adv_n) we_in_addr = we_in_addr + 1;
    end
    if (!cram0_cre && cram0_we_n && !we_q && t_we > 0) begin
        writes = writes + 1;
        if ($realtime - t_we < min_wp) min_wp = $realtime - t_we;
        if ($realtime - t_dq < min_ds) min_ds = $realtime - t_dq;
        if ($realtime - t_we < 45.0 || $realtime - t_dq < 20.0) bad_writes = bad_writes + 1;
    end
    // After the check: the PHY releases the data in the clock that raises WE#.
    if (drive != drive_q || cram0_dq != dq_q) t_dq = $realtime;
end
assign pin_errors = we_in_addr + bad_writes;
final $display("pins: %0d writes, WE# low in the address phase %0d times, shortest WE# pulse %0.1f ns (needs 45), shortest data setup %0.1f ns (needs 20)",
               writes, we_in_addr, min_wp, min_ds);
endmodule
