//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

//
// link_gba.v -- GBA "Normal 32-bit" serial, external clock (slave) only.
//
// The peer (e.g. a ChisLink) drives SCK. SCK idles high, bits change on the
// falling edge, are sampled on the rising edge, MSB first, 32 per word.
// SO doubles as the ready line between words: high = not ready, low = armed.
//
// Register map (word offsets at 0x4D000000, same layout as link_lite):
//   0 CTRL/STATUS  W: [0]=enable [1]=reset/abort
//                  R: [0]=enable [4]=idle (not armed) [5]=rx_ready
//                     [8]=1 (identifies this block; an absent link reads 0)
//                     [21:16]=bits left in the current word
//   1 TX_DATA      W: load a word and arm one 32-bit exchange
//   2 RX_DATA      R: received word, clears rx_ready
//
// One shift register holds both directions, so RX_DATA is valid from rx_ready
// until the next TX_DATA write. A TX_DATA write while armed is ignored; abort
// first. Every exchange is started by software, one word at a time.
//

`default_nettype none

module link_gba (
    input  wire        clk,
    input  wire        reset_n,

    input  wire        reg_wr,
    input  wire        reg_rd,
    input  wire [4:0]  reg_addr,
    input  wire [31:0] reg_wdata,
    output reg  [31:0] reg_rdata,

    input  wire        link_si_i,
    input  wire        link_sck_i,
    output wire        link_so_o,
    output wire        link_so_oe,

    output wire        irq
);

reg        enable;
reg        armed;
reg        rx_ready;
reg        started;      // first falling edge of the armed word seen
reg        so;
reg [5:0]  bits_left;
reg [31:0] shift;

// Two-flop synchronisers, then SCK must hold for two samples to count. SI goes
// through the same number of stages, so the pair keeps its phase.
reg [2:0] sck_s;
reg [2:0] si_s;
reg       sck_f;
wire sck_hi = &sck_s[2:1];
wire sck_lo = ~|sck_s[2:1];
wire rise = ~sck_f & sck_hi;
wire fall =  sck_f & sck_lo;

assign link_so_o  = so;
assign link_so_oe = enable;
assign irq        = enable & rx_ready;

always @(*) begin
    case (reg_addr)
        5'd0:    reg_rdata = {10'b0, bits_left, 7'b0, 1'b1, 2'b0,
                              rx_ready, ~armed, 3'b0, enable};
        5'd2:    reg_rdata = shift;
        default: reg_rdata = 32'd0;
    endcase
end

always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        enable <= 1'b0; armed <= 1'b0; rx_ready <= 1'b0; started <= 1'b0;
        so <= 1'b1; bits_left <= 6'd0; shift <= 32'd0;
        sck_s <= 3'h7; si_s <= 3'd0; sck_f <= 1'b1;
    end else begin
        sck_s <= {sck_s[1:0], link_sck_i};
        si_s  <= {si_s[1:0], link_si_i};
        if (sck_hi) sck_f <= 1'b1;
        if (sck_lo) sck_f <= 1'b0;

        if (reg_rd && reg_addr == 5'd2)
            rx_ready <= 1'b0;

        if (armed) begin
            if (fall) begin
                so <= shift[31];
                started <= 1'b1;
            end
            // A word starts with a falling edge: ignore a rise before it.
            if (rise && started) begin
                shift <= {shift[30:0], si_s[2]};
                bits_left <= bits_left - 6'd1;
                if (bits_left == 6'd1) begin
                    armed <= 1'b0;
                    rx_ready <= 1'b1;
                    so <= 1'b1;
                end
            end
        end

        if (reg_wr && reg_addr == 5'd0) begin
            enable <= reg_wdata[0] & ~reg_wdata[1];
            if (reg_wdata[1]) begin
                armed <= 1'b0; rx_ready <= 1'b0; so <= 1'b1;
                bits_left <= 6'd0;
            end
        end
        if (reg_wr && reg_addr == 5'd1 && enable && !armed) begin
            shift <= reg_wdata;
            armed <= 1'b1;
            started <= 1'b0;
            rx_ready <= 1'b0;
            bits_left <= 6'd32;
            so <= 1'b0;
        end
    end
end

endmodule
`default_nettype wire
