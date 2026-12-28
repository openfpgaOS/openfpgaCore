// SPDX-License-Identifier: Apache-2.0
// Rows of a triangle, prepared ahead of the pixels. Included at file scope
// from common/os30/gpu_core.v under INCLUDE_ROW_FLOW (a header, so it is never
// compiled on its own).
//
// The edge walker delivers one record per row: first pixel, line and length.
// Nine values at the row's first pixel follow from it, and from three of them
// (s, t and 1 over z) the texture coordinates every 16 pixels. The units this
// one replaces prepared one row while the one before was drawn, and began its
// perspective behind the last pixel of that row. Here up to 15 rows are under
// way at once, so that a short row need not wait for its texture coordinates:
//
//   row engine    nine values of a row in nine clocks, into the row memory
//   perspective   from there 1/z, s/z and t/z; s and t at two points, a new
//                 pair every 8 clocks, into the queue of points
//   segments      start, step and growth of the step for the next 16 pixels
//   next row      the row's other values, from the memory into registers
//
// The rows' values may be computed while the triangle's last planes are still
// missing: the row engine waits for the plane it needs. The arithmetic is that
// of gpu_core's perspective unit (INCLUDE_PERSP_PAIR), bit for bit.
`default_nettype none
module pocket_row_flow #(
    parameter ADDR_W = 26
) (
    input  wire                      clk,
    input  wire                      clear,       // no triangle in work: forget all rows

    // The triangle
    input  wire                      span_axis,   // the addresses' major step belongs to u
    input  wire                      persp,       // s and t are given over z
    input  wire        [3:0]         planes,      // attribute planes stored so far (s, t, 1/z, green, red, blue, depth)

    // Edge walker
    input  wire                      rec_valid,
    output wire                      rec_ready,
    input  wire signed [15:0]        rec_u,
    input  wire signed [15:0]        rec_v,
    input  wire        [15:0]        rec_count,

    // Plane memory; the data follow one clock behind the address
    output wire        [3:0]         step_addr,
    output wire        [3:0]         origin_addr,
    input  wire signed [31:0]        plane_du,
    input  wire signed [31:0]        plane_dv,
    input  wire signed [31:0]        plane_origin,

    // Table of reciprocals; the data follow one clock behind the address
    output wire        [9:0]         table_addr,
    input  wire        [15:0]        table_data,

    // The next row; its first segment may still be missing
    output reg                       row_valid,
    input  wire                      row_take,
    output reg         [11:0]        row_count,
    output reg         [ADDR_W-1:0]  row_fb,
    output reg         [ADDR_W-1:0]  row_z,
`ifdef INCLUDE_TEX_DITHER
    output reg         [1:0]         row_line,    // the line on the screen, modulo 4
`endif
    output reg  signed [23:0]        row_g,
    output reg  signed [23:0]        row_r,
    output reg  signed [23:0]        row_b,
    output reg  signed [31:0]        row_depth,
    output wire                      rows_open,   // rows taken from the walker, not yet by the pixels
    output reg  signed [23:0]        step_g,      // steps along the triangle's rows
    output reg  signed [23:0]        step_r,
    output reg  signed [23:0]        step_b,
    output reg  signed [31:0]        step_depth,

    // The next segment of 16 pixels, or a whole row if 1/z is the same along it
    output reg                       flat,        // 1/z is constant (or s and t are not over z)
    output reg                       seg_valid,
    input  wire                      seg_take,
    output wire signed [31:0]        seg_s,       // at its first pixel
    output wire signed [31:0]        seg_t,
    output reg  signed [31:0]        seg_sstep,   // step to its second pixel
    output reg  signed [31:0]        seg_tstep,
    output reg  signed [31:0]        seg_scc,     // growth of the step per pixel
    output reg  signed [31:0]        seg_tcc
);

// s/z, t/z and 1/z from one pixel of a row to the next. These and the other
// steps pass by when the row engine reads the planes; each is there before
// something needs it, and the same in all rows of a triangle.
reg signed [31:0] step_s, step_t, step_z;
always @(posedge clk) flat <= !persp || step_z == 32'sd0;

// ---------------------------------------------------------------------------
// Row memory: 16 rows of up to 16 values, the oldest one kept free
// ---------------------------------------------------------------------------
// The values are numbered like the rows of the plane memory. A row's length
// lies in the spare bits: its segments - 1 beside 1/z, itself beside the two
// addresses.
localparam [3:0] V_FB = 4'd0, V_S = 4'd1, V_T = 4'd2, V_ZINV = 4'd3, V_GREEN = 4'd4,
                 V_Z = 4'd5, V_RED = 4'd8, V_BLUE = 4'd9, V_DEPTH = 4'd10;

(* ramstyle = "M10K, no_rw_check" *) reg [39:0] row_mem [0:255];
reg  [39:0] row_q;
reg  [4:0]  n_in;       // rows taken from the walker
reg  [4:0]  n_done;     // rows completely in the memory
reg  [3:0]  n_val;      // values of the row behind them that are in it
reg  [4:0]  n_out;      // rows taken by the pixels
reg  [4:0]  n_zinv;     // rows whose 1/z is in the memory
assign rows_open = n_in != n_out;

// ---------------------------------------------------------------------------
// Row engine: value = origin + u * du + v * dv
// ---------------------------------------------------------------------------
// The perspective unit waits for the first three values.
function [3:0] value_at;
    input [3:0] step;
    case (step)
        4'd0:    value_at = V_ZINV;
        4'd1:    value_at = V_S;
        4'd2:    value_at = V_T;
        4'd3:    value_at = V_FB;
        4'd4:    value_at = V_Z;
        4'd5:    value_at = V_GREEN;
        4'd6:    value_at = V_RED;
        4'd7:    value_at = V_BLUE;
        default: value_at = V_DEPTH;
    endcase
endfunction

reg  [3:0]  step;       // the value to start; 0: the first one of the next row
reg         room;
reg  [39:0] rec;        // {length, v, u} of the row in work
wire        plane_there = planes >= (step < 4'd5 ? 4'd3 : step - 4'd1);
wire        begins      = plane_there && (step != 4'd0 || (rec_valid && room));
assign      rec_ready   = plane_there && step == 4'd0 && room;
assign      step_addr   = value_at(step);

reg         on1, on2, on3;      // value in the clocks behind: planes read, factors, products
reg  [3:0]  val1, val2, val3;
assign      origin_addr = val2;
wire        address1 = val1 == V_FB || val1 == V_Z;
reg  signed [15:0] mul_u, mul_v;
reg  signed [31:0] mul_du, mul_dv;
(* multstyle = "dsp" *) reg signed [31:0] prod_u, prod_v;
wire signed [31:0] value  = plane_origin + prod_u + prod_v;
wire signed [31:0] along  = span_axis ? plane_dv : plane_du;
wire [11:0] length = rec[39:28];
wire [11:0] length_m1 = length - 12'd1;
wire [7:0]  spare = val3[1] ? length_m1[11:4] : val3[0] ? {
`ifdef INCLUDE_TEX_DITHER
    2'd0, rec[13:12],
`else
    4'd0,
`endif
    length[11:8]} : length[7:0];

always @(posedge clk) begin
    // At least 9 clocks lie between two rows, and rows leave at any time, so
    // the comparison may be a clock old. The row before the next one may still
    // be in the perspective unit's work: at most 15 of 16.
    room <= (n_in - n_out) < 5'd15;
    if (begins) step <= (step == 4'd8) ? 4'd0 : step + 4'd1;
    if (rec_valid && rec_ready) begin
        rec  <= {rec_count[11:0], rec_v, rec_u[11:0]};
        n_in <= n_in + 5'd1;
    end
    on1 <= begins; on2 <= on1; on3 <= on2;
    val1 <= step_addr; val2 <= val1; val3 <= val2;
    mul_u  <= (address1 && !span_axis) ? $signed(rec[27:12]) : {{4{rec[11]}}, rec[11:0]};
    mul_v  <= (address1 && !span_axis) ? {{4{rec[11]}}, rec[11:0]} : $signed(rec[27:12]);
    mul_du <= plane_du;
    mul_dv <= plane_dv;
    prod_u <= mul_u * mul_du;
    prod_v <= mul_v * mul_dv;
    if (on1)
        case (val1)
            V_ZINV:  step_z     <= along;
            V_S:     step_s     <= along;
            V_T:     step_t     <= along;
            V_GREEN: step_g     <= along[23:0];
            V_RED:   step_r     <= along[23:0];
            V_BLUE:  step_b     <= along[23:0];
            V_DEPTH: step_depth <= along;
            default: ;
        endcase
    if (on3) begin
        if (val3 == V_ZINV) n_zinv <= n_zinv + 5'd1;
        if (val3 == V_DEPTH) begin
            n_done <= n_done + 5'd1;
            n_val  <= 4'd0;
        end else
            n_val  <= n_val + 4'd1;
    end
    if (clear) begin
        step <= 4'd0; room <= 1'b1;
        on1 <= 1'b0; on2 <= 1'b0; on3 <= 1'b0;
        n_in <= 5'd0; n_done <= 5'd0; n_val <= 4'd0; n_zinv <= 5'd0;
    end
end
always @(posedge clk)
    if (on3) row_mem[{n_done[3:0], val3}] <= {spare, value};
`ifdef VERILATOR
always @(posedge clk)
    if (rec_valid && rec_ready && !clear
        && (rec_count == 16'd0 || rec_count[15:12] != 4'd0 || rec_u[15:12] != {4{rec_u[11]}}))
        $fatal(1, "INCLUDE_ROW_FLOW: row from %h, length %h", rec_u, rec_count);
`endif

// ---------------------------------------------------------------------------
// The next row's other values
// ---------------------------------------------------------------------------
reg  [2:0]  load;           // value to ask for, 0 to 5; 6: all asked for
reg         load1;          // a value arrives
reg  [2:0]  load1_no;
wire        z_read;         // the perspective unit reads; it goes first
wire [3:0]  z_value;
wire        load_there = n_out != n_done || n_val > {1'b0, load} + 4'd3;
wire        load_read  = load < 3'd6 && load_there && !z_read;
reg  [4:0]  z_row;          // the perspective unit's row
wire [3:0]  load_value = value_at({1'b0, load} + 4'd3);
always @(posedge clk)
    row_q <= row_mem[z_read ? {z_row[3:0], z_value} : {n_out[3:0], load_value}];

always @(posedge clk) begin
    load1    <= load_read;
    load1_no <= load;
    if (load_read) load <= load + 3'd1;
    if (load1)
        case (load1_no)
            3'd0:    begin row_count[7:0]  <= row_q[39:32]; row_fb <= row_q[ADDR_W-1:0]; end
            3'd1:    begin row_count[11:8] <= row_q[35:32]; row_z  <= row_q[ADDR_W-1:0];
`ifdef INCLUDE_TEX_DITHER
                row_line <= row_q[37:36];
`endif
            end
            3'd2:    row_g <= row_q[23:0];
            3'd3:    row_r <= row_q[23:0];
            3'd4:    row_b <= row_q[23:0];
            default: begin row_depth <= row_q[31:0]; row_valid <= 1'b1; end
        endcase
    if (row_take) begin
        n_out     <= n_out + 5'd1;
        row_valid <= 1'b0;
        load      <= 3'd0;
    end
    if (clear) begin
        n_out <= 5'd0; row_valid <= 1'b0; load <= 3'd0; load1 <= 1'b0;
    end
end

// ---------------------------------------------------------------------------
// Perspective: s = s/z * (1 / (1/z)), t alike, two points at a time
// ---------------------------------------------------------------------------
// A row needs the points at its first pixel and at the end of each segment,
// also of the last one, which reaches behind the row. A flat row needs one
// point and its step. Clocks of a pair (A, B):
//    0   A's 1/z is there; it moves on to B's (16 pixels further)
//    1   magnitudes, leading zeros, table, seed of the reciprocal: B one clock
//        behind A
//    4   x * seed launched (5: B), 7 seed * (2 - x * seed) (8: B)
//        the pair behind may bring its 1/z from now on
//   10   s/z and t/z times the reciprocal (11: B, or the steps of a flat row)
//   13   rounded, 14 into the queue (15: B)
// The factors of pairs that start 8 clocks apart do not meet.
function [4:0] leading_zeros;    // 31 for 0 as well as for 1
    input [31:0] v;
    reg [15:0] half;
    reg [7:0]  octet;
    reg [3:0]  nibble;
    reg [1:0]  pair;
    begin
        leading_zeros[4] = v[31:16] == 16'd0;
        half   = leading_zeros[4] ? v[15:0] : v[31:16];
        leading_zeros[3] = half[15:8] == 8'd0;
        octet  = leading_zeros[3] ? half[7:0] : half[15:8];
        leading_zeros[2] = octet[7:4] == 4'd0;
        nibble = leading_zeros[2] ? octet[3:0] : octet[7:4];
        leading_zeros[1] = nibble[3:2] == 2'd0;
        pair   = leading_zeros[1] ? nibble[1:0] : nibble[3:2];
        leading_zeros[0] = !pair[1];
    end
endfunction

reg  [15:1] at;             // at[n]: a pair is in clock n
reg         z_need;         // the next pair begins a row: ask for its 1/z
reg         z_comes;        // it arrives
reg         z_there;        // z holds the next pair's first 1/z
reg         z_first;        // that pair begins a row
reg         z_clamp;        // else: its first point is clamped
reg  [7:0]  z_left;         // points of the row behind the first pair, or behind the one in work
reg  signed [31:0] z, s_z, t_z;
wire        points_free;
wire        pair     = z_there && at[7:1] == 7'd0 && points_free;
wire        pair_two = z_first || z_left != 8'd1;   // B is needed too
wire        go_on    = at[4] && z_left != 8'd0;     // the row's next pair

// Flags of the pair in clocks 1 to 7 and of the one in clocks 8 to 15
reg         a_first, a_two, a_clampa, a_clampb, a_round;
reg         b_first, b_two, b_clampa, b_clampb, b_round;

wire        ask    = z_need && z_row != n_zinv;
wire        read_s = at[2] && a_first;
wire        read_t = at[3] && a_first;
assign      z_read  = ask || read_s || read_t;
assign      z_value = read_s ? V_S : read_t ? V_T : V_ZINV;

// Clamp near 1/z = 0: a point whose 1/z has another sign than the one before
// or less than a quarter of its magnitude takes that point's s and t. See
// gpu_core: pss_zinv_clamp_r.
reg         was_negative, was_nonzero;
reg  [29:0] shrink_limit;
wire [31:0] z_ones  = z ^ {32{z[31]}};
wire        shrunk  = !shrink_limit[29] && z_ones[31:29] == 3'd0
                    && (z_ones[28:0] < shrink_limit[28:0] || (!z[31] && z_ones[28:0] == shrink_limit[28:0]));
wire        clamped = ((z[31] ^ was_negative) && was_nonzero && z != 32'sd0) || shrunk;

always @(posedge clk) begin
    at      <= {at[14:1], pair};
    z_comes <= ask;
    if (ask) z_need <= 1'b0;
    if (pair) begin
        a_first  <= z_first;
        a_two    <= pair_two;
        a_clampa <= z_clamp && !z_first;
        z_there  <= 1'b0;
        if (!z_first) z_left <= (z_left == 8'd1) ? 8'd0 : z_left - 8'd2;
    end
    if (at[1]) begin
        a_clampb <= clamped;
        a_round  <= flat && z != 32'sh00010000;
    end
    if (at[5]) z_clamp <= clamped;
    if (at[7]) {b_first, b_two, b_clampa, b_clampb, b_round} <= {a_first, a_two, a_clampa, a_clampb, a_round};

    if (z_comes) begin
        z       <= persp ? row_q[31:0] : 32'sh00010000;
        z_left  <= flat ? 8'd0 : row_q[39:32];
        z_there <= 1'b1;
        z_first <= 1'b1;
    end else if ((pair && !flat) || go_on)
        z <= z + (step_z <<< 4);
    if (pair || go_on) begin
        was_negative <= z[31];
        was_nonzero  <= z != 32'sd0;
        shrink_limit <= (z[31] ? ~z[31:2] : z[31:2]) - {29'd0, !z[31] || z[1:0] != 2'd0};
    end
    if (at[4]) begin
        if (z_left != 8'd0) begin
            z_there <= 1'b1;
            z_first <= 1'b0;
        end else begin
            z_need  <= 1'b1;
            z_row   <= z_row + 5'd1;
        end
    end
    if (at[3] && a_first) s_z <= row_q[31:0];
    else if (at[10] || at[11]) s_z <= s_z + (step_s <<< 4);
    if (at[4] && a_first) t_z <= row_q[31:0];
    else if (at[10] || at[11]) t_z <= t_z + (step_t <<< 4);

    if (clear) begin
        at <= 15'd0; z_need <= 1'b1; z_comes <= 1'b0; z_there <= 1'b0; z_row <= 5'd0;
    end
end

// Reciprocal: table value scaled, then one Newton-Raphson step
reg  [31:0] magnitude, norm;
reg  [4:0]  zeros, zeros1;
wire [31:0] norm_top = norm << zeros;
assign      table_addr = norm_top[30:21];
wire [44:0] seed = {29'd0, table_data} << zeros1;
reg  signed [31:0] x, y, recip, two_minus;

// Two multipliers of 32 x 32 bits, two clocks
reg  signed [31:0] mul_a, mul_b, mul2_a, mul2_b;
(* multstyle = "dsp" *) reg signed [63:0] mul_p, mul2_p;
reg  signed [47:0] prod_s, prod_t;
reg  signed [31:0] end_s, end_t;    // the newest point

always @(posedge clk) begin
    magnitude <= z[31] ? -z : z;
    norm      <= magnitude;
    zeros     <= leading_zeros(magnitude);
    zeros1    <= zeros;
    two_minus <= 32'sh00020000 - $signed(mul_p[47:16]);

    if (at[1] || at[4]) x <= magnitude;
    if (at[4] || at[7]) y <= recip;
    if (at[3] || at[4])       recip <= seed[44:13];
    else if (at[9] || at[10]) recip <= $signed(mul_p[47:16]) + {31'd0, b_round};

    mul_a  <= (at[4] || at[5]) ? x : (at[7] || at[8]) ? y : (at[11] && flat) ? step_s : s_z;
    mul_b  <= (at[7] || at[8]) ? two_minus : recip;
    mul2_a <= (at[11] && flat) ? step_t : t_z;
    mul2_b <= recip;
    mul_p  <= mul_a * mul_b;
    mul2_p <= mul2_a * mul2_b;
    prod_s <= mul_p[47:0];
    prod_t <= mul2_p[47:0];
    if ((at[13] && !b_clampa) || (at[14] && !b_clampb)) begin
        end_s <= $signed(prod_s[47:16]) + {31'd0, prod_s[15]};
        end_t <= $signed(prod_t[47:16]) + {31'd0, prod_t[15]};
    end
end

// ---------------------------------------------------------------------------
// Queue of points
// ---------------------------------------------------------------------------
(* ramstyle = "MLAB, no_rw_check" *) reg [64:0] points [0:31];
reg  [4:0]  point_in, point_out;
reg  [4:0]  point_res;      // places taken or promised, at most 31: equal pointers mean empty
assign      points_free = point_res <= 5'd29;
wire        point_push  = at[14] || (at[15] && b_two);
wire [64:0] point       = points[point_out];
wire        point_first = point[64];
wire signed [31:0] point_t = point[63:32];
wire signed [31:0] point_s = point[31:0];
wire        point_pop;
always @(posedge clk)
    if (point_push) points[point_in] <= {at[14] && b_first, end_t, end_s};
always @(posedge clk) begin
    if (point_push) point_in  <= point_in + 5'd1;
    if (point_pop)  point_out <= point_out + 5'd1;
    point_res <= point_res + (pair ? (pair_two ? 5'd2 : 5'd1) : 5'd0) - {4'd0, point_pop};
    if (clear) begin
        point_in <= 5'd0; point_out <= 5'd0; point_res <= 5'd0;
    end
end

// ---------------------------------------------------------------------------
// Segments
// ---------------------------------------------------------------------------
// From the points in front, at and behind a segment follow the growth of the
// step (0 in a row's first segment) and the first step.
reg  signed [31:0] prev_s, prev_t;      // start of the newest segment
reg  signed [31:0] last_s, last_t;      // its end
reg  signed [31:0] diff_s, diff_t;
reg                curved;              // the row has a segment in front
reg                diff_there;          // the step follows in this clock
assign             seg_s = prev_s;
assign             seg_t = prev_t;
assign             point_pop = point_in != point_out && (point_first || (!seg_valid && !diff_there));

always @(posedge clk) begin
    diff_there <= 1'b0;
    if (seg_take) seg_valid <= 1'b0;
    if (point_pop) begin
        last_s <= point_s;
        last_t <= point_t;
        curved <= !point_first;
        if (!point_first) begin
            prev_s <= last_s;
            prev_t <= last_t;
            diff_s <= flat ? point_s : point_s - last_s;
            diff_t <= flat ? point_t : point_t - last_t;
            seg_scc <= (flat || !curved) ? 32'sd0 : (point_s - (last_s <<< 1) + prev_s) >>> 8;
            seg_tcc <= (flat || !curved) ? 32'sd0 : (point_t - (last_t <<< 1) + prev_t) >>> 8;
            diff_there <= 1'b1;
        end
    end
    if (diff_there) begin
        seg_sstep <= flat ? diff_s : (diff_s - ((seg_scc <<< 7) - (seg_scc <<< 3))) >>> 4;
        seg_tstep <= flat ? diff_t : (diff_t - ((seg_tcc <<< 7) - (seg_tcc <<< 3))) >>> 4;
        seg_valid <= 1'b1;
    end
    if (clear) begin
        diff_there <= 1'b0; seg_valid <= 1'b0;
    end
end

endmodule
`default_nettype wire
