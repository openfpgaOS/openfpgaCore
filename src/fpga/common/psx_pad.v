//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
//
// One PlayStation pad on the Analogizer's controller port, small (ANALOGIZER_VGA=1).
//
// Same signals at the pins, clock for clock, as pad 1 of analogizer_psx (third_party/analogizer), which os20 and os25 use:
// a 125 kHz bit clock (250 kHz with fast), a byte every 32 bit times, a poll every 2048. Left out: the second pad,
// vibration, the multitap. test/tb_psx_pad.v runs both side by side.
//
// One shift register takes the whole answer, and its last six bytes are the buttons and sticks. The sticks of a pad
// without any, or of no pad, read as centered: the shift register goes on after the pad is let go and takes 0x80 bytes.
//
`default_nettype none
module psx_pad (
    input  wire        clk,
    input  wire        ena,          // 0: idle, buttons and sticks released
    input  wire        fast,
    output reg         pad_clk,
    output reg         pad_cmd,
    output reg         pad_att_n,
    input  wire        pad_dat,      // synchronized
    output reg  [15:0] buttons,      // Pocket order, 1 = pressed
    output reg  [31:0] sticks        // RY RX LY LX, 0x80 = center
);
    reg  [8:0]  div;
    reg         tick, half;          // half: level of the bit clock
    reg         ce_r, ce_f;          // the clock after its rising / falling edge
    reg  [10:0] t;                   // bit times; [9:5] byte, [4:0] place in it. The pad is asked in the first half.
    reg         gate_n, analog;
    reg  [47:0] sr;

    wire [4:0]  b   = t[4:0];
    wire [2:0]  bit_no = t[2:0] + 3'd3;                               // 13..20 -> 0..7
    // Bytes to the pad: 01 42 00 00 ...
    wire        cmd = t[9:5] == 5'd0 ? bit_no == 3'd0 :
                      t[9:5] == 5'd1 ? (bit_no == 3'd1 || bit_no == 3'd6) : 1'b0;
    wire        din = pad_att_n ? bit_no == 3'd7 : pad_dat;

    always @(posedge clk) begin
        tick <= div == 9'd0;
        div  <= div == 9'd0 ? (fast ? 9'd199 : 9'd399) : div - 9'd1;
        ce_r <= tick && !half;
        ce_f <= tick && half;
        if (tick) half <= !half;
        pad_clk <= gate_n | pad_att_n | half;
        if (ce_f) pad_cmd <= gate_n | pad_att_n | cmd;
        if (ce_r) begin
            t <= t + 11'd1;
            if (b == 5'd12) gate_n <= 1'b0;
            if (b == 5'd20) gate_n <= 1'b1;
            if (!gate_n) sr <= {din, sr[47:1]};
            if (t[9:0] == 10'd0) pad_att_n <= t[10];
            if (t[9:0] == 10'd63) analog <= sr[43:40] == 4'h3;        // low half of the ID: three words follow, else one
            if ((t[9:0] == 10'd158 && !analog) || t[9:0] == 10'd286) pad_att_n <= 1'b1;
            if (t == 11'd287) begin
                // START SELECT R3 L3 R2 L2 R1 L1 Y X B A RIGHT LEFT DOWN UP
                buttons <= ~{sr[3], sr[0], sr[2], sr[1], sr[9], sr[8], sr[11], sr[10],
                             sr[15], sr[12], sr[14], sr[13], sr[5], sr[7], sr[6], sr[4]};
                sticks  <= {sr[31:16], sr[47:32]};
            end
        end
        if (!ena) begin
            div <= 9'd0; tick <= 1'b0; half <= 1'b0; ce_r <= 1'b0; ce_f <= 1'b0; t <= 11'd0;
            gate_n <= 1'b1; pad_clk <= 1'b1; pad_cmd <= 1'b1; pad_att_n <= 1'b1;
            buttons <= 16'd0; sticks <= 32'h80808080;
        end
    end
endmodule
`default_nettype wire
