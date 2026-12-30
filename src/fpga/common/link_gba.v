//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

//
// link_gba.v -- GBA "Normal 32-bit" serial: one word shifter for the link port.
//
// SCK idles high, bits change on the falling edge, are sampled on the rising
// edge, MSB first, 32 per word. Software starts every word. What the words
// mean is left to software, so one block serves every peer.
//
// CABLE=0: the peer drives SCK (a ChisLink). Data on SI and SO. SO is also the
//   ready line between words: high = not ready, low = armed.
// CABLE=1 adds what a link cable between two Pockets needs, chosen in CTRL:
//   - one side makes the clock (master), HALF_DIV clocks per half period
//   - data on SD instead of SI/SO, one direction at a time. A GBA cable ties SI
//     of its first plug to ground, so that side hears the other one only on SD.
//     A cable with crossed SI/SO works both ways at once, without SD.
//
// Register map (word offsets at 0x4D000000, same layout as link_lite):
//   0 CTRL/STATUS  W: [0]=enable [1]=reset/abort
//                     CABLE: [2]=master [3]=data on SD [4]=this side sends on SD
//                  R: [0]=enable [4]=idle (not armed) [5]=rx_ready
//                     [8]=1 (identifies this block; an absent link reads 0)
//                     [21:16]=bits left in the current word
//                     CABLE: [2]=master [3]=data on SD [9]=1 [10]=SI [11]=SD
//   1 TX_DATA      W: load a word and arm one 32-bit exchange
//   2 RX_DATA      R: received word, clears rx_ready
//
// A master must start a word only when the peer is armed: with SI/SO the peer's
// ready line is the SI bit, with SD software has to agree on turns.
//
// One shift register holds both directions, so RX_DATA is valid from rx_ready
// until the next TX_DATA write. A TX_DATA write while armed is ignored; abort
// first.
//

`default_nettype none

module link_gba #(
    parameter integer CABLE    = 0,
    parameter integer HALF_DIV = 195       // 256 kHz at 100 MHz
) (
    input  wire        clk,
    input  wire        reset_n,

    input  wire        reg_wr,
    input  wire        reg_rd,
    input  wire [4:0]  reg_addr,
    input  wire [31:0] reg_wdata,
    output reg  [31:0] reg_rdata,

    input  wire        link_si_i,
    input  wire        link_sck_i,
    input  wire        link_sd_i,
    output wire        link_so_o,
    output wire        link_so_oe,
    output wire        link_sck_o,
    output wire        link_sck_oe,
    output wire        link_sd_o,
    output wire        link_sd_oe,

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

// Cable options: constants without CABLE.
wire master, use_sd, send_sd;
wire sck_int, link_si_s, link_sd_s;
wire sck_in  = master ? sck_int : link_sck_i;
wire data_in = use_sd ? link_sd_i : link_si_i;
assign link_sck_o  = sck_int;
assign link_sck_oe = enable & master;
assign link_sd_o   = so;
assign link_sd_oe  = enable & use_sd & send_sd & armed & started;

assign link_so_o  = so;
assign link_so_oe = enable;
assign irq        = enable & rx_ready;

wire [2:0] cable_status = (CABLE != 0) ? {link_sd_s, link_si_s, 1'b1} : 3'b0;
always @(*) begin
    case (reg_addr)
        5'd0:    reg_rdata = {10'b0, bits_left, 4'b0, cable_status, 1'b1, 2'b0,
                              rx_ready, ~armed, use_sd, master, 1'b0, enable};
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
        sck_s <= {sck_s[1:0], sck_in};
        si_s  <= {si_s[1:0], data_in};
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

generate
if (CABLE != 0) begin : g_cable
    // Line levels for software, and the clock of the master: high while idle,
    // a falling edge half a period after arming, stopped by the last bit.
    reg [1:0] si_l, sd_l;
    reg       sck;
    reg [2:0] mode;
    assign {send_sd, use_sd, master} = mode;
    localparam integer W = $clog2(HALF_DIV);
    localparam [W-1:0] LAST = HALF_DIV - 1;
    reg [W-1:0] div;
    assign link_si_s = si_l[1];
    assign link_sd_s = sd_l[1];
    assign sck_int   = sck;
    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            mode <= 3'b0;
            si_l <= 2'b0; sd_l <= 2'b0; sck <= 1'b1; div <= 0;
        end else begin
            si_l <= {si_l[0], link_si_i};
            sd_l <= {sd_l[0], link_sd_i};
            if (reg_wr && reg_addr == 5'd0)
                mode <= reg_wdata[1] ? 3'b0 : reg_wdata[4:2];
            if (!armed || !master) begin
                sck <= 1'b1;
                div <= 0;
            end else if (div == LAST) begin
                sck <= ~sck;
                div <= 0;
            end else
                div <= div + 1'b1;
        end
    end
end else begin : g_no_cable
    assign link_si_s = 1'b0;
    assign link_sd_s = 1'b0;
    assign sck_int   = 1'b1;
    assign {send_sd, use_sd, master} = 3'b0;
end
endgenerate

endmodule
`default_nettype wire
