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
// CABLE=2 adds, with every new bit 0 as before:
//   - a chain: a waiting side shows itself ready only if the one before it does
//   - faster clocks for the master
//   - SO low between words, SD high without a word: the ready signals and the
//     reset of a GBA wireless adapter
//   - the last bit of a word stays on SO for half a period, for a peer that
//     samples late
//   - those ready signals without software: SO low, wait for SI high, SO high,
//     wait for SI low, and only then rx_ready. A peer that does not answer
//     leaves STATUS[13] set, software has to look at the time.
//
// Register map (word offsets at 0x4D000000, same layout as link_lite):
//   0 CTRL/STATUS  W: [0]=enable [1]=reset/abort
//                     CABLE: [2]=master [3]=data on SD [4]=this side sends on SD
//                     CABLE=2: [5]=chain [7:6]=clock, 256 kHz << n
//                     [8]=SO low while not armed [9]=SD high [10]=keep the last bit
//                     [11]=ready signals after every word, use it with [8]
//                  R: [0]=enable [4]=idle (not armed) [5]=rx_ready
//                     [8]=1 (identifies this block; an absent link reads 0)
//                     [21:16]=bits left in the current word
//                     CABLE: [2]=master [3]=data on SD [9]=1 [10]=SI [11]=SD
//                     CABLE=2: [12]=1 [13]=ready signals not over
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
wire hold_last, hold_end;
wire sck_in  = master ? sck_int : link_sck_i;
wire data_in = use_sd ? link_sd_i : link_si_i;
assign link_sck_o  = sck_int;
assign link_sck_oe = enable & master;
// Without CABLE=2 these four are 0, and so_wait is 0.
wire so_low, sd_high, chained, hold, so_wait, ack_on, ack_wait, ack_high, ack_done;
assign link_sd_o   = so | sd_high;
assign link_sd_oe  = enable & (sd_high | (use_sd & send_sd & armed & started));

assign link_so_o  = ((so | so_wait) & ~(so_low & ~armed & ~hold)) | ack_high;
assign link_so_oe = enable;
assign irq        = enable & rx_ready;

wire [4:0] cable_status = (CABLE != 0) ? {ack_wait, CABLE > 1, link_sd_s, link_si_s, 1'b1} : 5'b0;
always @(*) begin
    case (reg_addr)
        5'd0:    reg_rdata = {10'b0, bits_left, 2'b0, cable_status, 1'b1, 2'b0,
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

        if (hold_end)
            so <= 1'b1;
        if (ack_done)
            rx_ready <= 1'b1;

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
                    rx_ready <= ~ack_on;
                    if (!hold_last)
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
    reg [W-1:0] div;
    wire [W-1:0] LAST;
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

    if (CABLE > 1) begin : g_more
        reg [6:0] more;
        reg [1:0] ack;
        reg       held;
        reg [W-1:0] left;
        wire [1:0] speed = more[2:1];
        localparam [W-1:0] D0 = HALF_DIV - 1, D1 = HALF_DIV / 2 - 1, D2 = HALF_DIV / 4 - 1, D3 = HALF_DIV / 8 - 1;
        assign LAST      = speed[1] ? (speed[0] ? D3 : D2) : (speed[0] ? D1 : D0);
        assign chained   = more[0];
        assign so_low    = more[3];
        assign sd_high   = more[4];
        assign so_wait   = chained & armed & ~started & ~master & link_si_s;
        assign hold_last = more[5];
        assign hold      = held;
        assign ack_on    = more[6];
        assign ack_wait  = ack != 2'd0 && !armed;
        assign ack_high  = ack == 2'd2;
        assign ack_done  = ack_high && !link_si_s;
        assign hold_end  = held && left == 0;
        always @(posedge clk or negedge reset_n) begin
            if (!reset_n) begin
                more <= 7'b0; ack <= 2'd0; held <= 1'b0; left <= 0;
            end else begin
                if (reg_wr && reg_addr == 5'd0)
                    more <= reg_wdata[1] ? 7'b0 : reg_wdata[11:5];
                if (reg_wr && reg_addr == 5'd0 && reg_wdata[1])
                    ack <= 2'd0;
                else if (armed)
                    ack <= {1'b0, ack_on};
                else if (!held && ack == 2'd1 && link_si_s)
                    ack <= 2'd2;
                else if (ack_done)
                    ack <= 2'd0;
                if (armed) begin
                    held <= hold_last;
                    left <= LAST;
                end else if (hold_end || (reg_wr && reg_addr == 5'd0 && reg_wdata[1]))
                    held <= 1'b0;
                else
                    left <= left - 1'b1;
            end
        end
    end else begin : g_no_more
        assign LAST = HALF_DIV - 1;
        assign {so_low, sd_high, chained, hold, so_wait, hold_last, hold_end, ack_on, ack_wait, ack_high, ack_done} = 11'b0;
    end
end else begin : g_no_cable
    assign link_si_s = 1'b0;
    assign link_sd_s = 1'b0;
    assign sck_int   = 1'b1;
    assign {send_sd, use_sd, master} = 3'b0;
    assign {so_low, sd_high, chained, hold, so_wait, hold_last, hold_end, ack_on, ack_wait, ack_high, ack_done} = 11'b0;
end
endgenerate

endmodule
`default_nettype wire
