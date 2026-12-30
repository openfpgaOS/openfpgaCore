// SPDX-License-Identifier: Apache-2.0
// Half-Life fragment extension v1. Included inside gpu_core (common/os30)
// under INCLUDE_HLP_FRAGMENT. No SDK command or capability bit is repurposed.
// GPU_STATUS bit 12: 0x60 state (3 words), 0x61 fog table (offset + 32 words).
// control: blend[2:0], GL depth function[5:3], fog[6], enabled[7], alpha[15:8].
// Blend 0 retains legacy source-over; 1=src-alpha add, 2=add, 3=multiply,
// 4=2*multiply. Fog colors are channel units in unsigned Q8 (R/G, B).
reg [15:0] hlp_control;
// Decode the three depth-order outcomes once per state command, keeping the
// eight-way GL mode decoder out of the accumulator's per-pixel feedback path.
reg [2:0] hlp_depth_accept;
reg signed [31:0] hlp_depth_bias;
reg [31:0] hlp_biased_raw,hlp_unbiased_raw;
reg [37:0] hlp_bias_s1;
reg [15:0] hlp_bias_s2;
reg [15:0] hlp_fog_r, hlp_fog_g, hlp_fog_b;
reg [8:0] hlp_fog_offset;
`ifdef INCLUDE_SCREEN_TINT
reg [7:0] hlp_tint_keep;    // 255 - alpha of the tint
`endif
reg [15:0] hlp_fog_loaded;
`ifdef INCLUDE_HLP_FOG_M10K
// One M10K (512x18) instead of 16 MLABs. Table writes (0x61) and fragment
// reads never overlap, so no read-during-write behaviour is relied on.
(* ramstyle = "M10K, no_rw_check" *) reg [17:0] hlp_fog_lut [0:511];
`else
(* ramstyle = "MLAB, no_rw_check" *) reg [17:0] hlp_fog_lut [0:511];
`endif
// Command-type predecode for the 0x62 depth-bias load.  cmd_type and
// cmd_payload_words are written only in S_RING_WAIT and S_DECODE always
// follows, so by any S_PAY_DATA cycle this register already holds the same
// value as the combinational compare; the bias register's load enable then
// no longer carries the command decoder.
reg hlp_cmd_depth_bias;
always @(posedge clk)
    hlp_cmd_depth_bias <= cmd_type == 8'h62 && cmd_payload_words == 1;
`ifdef GC_TEX_UPLOAD_CMD
// Same predecode for the 0x67 texture upload (address word + at least one data word).
always @(posedge clk)
    gc_up_cmd <= cmd_type == 8'h67 && cmd_payload_words >= 13'd2;
`endif
`ifdef INCLUDE_GEOM_SHORT
// Three words, or the first of them alone: the other two stay as they are.
wire hlp_state_word = state == S_PAY_DATA && cmd_type == 8'h60 && cmd_payload_words[12:2] == 0 && cmd_payload_words[0];
`else
wire hlp_state_word = state == S_PAY_DATA && cmd_type == 8'h60 && cmd_payload_words == 3;
`endif
wire hlp_table_word = state == S_PAY_DATA && cmd_type == 8'h61 && cmd_payload_words == 33;
wire [8:0] hlp_table_addr = hlp_fog_offset + {3'd0, pay_idx} - 9'd1;
always @(posedge clk) begin
    // No reset on RAM contents: validity is reset separately, preserving RAM
    // inference and preventing an uninitialized table from affecting pixels.
    if (hlp_table_word && pay_idx != 0)
        hlp_fog_lut[hlp_table_addr] <= ring_rd_data[17:0];
end
always @(posedge clk) begin
    if (!reset_n || soft_reset || ring_reset) begin
        hlp_control <= 0;
        hlp_depth_accept <= 3'b110;
        hlp_depth_bias <= 0;
        hlp_fog_r <= 0; hlp_fog_g <= 0; hlp_fog_b <= 0;
        hlp_fog_offset <= 0; hlp_fog_loaded <= 0;
    end else begin
`ifndef GC_NO_DEPTH_BIAS
        if (state == S_PAY_DATA && hlp_cmd_depth_bias)
            hlp_depth_bias <= ring_rd_data;
`endif
        if (hlp_state_word) case (pay_idx)
            0: begin
                hlp_control <= ring_rd_data[15:0];
                // Bits are stored-depth comparisons: less, equal, greater.
                case (ring_rd_data[7] ? ring_rd_data[5:3] : 3'd3)
                    0: hlp_depth_accept <= 3'b000;
                    1: hlp_depth_accept <= 3'b100;
                    2: hlp_depth_accept <= 3'b010;
                    3: hlp_depth_accept <= 3'b110;
                    4: hlp_depth_accept <= 3'b001;
                    5: hlp_depth_accept <= 3'b101;
                    6: hlp_depth_accept <= 3'b011;
                    7: hlp_depth_accept <= 3'b111;
                endcase
            end
            1: begin hlp_fog_r <= ring_rd_data[15:0]; hlp_fog_g <= ring_rd_data[31:16]; end
`ifdef INCLUDE_GPU_FASTPATH
            2: begin
                hlp_fog_b <= ring_rd_data[15:0];
`ifdef INCLUDE_SCREEN_TINT
                hlp_tint_keep <= ring_rd_data[23:16];
`endif
            end
`else
            2: hlp_fog_b <= ring_rd_data[15:0];
`endif
        endcase
        if (hlp_table_word && pay_idx == 0) hlp_fog_offset <= {ring_rd_data[8:5], 5'b0};
        if (hlp_table_word && pay_idx == 32) hlp_fog_loaded[hlp_fog_offset[8:5]] <= 1'b1;
    end
end

function [31:0] hlp_biased_depth;
    input [31:0] value;
    reg signed [32:0] sum;
    begin
`ifdef INCLUDE_HLP_POLYGON_OFFSET
        sum = $signed({1'b0, value}) + $signed(hlp_offset_enabled ? hlp_offset_result : hlp_depth_bias);
`else
        sum = $signed({1'b0, value}) + $signed(hlp_depth_bias);
`endif
        hlp_biased_depth = sum < 1 ? 32'd1 : sum > 33'sh07fffff80 ? 32'h7fffff80 : sum[31:0];
    end
endfunction

function hlp_depth_pass;
    input [15:0] incoming, stored;
    begin
        // GL depth increases away from the eye; stored depth is inverse.
        hlp_depth_pass = incoming < stored ? hlp_depth_accept[0] :
                         incoming == stored ? hlp_depth_accept[1] :
                                              hlp_depth_accept[2];
    end
endfunction

// Products and normalization occupy separate existing blend stages. The
// former cb sums carry a 16-bit numerator; commit performs rounding/division.
// This keeps framebuffer selection, multiplication and division off one path.
wire [2:0] hlp_blend_mode = !hlp_control[7] ? 3'd0 :
`ifdef INCLUDE_HLP_ALPHA
    hlp_blend_op;
wire [7:0] hlp_fast_alpha=hlp_p2e_alpha,hlp_slow_alpha=hlp_p3_alpha;
`else
    hlp_control[2:0];
wire [7:0] hlp_fast_alpha=hlp_control[15:8],hlp_slow_alpha=hlp_control[15:8];
`endif
wire hlp_extended_blend=hlp_control[7] && hlp_blend_mode!=0;
// Draw state is settled before fragments enter the pipeline. Predecode its
// weights in registers so neither alpha-plane selection nor a mode decoder
// sits in front of the channel multiply/add DSPs.
reg hlp_weight_legacy,hlp_weight_alpha,hlp_weight_add,hlp_weight_mul;
reg hlp_weight_addalpha,hlp_weight_over,hlp_weight_twice;
always @(posedge clk) begin
    hlp_weight_legacy<=hlp_blend_mode==0;
    hlp_weight_alpha<=hlp_blend_mode==1 || hlp_blend_mode==5;
    hlp_weight_add<=hlp_blend_mode==2;
    hlp_weight_mul<=hlp_blend_mode==3 || hlp_blend_mode==4;
    hlp_weight_addalpha<=hlp_blend_mode==1;
    hlp_weight_over<=hlp_blend_mode==5;
    hlp_weight_twice<=hlp_blend_mode==4;
end
`ifdef INCLUDE_CB_SPLIT_MULT
reg [6:0] cb_inv_a6;
`endif
// Taken in every clock: hlp_p2e_alpha has the same value in the same clock. Weights and sp_a6 are settled long before a pixel gets here.
wire hlp_alpha_move = (`GPU_PIX_STATE==S_FRAG_PIPE) && !fp_pipe_stall;
wire [7:0] hlp_alpha_next = hlp_alpha_move ? hlp_p2b_alpha : hlp_p2e_alpha;
reg [7:0] hlp_fac_a, hlp_fac_b;
always @(posedge clk) begin
    hlp_fac_a <= ({8{hlp_weight_legacy}} & {1'b0,sp_a6}) | ({8{hlp_weight_alpha}} & hlp_alpha_next) | ({8{hlp_weight_add}} & 8'd1);
    hlp_fac_b <= ({8{hlp_weight_legacy}} & {1'b0,cb_inv_a6}) | ({8{hlp_weight_addalpha}} & 8'd255) | ({8{hlp_weight_add}} & 8'd1) | ({8{hlp_weight_over}} & ~hlp_alpha_next);
end
function [15:0] hlp_blend_fast;
    input [5:0] src, dst;
    hlp_blend_fast = src*(hlp_fac_a | ({8{hlp_weight_mul}} & {2'b0,dst})) + dst*hlp_fac_b;
endfunction
function [15:0] hlp_blend_product;
    input [5:0] src, dst;
    input [2:0] mode;
    input [7:0] alpha;
    reg [7:0] a,b;
    begin
        a=({8{hlp_weight_legacy}} & {1'b0,sp_a6})
         |({8{hlp_weight_alpha}} & alpha)
         |({8{hlp_weight_add}} & 8'd1)
         |({8{hlp_weight_mul}} & {2'b0,dst});
        b=({8{hlp_weight_legacy}} &
`ifdef INCLUDE_CB_SPLIT_MULT
           {1'b0,cb_inv_a6})
`else
           (8'd64-{1'b0,sp_a6}))
`endif
         |({8{hlp_weight_addalpha}} & 8'd255)
         |({8{hlp_weight_add}} & 8'd1)
         |({8{hlp_weight_over}} & ~alpha);
        hlp_blend_product=src*a+dst*b;
    end
endfunction
function [12:0] hlp_blend_finish;
    input [15:0] product;
    input green;
    input [2:0] mode;
    reg [8:0] alpha_sum;
    reg [7:0] hi,hi_p1;
    reg alpha_carry;
    reg [5:0] maximum,alpha_color,add_color,mul_color,mul_once,mul_twice;
    begin
        maximum=green?6'd63:6'd31;
        // Divide by 255: the quotient is the high byte plus a carry from
        // high+low (at most one correction).  Both candidates and their
        // clamps are formed in parallel with the high+low carry, which
        // then only selects; no adder sits after it.
        hi=product[15:8];
        hi_p1=hi+8'd1;
        alpha_sum={1'b0,hi}+{1'b0,product[7:0]};
        alpha_carry=|alpha_sum[8:7];
        alpha_color=alpha_carry
            ? (hi_p1>{2'd0,maximum}?maximum:hi_p1[5:0])
            : (hi>{2'd0,maximum}?maximum:hi[5:0]);
        add_color=product>{10'd0,maximum}?maximum:product[5:0];
        // Divide by 63 (green) / 31: evaluate the single and doubled
        // numerators side by side; the registered mode bit selects last.
        mul_once=hlp_div_mul(product,green);
        mul_twice=hlp_div_mul({product[14:0],1'b0},green);
        mul_color=hlp_weight_twice?mul_twice:mul_once;
        hlp_blend_finish={1'b0,
            hlp_weight_alpha?alpha_color:(hlp_weight_add?add_color:mul_color),6'd0};
    end
endfunction
function [5:0] hlp_div_mul;
    input [15:0] p;
    input green;
    reg [7:0] s;
    reg [5:0] x;
    reg one,two;
    begin
        if(green) begin
            x=p[11:6];
            s={2'd0,p[11:6]}+{2'd0,p[5:0]};
            one=s>=8'd32; two=s>=8'd95;
        end else begin
            x={1'b0,p[9:5]};
            s={3'd0,p[9:5]}+{3'd0,p[4:0]};
            one=s>=8'd16; two=s>=8'd47;
        end
        // x+one+two with both increments precomputed.
        hlp_div_mul=(p>=(green?16'd3969:16'd961))?(green?6'd63:6'd31)
            :(two?x+6'd2:(one?x+6'd1:x));
    end
endfunction

// Normalization is registered before the accumulator/commit mux. A new
// advanced blend holds the backend for one normalization cycle; no CPU wait
// or SDRAM round trip is involved. Legacy blends keep their original path.
reg [15:0] hlp_finished_color;
reg hlp_finished_valid;
wire hlp_finish_wait=(fbss==FBSS_IDLE)&&p3_valid&&!p3_discard&&!p3_z_test
    &&sp_truecolor&&sp_blend&&p3_cb_ready&&!p3_cb_stale
    &&hlp_extended_blend&&!hlp_finished_valid;
`ifdef INCLUDE_HLP_FINISH_PIPE
// Two-cycle normalization: the first wait cycle copies the selected blend
// sums out of the DSP result registers into fabric registers next to the
// divide, the second normalizes them.  Same operands (captured on the cycle
// the one-cycle form normalized them) and the same color; an extended-blend
// pixel holds the backend one more cycle.
reg [47:0] hlp_finish_sums;
reg hlp_finish_staged;
`ifdef INCLUDE_BLEND_PREFINISH
// Products of the pixel that waits in p2b go into the fast sum registers when p3 does not need them any more.
wire hlp_pre_free=hlp_extended_blend&&(hlp_finish_staged||hlp_sum_slow);
`endif
wire [12:0] hlp_norm_r=hlp_blend_finish(hlp_finish_sums[47:32],1'b0,hlp_blend_mode);
wire [12:0] hlp_norm_g=hlp_blend_finish(hlp_finish_sums[31:16],1'b1,hlp_blend_mode);
wire [12:0] hlp_norm_b=hlp_blend_finish(hlp_finish_sums[15:0],1'b0,hlp_blend_mode);
always @(posedge clk)begin
    if(!reset_n||soft_reset||ring_reset)begin
        hlp_finished_color<=0;hlp_finished_valid<=0;hlp_finish_staged<=0;
    end else if(`GPU_PIX_STATE==S_FRAG_PIPE)begin
        if(!fp_pipe_stall||fbss==FBSS_CB_RESOLVE)begin
            hlp_finished_valid<=0;hlp_finish_staged<=0;
`ifdef INCLUDE_BLEND_PREFINISH
            if(!fp_pipe_stall&&hlp_pre_ok)begin hlp_finish_sums<={hlp_fast_sum_r,hlp_fast_sum_g,hlp_fast_sum_b};hlp_finish_staged<=1;end
`endif
        end
        if(hlp_finish_wait)begin
            if(!hlp_finish_staged)begin
                hlp_finish_sums<={cb_sr,cb_sg,cb_sb};
                hlp_finish_staged<=1;
            end else begin
                hlp_finished_color<={hlp_norm_r[10:6],hlp_norm_g[11:6],hlp_norm_b[10:6]};
                hlp_finished_valid<=1;
            end
        end
    end
end
`else
wire [12:0] hlp_norm_r=hlp_blend_finish(cb_sr,1'b0,hlp_blend_mode);
wire [12:0] hlp_norm_g=hlp_blend_finish(cb_sg,1'b1,hlp_blend_mode);
wire [12:0] hlp_norm_b=hlp_blend_finish(cb_sb,1'b0,hlp_blend_mode);
always @(posedge clk)begin
    if(!reset_n||soft_reset||ring_reset)begin hlp_finished_color<=0;hlp_finished_valid<=0;end
    else if(`GPU_PIX_STATE==S_FRAG_PIPE)begin
        if(!fp_pipe_stall||fbss==FBSS_CB_RESOLVE)hlp_finished_valid<=0;
        if(hlp_finish_wait)begin
            hlp_finished_color<={hlp_norm_r[10:6],hlp_norm_g[11:6],hlp_norm_b[10:6]};
            hlp_finished_valid<=1;
        end
    end
end
`endif

`ifdef INCLUDE_SCREEN_TINT
// Screen tint: one constant colour mixed over every pixel in the fog's place
// (control bit 6, cores without fog). The state command carries source*alpha
// per channel in the fog colour's registers, so a channel is one product and
// one sum; the quotient is that of hlp_blend_finish for source-over. The sum
// cannot exceed 255*maximum, so it needs no clamp.
reg hlp_tint_on;
reg [13:0] hlp_tint_r,hlp_tint_g,hlp_tint_b;
function [5:0] hlp_tint_finish;
    input [13:0] sum;
    reg [8:0] carry;
    begin
        carry={3'd0,sum[13:8]}+{1'b0,sum[7:0]};
        hlp_tint_finish=sum[13:8]+{5'd0,|carry[8:7]};
    end
endfunction
wire [5:0] hlp_tint_fr=hlp_tint_finish(hlp_tint_r);
wire [5:0] hlp_tint_fg=hlp_tint_finish(hlp_tint_g);
wire [5:0] hlp_tint_fb=hlp_tint_finish(hlp_tint_b);
wire [15:0] hlp_tint_color={hlp_tint_fr[4:0],hlp_tint_fg,hlp_tint_fb[4:0]};
always @(posedge clk)begin
    // Draw state is settled before fragments enter the pipeline.
    hlp_tint_on<=hlp_control[7]&&hlp_control[6];
    if(`GPU_PIX_STATE==S_FRAG_PIPE&&!fp_pipe_stall)begin
        hlp_tint_r<=p2h2_color[15:11]*hlp_tint_keep+hlp_fog_r[12:0];
        hlp_tint_g<=p2h2_color[10:5]*hlp_tint_keep+hlp_fog_g[13:0];
        hlp_tint_b<=p2h2_color[4:0]*hlp_tint_keep+hlp_fog_b[12:0];
    end
end
`endif

// Fog: lookup -> interpolation product -> factor -> channel products -> sum.
// Every boundary follows the same stall signal as its color/depth metadata.
wire [15:0] hlp_optical_depth={p1_Dr,p1_Dg,p1_Db};
`ifdef INCLUDE_HLP_FOG_M10K
// The RAM's read register takes the lookup; the loaded check selects after it.
// Same value each enabled cycle as the registered form below.
reg [17:0] hlp_fog_q;
reg hlp_fog_ok;
wire [17:0] hlp_p2_segment = hlp_fog_ok ? hlp_fog_q : 18'd256;
`else
reg [17:0] hlp_p2_segment;
`endif
reg [6:0] hlp_p2_fraction;
reg [8:0] hlp_p2b_base,hlp_p2c_factor;
reg [15:0] hlp_p2b_delta;
wire [9:0] hlp_factor_sum={1'b0,hlp_p2b_base}+{1'b0,hlp_p2b_delta[15:7]}+{9'd0,hlp_p2b_delta[6]};
wire [8:0] hlp_inverse_factor=9'd256-hlp_p2c_factor;
reg [23:0] hlp_p2d_r0,hlp_p2d_r1,hlp_p2d_g0,hlp_p2d_g1,hlp_p2d_b0,hlp_p2d_b1;
always @(posedge clk)begin
    if(`GPU_PIX_STATE==S_FRAG_PIPE&&!fp_pipe_stall)begin
`ifdef INCLUDE_HLP_FOG_M10K
        hlp_fog_q<=hlp_fog_lut[hlp_optical_depth[15:7]];
        hlp_fog_ok<=&hlp_fog_loaded;
`else
        hlp_p2_segment<=(&hlp_fog_loaded)?hlp_fog_lut[hlp_optical_depth[15:7]]:18'd256;
`endif
        hlp_p2_fraction<=hlp_optical_depth[6:0];
        hlp_p2b_base<=hlp_p2_segment[8:0];
        hlp_p2b_delta<=hlp_p2_segment[17:9]*hlp_p2_fraction;
        hlp_p2c_factor<=|hlp_factor_sum[9:8]?9'd256:{1'b0,hlp_factor_sum[7:0]};
        hlp_p2d_r0<={p2h2_color[15:11],8'd0}*hlp_p2c_factor;
        hlp_p2d_g0<={p2h2_color[10:5],8'd0}*hlp_p2c_factor;
        hlp_p2d_b0<={p2h2_color[4:0],8'd0}*hlp_p2c_factor;
        hlp_p2d_r1<=hlp_fog_r*hlp_inverse_factor;
        hlp_p2d_g1<=hlp_fog_g*hlp_inverse_factor;
        hlp_p2d_b1<=hlp_fog_b*hlp_inverse_factor;
    end
end
function [15:0] hlp_fog_finish;
    input unused;
    reg [24:0] r,g,b;
    begin
        r=hlp_p2d_r0+hlp_p2d_r1+25'd32768;
        g=hlp_p2d_g0+hlp_p2d_g1+25'd32768;
        b=hlp_p2d_b0+hlp_p2d_b1+25'd32768;
        hlp_fog_finish={r[20:16],g[21:16],b[20:16]};
    end
endfunction
