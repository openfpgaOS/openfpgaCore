// SPDX-License-Identifier: Apache-2.0
// 0x63: alpha-plane GPU address, test control. Control: reference[15:0],
// GL compare[18:16], test[19], texture[20]. Reference compares alpha products.
reg [25:0] hlp_alpha_base;
reg [20:0] hlp_alpha_ctl;
reg [GPU_ADDR_W-1:0] hlp_p1_alpha_offset;
reg [7:0] hlp_p3_alpha;
reg [7:0] hlp_p2c_texalpha,hlp_p2e_alpha;
reg [15:0] hlp_p2d_alpha_product;
reg hlp_p2e_alpha_discard;
wire hlp_alpha_texture = hlp_control[7] && hlp_alpha_ctl[20];
wire [15:0] hlp_alpha_product = hlp_p2d_alpha_product;
wire [16:0] hlp_alpha_rounded = {1'b0,hlp_alpha_product} + 17'd127;
wire [16:0] hlp_alpha_divided = (hlp_alpha_rounded + (hlp_alpha_rounded >> 8) + 1) >> 8;
wire [7:0] hlp_p2b_alpha = hlp_alpha_divided[7:0];
wire [7:0] hlp_blend_alpha = (fbss == FBSS_CB_RESOLVE) ? hlp_p3_alpha : hlp_p2e_alpha;
wire [2:0] hlp_blend_op = hlp_control[2:0] != 0 ? hlp_control[2:0] : (hlp_alpha_texture ? 3'd5 : 3'd0);
function hlp_alpha_pass;
    input [15:0] a, b;
    input [2:0] fn;
    begin
`ifdef GC_ALPHA_GT_ONLY
        hlp_alpha_pass=a>b;
`else
        case(fn)
            0: hlp_alpha_pass=0; 1: hlp_alpha_pass=a<b;
            2: hlp_alpha_pass=a==b; 3: hlp_alpha_pass=a<=b;
            4: hlp_alpha_pass=a>b; 5: hlp_alpha_pass=a!=b;
            6: hlp_alpha_pass=a>=b; 7: hlp_alpha_pass=1;
        endcase
`endif
    end
endfunction
wire hlp_alpha_discard = hlp_p2e_alpha_discard;
wire hlp_alpha_test_fail = hlp_control[7] && hlp_alpha_ctl[19]
    && !hlp_alpha_pass(hlp_alpha_product,hlp_alpha_ctl[15:0],hlp_alpha_ctl[18:16]);
always @(posedge clk) begin
    if(!reset_n || soft_reset || ring_reset) begin
        hlp_alpha_base<=0;hlp_alpha_ctl<=0;hlp_p3_alpha<=255;
        hlp_p2c_texalpha<=255;hlp_p2d_alpha_product<=65025;
        hlp_p2e_alpha<=255;hlp_p2e_alpha_discard<=0;
    end else begin
        if(state==S_PAY_DATA && cmd_type==8'h63 && cmd_payload_words==2) begin
            if(pay_idx==0)hlp_alpha_base<=ring_rd_data[25:0];
            if(pay_idx==1)hlp_alpha_ctl<=ring_rd_data[20:0];
        end
        if(`GPU_PIX_STATE==S_FRAG_PIPE && !fp_pipe_stall)begin
            hlp_p2c_texalpha<=hlp_alpha_texture?cmap_rd_data:8'd255;
            hlp_p2d_alpha_product<=hlp_p2c_texalpha*hlp_control[15:8];
            hlp_p2e_alpha<=hlp_p2b_alpha;
            hlp_p2e_alpha_discard<=hlp_alpha_test_fail;
            hlp_p3_alpha<=hlp_p2e_alpha;
        end
    end
end

`ifdef GC_LIGHTMAP_UNIT
// ---------------------------------------------------------------------------
// Lightmap unit (gc co-design, SPEC 4.2).  GPU_STATUS bit 19.
// 0x66/3: {lm_base[25:1]} ; {t_add[15:0], s_add[15:0]} ; {enable[7], shift[6:4], pitch_log2[3:0]}
// 0x66/1: {t_add, s_add} only (per-face constants; base and control are kept).
// The luxel of a pixel is found from its unwrapped integer texel coordinate:
//   ls = (s_int + s_add) >>> shift,  lt = (t_int + t_add) >>> shift   (16-bit, low 12 bits used)
//   address = lm_base + 2 * ((lt << pitch_log2) | ls)
// It is fetched as RGB565 through texture-cache port B (the alpha-plane port:
// a draw uses one or the other; the surface must carry flag bit 0 as an
// alpha-plane draw does) and multiplies the pixel's own textured colour with
// the arithmetic of extended blend 4 (2 * a * b / max, rounded, clamped)
// before the depth and blend stages.  No destination read is involved.
wire signed [15:0] gc_lm_ls = gc_p0a_ls >>> gc_lm_shift;
wire signed [15:0] gc_lm_lt = gc_p0a_lt >>> gc_lm_shift;
wire [24:0] gc_lm_index = ({13'd0, gc_lm_lt[11:0]} << gc_lm_pitch) | {13'd0, gc_lm_ls[11:0]};
wire [25:0] gc_lm_offset_w = {gc_lm_index, 1'b0};
reg [15:0] gc_p2c_lm;                 // luxel, aligned with p2h2
reg [9:0]  gc_p2d_r, gc_p2d_b;        // products, aligned with p2h3
reg [11:0] gc_p2d_g;
`ifdef INCLUDE_OUT_DITHER
// gc_p2d_* hold the product plus the offset. Twice that plus one, divided by 31 (green 63), is the lit channel.
wire [4:0] gc_lm_off = out_dither_switch ? {~p2h2_dith, 2'b01} : 5'd15;
wire [11:0] gc_lm_wr = {1'b0, gc_p2d_r, 1'b1} + {6'd0, gc_p2d_r[9:4]} + 12'd1;
wire [13:0] gc_lm_wg = {1'b0, gc_p2d_g, 1'b1} + {7'd0, gc_p2d_g[11:5]} + 14'd1;
wire [11:0] gc_lm_wb = {1'b0, gc_p2d_b, 1'b1} + {6'd0, gc_p2d_b[9:4]} + 12'd1;
wire [5:0] gc_lm_lit_r = {1'b0, gc_lm_wr[9:5] | {5{|gc_lm_wr[11:10]}}};
wire [5:0] gc_lm_lit_g = gc_lm_wg[11:6] | {6{|gc_lm_wg[13:12]}};
wire [5:0] gc_lm_lit_b = {1'b0, gc_lm_wb[9:5] | {5{|gc_lm_wb[11:10]}}};
`else
wire [5:0] gc_lm_lit_r = hlp_div_mul({5'd0, gc_p2d_r, 1'b0}, 1'b0);
wire [5:0] gc_lm_lit_g = hlp_div_mul({3'd0, gc_p2d_g, 1'b0}, 1'b1);
wire [5:0] gc_lm_lit_b = hlp_div_mul({5'd0, gc_p2d_b, 1'b0}, 1'b0);
`endif
wire [15:0] gc_lm_lit_color = {gc_lm_lit_r[4:0], gc_lm_lit_g, gc_lm_lit_b[4:0]};
always @(posedge clk) begin
    if(!reset_n || soft_reset || ring_reset) begin
        gc_lm_base<=0;gc_lm_sadd<=0;gc_lm_tadd<=0;gc_lm_shift<=0;gc_lm_pitch<=0;
        gc_lm_enable<=0;gc_lm_on<=0;
    end else begin
        if(state==S_PAY_DATA && cmd_type==8'h66 && cmd_payload_words==3) begin
            if(pay_idx==0)gc_lm_base<=ring_rd_data[25:1];
            if(pay_idx==1){gc_lm_tadd,gc_lm_sadd}<=ring_rd_data;
            if(pay_idx==2){gc_lm_enable,gc_lm_shift,gc_lm_pitch}<=ring_rd_data[7:0];
        end
        if(state==S_PAY_DATA && cmd_type==8'h66 && cmd_payload_words==1)
            {gc_lm_tadd,gc_lm_sadd}<=ring_rd_data;
        // Draw state settles before fragments enter the pipe.
        gc_lm_on<=gc_lm_enable && hlp_control[7] && !hlp_alpha_ctl[20];
    end
    if(`GPU_PIX_STATE==S_FRAG_PIPE && !fp_pipe_stall) begin
        gc_p2c_lm<=cmap_resp_data_b;
`ifdef INCLUDE_OUT_DITHER
        gc_p2d_r<=p2h2_color[15:11]*gc_p2c_lm[15:11] + {6'd0, gc_lm_off[4:1]};
`else
        gc_p2d_r<=p2h2_color[15:11]*gc_p2c_lm[15:11];
`endif
`ifdef INCLUDE_OUT_DITHER
        gc_p2d_g<=p2h2_color[10:5]*gc_p2c_lm[10:5] + {7'd0, gc_lm_off};
`else
        gc_p2d_g<=p2h2_color[10:5]*gc_p2c_lm[10:5];
`endif
`ifdef INCLUDE_OUT_DITHER
        gc_p2d_b<=p2h2_color[4:0]*gc_p2c_lm[4:0] + {6'd0, gc_lm_off[4:1]};
`else
        gc_p2d_b<=p2h2_color[4:0]*gc_p2c_lm[4:0];
`endif
    end
end
`endif
