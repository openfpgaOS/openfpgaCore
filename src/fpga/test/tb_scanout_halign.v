//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

//
// Horizontal alignment of the Pocket LCD output (tb_scanout_halign_main.cpp).
//
// Wraps video_CRT_scanout_indexed_BRAM in a copy of the Pocket core_top
// output path: the clk_vid raster and DE window (DE opens at
// CRT_H_SYNC + CRT_H_BPORCH = 120), the fb_pixel_safe handoff register
// (loaded on clk_core_49152 at the clk_vid_90deg rising edge, mid-pixel), and
// vidout_rgb <= fb_pixel_safe on clk_vid.  The harness checks that the first
// DE slot of every active line carries source column 0 and the last carries
// the last source column.
//
// The SDRAM model encodes the source column into every RGB565 pixel
// (0x8000 | column), so the harness can tell a real column 0 from black.
//
// Clocks are driven from C++ off one 98.304 MHz tick: clk_core = /2,
// clk_vid = /4, clk_vid_90 = clk_vid delayed one tick (90 degrees).  The
// scanout's analog, palette and SDRAM ports run on clk_core.
//
`default_nettype none

module tb_scanout_halign #(
    parameter [9:0] LCD_H_READ_LEAD   = 10'd2,
    parameter       FETCH_CHUNK_WORDS = 40,
    parameter       HAS_ANALOG_RASTER = 0
) (
    input  wire        clk_core,
    input  wire        clk_vid,
    input  wire        clk_vid_90,
    input  wire        reset_n,
    // Output width (the scaler slot width, 320 or 640 here); the source is
    // always 320 wide.
    input  wire [9:0]  out_width,

    output reg         vidout_de,
    output reg  [23:0] vidout_rgb,
    output wire [9:0]  x_count_o,
    output wire [9:0]  y_count_o
);
    // ----- Pocket core_top raster -----
    localparam CRT_V_SYNC   = 3;
    localparam CRT_V_BPORCH = 15;
    localparam CRT_H_SYNC   = 58;
    localparam CRT_H_BPORCH = 62;
    localparam CRT_H_FPORCH = 20;
    localparam CRT_H_TOTAL  = CRT_H_SYNC + CRT_H_BPORCH + 640 + CRT_H_FPORCH;
    localparam [9:0] CRT_V_ACTIVE_BASE = CRT_V_SYNC + CRT_V_BPORCH;
    localparam [9:0] CRT_V_TOTAL = 10'd525;

    localparam [9:0]  FB_W = 10'd320;
    localparam [9:0]  FB_H = 10'd240;
    localparam [15:0] FB_STRIDE = 16'd640;          // bytes, RGB565
    localparam [2:0]  COLOR_MODE = 3'd3;            // MODE_RGB565

    wire [9:0] crt_h_active_end = CRT_H_SYNC + CRT_H_BPORCH + out_width;
    wire [9:0] crt_v_active_start = CRT_V_ACTIVE_BASE;  // 240 tall: no offset
    wire [9:0] crt_v_active_end = crt_v_active_start + FB_H;

    reg [9:0] x_count = 10'd0;
    reg [9:0] y_count = 10'd0;
    reg       line_start = 1'b0;
    assign x_count_o = x_count;
    assign y_count_o = y_count;

    wire [23:0] framebuffer_pixel_color;

    // core_top: fb_pixel_safe, the phase-disciplined clk_vid handoff.
    reg         fbps_vid90_prev = 1'b0;
    reg  [23:0] fb_pixel_safe = 24'h0;
    always @(posedge clk_core) begin
        fbps_vid90_prev <= clk_vid_90;
        if (clk_vid_90 && !fbps_vid90_prev)
            fb_pixel_safe <= framebuffer_pixel_color;
    end

    // core_top: counters, DE and vidout_rgb (slot command word omitted).
    always @(posedge clk_vid or negedge reset_n) begin
        if (!reset_n) begin
            x_count <= 10'd0;
            y_count <= 10'd0;
            line_start <= 1'b0;
            vidout_de <= 1'b0;
            vidout_rgb <= 24'h0;
        end else begin
            line_start <= (x_count == 10'd0);
            vidout_de <= 1'b0;
            vidout_rgb <= 24'h0;
            x_count <= x_count + 1'b1;
            if (x_count == CRT_H_TOTAL - 1) begin
                x_count <= 10'd0;
                y_count <= (y_count >= CRT_V_TOTAL - 1) ? 10'd0
                                                        : y_count + 1'b1;
            end
            if (x_count >= CRT_H_SYNC + CRT_H_BPORCH &&
                x_count < crt_h_active_end &&
                y_count >= crt_v_active_start &&
                y_count < crt_v_active_end) begin
                vidout_de <= 1'b1;
                vidout_rgb <= fb_pixel_safe;
            end
        end
    end

    // ----- DUT -----
    wire        burst_rd;
    wire [24:0] burst_addr;
    wire [10:0] burst_len;
    wire        burst_32bit;
    reg  [31:0] burst_data;
    reg         burst_data_valid;
    reg         burst_data_done;
    wire        pal_busy;

    video_CRT_scanout_indexed_BRAM #(
        .HAS_ANALOG_RASTER(HAS_ANALOG_RASTER),
        .FETCH_CHUNK_WORDS(FETCH_CHUNK_WORDS),
        .LCD_H_READ_LEAD(LCD_H_READ_LEAD)
    ) dut (
        .fetch_diag(),
        .clk_video(clk_vid),
        .reset_n(reset_n),
        .x_count(x_count),
        .y_count(y_count),
        .line_start(line_start),
        .pixel_color(framebuffer_pixel_color),

        .clk_analog(clk_core),
        .reset_analog_n(reset_n),
        .analog_ce_pix(1'b0),
        .analog_scanlines(2'd0),
        .analog_timing(2'd1),
        .analog_fetch_ena(1'b0),
        .analog_pixel_clk(),
        .analog_pixel_color(),
        .analog_hblank(),
        .analog_vblank(),
        .analog_hsync(),
        .analog_vsync(),

        .fb_base_addr(25'd0),
        .color_mode(COLOR_MODE),
        .fb_width(FB_W),
        .fb_height(FB_H),
        .fb_stride(FB_STRIDE),
        .out_width(out_width),
        .out_height(FB_H),

        .analog_fb_base_addr(25'd0),
        .analog_color_mode(COLOR_MODE),
        .analog_fb_width(FB_W),
        .analog_fb_height(FB_H),
        .analog_fb_stride(FB_STRIDE),
        .analog_out_height(FB_H),

        .clk_palette(clk_core),
        .reset_palette_n(reset_n),

        .clk_sdram(clk_core),
        .burst_rd(burst_rd),
        .burst_addr(burst_addr),
        .burst_len(burst_len),
        .burst_32bit(burst_32bit),
        .burst_data(burst_data),
        .burst_data_valid(burst_data_valid),
        .burst_data_done(burst_data_done),

        .pal_wr(1'b0),
        .pal_addr(8'd0),
        .pal_data(24'd0),
        .pal_commit(1'b0),
        .pal_busy(pal_busy)
    );

    // ----- SDRAM burst model: word k of a burst at halfword address A holds
    // source columns c and c+1, c = (A mod 320) + 2k, low halfword first.
    localparam [1:0] M_IDLE = 2'd0, M_ACT = 2'd1, M_STREAM = 2'd2;
    reg [1:0]  mstate;
    reg [3:0]  act_remain;
    reg [10:0] burst_remain;
    reg [9:0]  burst_col;
    always @(posedge clk_core or negedge reset_n) begin
        if (!reset_n) begin
            mstate <= M_IDLE; act_remain <= 4'd0; burst_remain <= 11'd0;
            burst_col <= 10'd0; burst_data <= 32'd0;
            burst_data_valid <= 1'b0; burst_data_done <= 1'b0;
        end else begin
            burst_data_valid <= 1'b0;
            burst_data_done  <= 1'b0;
            case (mstate)
                M_IDLE: if (burst_rd) begin
                    burst_remain <= burst_len;
                    burst_col    <= 10'(burst_addr % 25'd320);
                    act_remain   <= 4'd8;
                    mstate       <= M_ACT;
                end
                M_ACT: begin
                    if (act_remain <= 4'd1) mstate <= M_STREAM;
                    else act_remain <= act_remain - 4'd1;
                end
                M_STREAM: begin
                    burst_data_valid <= 1'b1;
                    burst_data <= {6'b100000, burst_col + 10'd1,
                                   6'b100000, burst_col};
                    burst_col <= burst_col + 10'd2;
                    if (burst_remain <= 11'd1) begin
                        burst_data_done <= 1'b1;
                        burst_remain <= 11'd0;
                        mstate <= M_IDLE;
                    end else begin
                        burst_remain <= burst_remain - 11'd1;
                    end
                end
                default: mstate <= M_IDLE;
            endcase
        end
    end

    wire _unused = &{1'b0, burst_32bit, pal_busy, 1'b0};
endmodule
