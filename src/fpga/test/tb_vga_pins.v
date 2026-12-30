//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
// ANALOGIZER_VGA=1 on os30: picture memory -> scanout -> the registers of core_top -> VGA pins of the cartridge port.
// The raster and the registers are a copy of os30/core_top.v with the 640x480 slot. Source pixel (x, y) is
// R = x[4:0], G = {y[0], x[9:5]}, B = y[5:1].
`default_nettype none
module tb_vga_pins (
    input  wire clk_core, clk_vid, clk_vid_90, reset_n, ena,
    input  wire [9:0] fb_w, fb_h,
    output wire [7:0] bank1, bank2, bank3, output wire dir1, dir2, dir3
);
    localparam CRT_H_SYNC = 58, CRT_H_BPORCH = 62, CRT_H_TOTAL = 780, CRT_V_SYNC = 3, CRT_V_START = 18, CRT_V_TOTAL = 525;
    reg [9:0] x_count = 0, y_count = 0; reg line_start = 0;
    reg crt_hs = 0, crt_vs = 0, crt_hblank = 1, crt_vblank = 1, vidout_de = 0; reg [23:0] vidout_rgb = 0;
    wire [23:0] pixel;
    reg vid90_prev = 0; reg [23:0] fb_pixel_safe = 0;
    always @(posedge clk_core) begin vid90_prev <= clk_vid_90; if (clk_vid_90 && !vid90_prev) fb_pixel_safe <= pixel; end
    wire h_on = x_count >= CRT_H_SYNC + CRT_H_BPORCH && x_count < CRT_H_SYNC + CRT_H_BPORCH + 640;
    wire v_on = y_count >= CRT_V_START && y_count < CRT_V_START + 480;
    always @(posedge clk_vid) begin
        line_start <= x_count == 0;
        x_count <= x_count == CRT_H_TOTAL-1 ? 10'd0 : x_count + 10'd1;
        if (x_count == CRT_H_TOTAL-1) y_count <= y_count == CRT_V_TOTAL-1 ? 10'd0 : y_count + 10'd1;
        crt_hblank <= !h_on; crt_vblank <= !v_on;
        crt_hs <= x_count < CRT_H_SYNC; crt_vs <= y_count < CRT_V_SYNC;
        vidout_de <= h_on && v_on;
        vidout_rgb <= h_on && v_on ? fb_pixel_safe : vidout_de ? {8'b0, 3'd7, 13'b0} : 24'd0;  // the slot word after the line
    end
    wire crt_csync = ~(crt_hs ^ crt_vs), crt_blankn = ~(crt_hblank | crt_vblank);

    openFPGA_Pocket_Analogizer #(.MASTER_CLK_FREQ(49_152_000), .EN_YPBPR(0), .EN_YC(0)) analogizer (
        .i_clk(clk_core), .i_rst(~reset_n), .i_ena(ena), .video_clk(clk_vid), .analog_video_type(4'd5),
        .R(vidout_rgb[23:16]), .G(vidout_rgb[15:8]), .B(vidout_rgb[7:0]),
        .Hblank(crt_hblank), .Vblank(crt_vblank), .BLANKn(crt_blankn), .Hsync(crt_hs), .Vsync(crt_vs), .Csync(crt_csync),
        .ce_pix(1'b0), .scandoubler(1'b0), .fx(3'd0), .CHROMA_PHASE_INC(40'd0), .PALFLAG(1'b0),
        .snac_bank0_out(4'd0), .snac_bank0_dir(1'b0), .snac_bank1_76_out(2'b10), .snac_enable(1'b1),
        .snac_pin30_out(1'b0), .snac_pin30_dir(1'b0), .snac_pin31_out(1'b0), .snac_pin31_dir(1'b0),
        .cart_tran_bank2(bank2), .cart_tran_bank2_dir(dir2), .cart_tran_bank3(bank3), .cart_tran_bank3_dir(dir3),
        .cart_tran_bank1(bank1), .cart_tran_bank1_dir(dir1));

    wire burst_rd; wire [24:0] burst_addr; wire [10:0] burst_len; reg [31:0] burst_data = 0; reg dv = 0, dd = 0;
    reg [10:0] left = 0; reg [24:0] at = 0; reg [3:0] wait_n = 0;
    function [15:0] px(input [24:0] a); reg [9:0] x, y; begin
        x = 10'(a % {15'd0, fb_w}); y = 10'(a / {15'd0, fb_w}); px = {x[4:0], y[0], x[9:5], y[5:1]}; end endfunction
    always @(posedge clk_core) begin
        dv <= 0; dd <= 0;
        if (burst_rd) begin left <= burst_len; at <= burst_addr; wait_n <= 8; end
        else if (wait_n != 0) wait_n <= wait_n - 1;
        else if (left != 0) begin dv <= 1; burst_data <= {px(at + 1), px(at)}; at <= at + 2; left <= left - 1; dd <= left == 1; end
    end
    video_CRT_scanout_indexed_BRAM #(.HAS_ANALOG_RASTER(0), .LCD_H_READ_LEAD(10'd2)) scanout (
        .fetch_diag(), .clk_video(clk_vid), .reset_n(reset_n), .x_count(x_count), .y_count(y_count), .line_start(line_start),
        .pixel_color(pixel), .clk_analog(clk_core), .reset_analog_n(reset_n), .analog_ce_pix(1'b0),
        .analog_scanlines(2'd0), .analog_timing(2'd1), .analog_fetch_ena(1'b0), .analog_pixel_clk(), .analog_pixel_color(),
        .analog_hblank(), .analog_vblank(), .analog_hsync(), .analog_vsync(),
        .fb_base_addr(25'd0), .color_mode(3'd3), .fb_width(fb_w), .fb_height(fb_h), .fb_stride({5'd0, fb_w, 1'b0}),
        .out_width(10'd640), .out_height(10'd480),
        .analog_fb_base_addr(25'd0), .analog_color_mode(3'd3), .analog_fb_width(fb_w), .analog_fb_height(fb_h),
        .analog_fb_stride({5'd0, fb_w, 1'b0}), .analog_out_height(10'd480),
        .clk_palette(clk_core), .reset_palette_n(reset_n), .clk_sdram(clk_core), .burst_rd(burst_rd), .burst_addr(burst_addr),
        .burst_len(burst_len), .burst_32bit(), .burst_data(burst_data), .burst_data_valid(dv), .burst_data_done(dd),
        .pal_wr(1'b0), .pal_addr(8'd0), .pal_data(24'd0), .pal_commit(1'b0), .pal_busy());
endmodule
// Not part of this picture path (EN_YPBPR=0, EN_YC=0).
module vga_out (input wire clk, ypbpr_en, csync, de, input wire [23:0] din, output wire [23:0] dout, output wire csync_o, de_o);
    assign {dout, csync_o, de_o} = 26'd0; endmodule
module yc_out (input wire clk, input wire [39:0] PHASE_INC, input wire PAL_EN, hsync, vsync, csync, input wire [23:0] din,
    output wire [23:0] dout, output wire hsync_o, vsync_o, csync_o); assign {dout, hsync_o, vsync_o, csync_o} = 27'd0; endmodule
`default_nettype wire
