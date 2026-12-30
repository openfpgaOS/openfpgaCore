//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
//
// PS/2 keyboard and mouse on the Analogizer's controller port, small (ANALOGIZER_PS2=1).
//
// Only the bits are handled here. Whole frames go into a queue; the OS (targets/pocket/ps2.c) checks them and turns them
// into the reports of the dock's keyboard and mouse. Pinout and the way the shared data pins are driven follow RndMnkIII's
// PS/2 port for the Analogizer (Quake2-Analogizer-PS2Lite): lines are pulled low or let go, never driven high.
//
// One 32x16 MLAB holds the frame under way of each device (words 0 keyboard, 1 mouse) and the queue (words 16 to 31).
// A frame under way is {device, bits so far, 11 bits}. The same shift sends a command to the mouse: the frame waits in the
// mouse's word, each clock of the mouse puts bit 0 on the wire and takes in what the wire says. So a command that was taken
// comes back as a frame with stop bit 0, which is the mouse's acknowledge.
//
`default_nettype none
module ps2_port (
    input  wire        clk,
    input  wire        reset,
    input  wire [14:0] tick,         // free running
    input  wire        port_free,    // the CPU does not look at q
    input  wire        wr_ctrl,      // wdata: [3] on, [4] hold both clocks low, [5] send the frame
    input  wire        wr_frame,     // wdata: [10:0] frame to the mouse without its start bit, lowest bit first
    input  wire [10:0] wdata,
    input  wire        pop,
    output wire [15:0] q,            // [15] a frame is here, [14] from the mouse, [10:0] stop, parity, data, start
    output reg         on,
    input  wire        kclk, kdat, mclk, mdat,               // synchronized
    output wire        kclk_low, mclk_low, dat_low
);
    reg         hold, tx, out;
    (* ramstyle = "MLAB, no_rw_check" *) reg [15:0] mem [0:31];
    reg  [3:0]  wp, rp;
    reg  [3:0]  hk, hm;              // the last samples of each clock, 2.7 us apart
    reg  [1:0]  seen;                // clocks in this stretch of 0.35 ms
    reg         dev, look, work, fall, push;

    wire [15:0] w      = mem[port_free ? {4'd0, dev} : {1'b1, rp}];
    wire        last   = w[14:11] == 4'd10;
    wire [3:0]  h      = dev ? hm : hk;
    wire        edge_n = h == 4'b1100;
    wire        dead   = hold || (tx && !dev);                // our own edges, not the device's
    wire        go     = port_free && !wr_frame;
    wire [3:0]  n      = (!fall || dead) ? 4'd0 : w[14:11] == 4'd11 ? 4'd1 : w[14:11] + 4'd1;
    wire [3:0]  wp1    = wp + 4'd1;

    assign q        = {wp != rp, w[15], 3'd0, w[10:0]};
    assign kclk_low = hold | tx;     // the data pins have one direction: the keyboard waits while the mouse is sent to
    assign mclk_low = hold;
    assign dat_low  = tx & ~out;

    always @(posedge clk) begin
        // One device every 128 clocks.
        look <= tick[6:0] == 7'd0 && !work && !push;
        if (tick[6:0] == 7'd0 && !work && !push) begin
            dev <= tick[7];
            if (tick[7]) hm <= {hm[2:0], mclk}; else hk <= {hk[2:0], kclk};
        end
        if (look) begin
            fall <= edge_n;
            work <= edge_n || (tick[14:8] == 7'd0 && !seen[dev]);        // no clock for a while: the next one starts a frame
            if (edge_n || tick[14:8] == 7'd0) seen[dev] <= edge_n;
        end
        if (work && go) begin
            work <= 1'b0;
            if (fall && !dead) begin
                push <= last;
                if (dev) begin
                    out <= w[0];
                    if (last) tx <= 1'b0;
                end
            end
        end
        if (push && go) begin
            push <= 1'b0;
            if (wp1 != rp) wp <= wp1;
        end
        if (pop && wp != rp) rp <= rp + 4'd1;
        if (!tx) out <= 1'b0;
        if (wr_ctrl) {tx, hold, on} <= wdata[5:3];
        if (reset || !on) begin
            work <= 1'b0; push <= 1'b0; look <= 1'b0; wp <= 4'd0; rp <= 4'd0; hk <= 4'd0; hm <= 4'd0; seen <= 2'd0;
        end
        if (reset) {tx, hold, on} <= 3'd0;
        if (wr_frame || ((work || push) && go))
            mem[wr_frame ? 5'd1 : push ? {1'b1, wp} : {4'd0, dev}] <=
                {wr_frame | dev, wr_frame ? 4'd0 : n, wr_frame ? wdata : (work && fall) ? {dev ? mdat : kdat, w[10:1]} : w[10:0]};
    end
    // synthesis translate_off
    integer i;
    initial for (i = 0; i < 32; i = i + 1) mem[i] = 16'd0;
    // synthesis translate_on
endmodule
`default_nettype wire
