//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
// psx_pad next to pad 1 of analogizer_psx, wired as in axi_periph_slave. The pads are in tb_psx_pad_main.cpp.
`default_nettype none
module tb_psx_pad (
    input  wire clk, input wire reset, input wire ena, input wire fast,
    input  wire dat_new, input wire dat_old,
    output wire clk_new, cmd_new, att_new, clk_old, cmd_old, att_old,
    output wire [15:0] key_new, key_old, output wire [31:0] joy_new, joy_old
);
    reg [1:0] sn, so;                                  // the two pin registers of the peripheral
    always @(posedge clk) begin sn <= {sn[0], dat_new}; so <= {so[0], dat_old}; end
    psx_pad dut (.clk(clk), .ena(ena), .fast(fast), .pad_clk(clk_new), .pad_cmd(cmd_new), .pad_att_n(att_new),
                 .pad_dat(sn[1]), .buttons(key_new), .sticks(joy_new));

    reg [8:0] cnt; reg stb; wire [8:0] top = fast ? 9'd199 : 9'd399;
    always @(posedge clk) if (reset) begin cnt <= 0; stb <= 0; end
        else if (cnt >= top) begin cnt <= 0; stb <= 1; end else begin cnt <= cnt + 9'd1; stb <= 0; end
    analogizer_psx #(.MASTER_CLK_FREQ(100_000_000)) old (.i_clk(clk), .i_rst(reset), .i_ena(ena), .i_stb(stb),
        .key1(key_old), .joy1(joy_old), .key2(), .joy2(), .i_VIB_SW1(2'b00), .i_VIB_DAT1(8'h00), .i_VIB_SW2(2'b00), .i_VIB_DAT2(8'h00),
        .PSX_CLK(clk_old), .PSX_DAT(so[1]), .PSX_CMD(cmd_old), .PSX_ATT1(att_old), .PSX_ATT2(), .PSX_ACK(1'b1), .DBG_TX());
endmodule
`default_nettype wire
