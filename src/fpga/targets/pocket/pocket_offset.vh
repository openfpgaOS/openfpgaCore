// SPDX-License-Identifier: Apache-2.0
// 0x64: signed factor*2 (word 0), signed constant inverse-depth bias (word 1).
// The CPU converts GL units once; the existing depth-plane divider supplies
// per-pixel slopes. Four small register stages finish before fragment startup.
// 0x62 restores the legacy constant-only mode for CPU-clipped triangles.
reg hlp_offset_enabled;
reg signed [3:0] hlp_offset_factor;
reg signed [31:0] hlp_offset_units,hlp_offset_result;
reg [31:0] hlp_offset_abs_x,hlp_offset_abs_y;
reg signed [33:0] hlp_offset_scaled,hlp_offset_sum;
`ifdef INCLUDE_HLP_OFFSET_SPLIT
// Timing: register the unsigned magnitude and its sign; the sum stage adds or
// subtracts it (same 34-bit result as negate-then-add, same latency).
reg [32:0] hlp_offset_mag_r;
reg hlp_offset_neg;
`endif
reg [2:0] hlp_offset_valid;
`ifdef INCLUDE_DERIVE_PIPELINE
wire hlp_offset_capture = dp_on && dp_v2 && dp_slot == 3'd4 && dv_attr == 4'd6;
`else
wire hlp_offset_capture = state == S_TRI_DERIVE && dstate == DRV_ORG_FORM && dv_attr == 4'd6;
`endif
wire [31:0] hlp_offset_slope = hlp_offset_abs_x > hlp_offset_abs_y ? hlp_offset_abs_x : hlp_offset_abs_y;
wire [32:0] hlp_offset_magnitude = (hlp_offset_factor == 4'sd1 || hlp_offset_factor == -4'sd1)
    ? {2'b0,hlp_offset_slope[31:1]} :
    (hlp_offset_factor == 4'sd2 || hlp_offset_factor == -4'sd2) ? {1'b0,hlp_offset_slope} :
    (hlp_offset_factor == 4'sd4 || hlp_offset_factor == -4'sd4) ? {hlp_offset_slope,1'b0} : 33'd0;
always @(posedge clk) begin
    if(!reset_n || soft_reset || ring_reset) begin
        hlp_offset_enabled <= 0; hlp_offset_factor <= 0; hlp_offset_units <= 0;
        hlp_offset_result <= 0; hlp_offset_valid <= 0;
        hlp_offset_abs_x <= 0; hlp_offset_abs_y <= 0;
        hlp_offset_scaled <= 0; hlp_offset_sum <= 0;
`ifdef INCLUDE_HLP_OFFSET_SPLIT
        hlp_offset_mag_r <= 0; hlp_offset_neg <= 0;
`endif
    end else begin
        if(state == S_PAY_DATA && cmd_type == 8'h62 && cmd_payload_words == 1)
            hlp_offset_enabled <= 0;
        if(state == S_PAY_DATA && cmd_type == 8'h64 && cmd_payload_words == 2) begin
            if(pay_idx == 0) hlp_offset_factor <= ring_rd_data[3:0];
            else begin hlp_offset_units <= ring_rd_data; hlp_offset_enabled <= 1; end
        end
        hlp_offset_valid <= {hlp_offset_valid[1:0],hlp_offset_capture};
        if(hlp_offset_capture) begin
            hlp_offset_abs_x <= dv_du[31] ? -dv_du : dv_du;
            hlp_offset_abs_y <= dv_dv[31] ? -dv_dv : dv_dv;
        end
        if(hlp_offset_valid[0])
`ifdef INCLUDE_HLP_OFFSET_SPLIT
            begin hlp_offset_mag_r <= hlp_offset_magnitude; hlp_offset_neg <= hlp_offset_factor[3]; end
`else
            hlp_offset_scaled <= hlp_offset_factor[3]
                ? -$signed({1'b0,hlp_offset_magnitude}) : $signed({1'b0,hlp_offset_magnitude});
`endif
        if(hlp_offset_valid[1])
`ifdef INCLUDE_HLP_OFFSET_SPLIT
            hlp_offset_sum <= hlp_offset_neg
                ? $signed(hlp_offset_units) - $signed({1'b0,hlp_offset_mag_r})
                : $signed(hlp_offset_units) + $signed({1'b0,hlp_offset_mag_r});
`else
            hlp_offset_sum <= hlp_offset_scaled + $signed(hlp_offset_units);
`endif
        if(hlp_offset_valid[2])
            hlp_offset_result <= hlp_offset_sum > 34'sh07fffffff ? 32'h7fffffff :
                hlp_offset_sum < -34'sh080000000 ? 32'h80000000 : hlp_offset_sum[31:0];
    end
end
