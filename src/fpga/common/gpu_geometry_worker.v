// Independent os30 geometry command processor. The input ring remains CPU
// owned; a private output ring lets transforms run ahead of rasterization.
// Output words are published after storage; the rasterizer can stall on an
// incomplete payload. This allows bounded buffering even for long commands.
// 0x50 binds the local matrix/viewport, 0x59 transforms packed positions,
// 0x56 projects clip positions. Both loads produce internal 0x5C cache writes.
// 0x5B rejects backfaces before raster setup using the same screen determinant.
// Arithmetic deliberately matches gpu_core's existing fixed-point pipeline.
`default_nettype none
module gpu_geometry_worker #(
    parameter ADDR_BITS = 12,
    parameter QUEUE_BITS = ADDR_BITS
) (
    input wire clk, reset_n, enable, soft_reset, ring_reset,
    input wire [ADDR_BITS-1:0] input_wrptr,
    output reg [ADDR_BITS-1:0] input_rdptr,
    output wire [ADDR_BITS-1:0] input_addr,
    input wire [31:0] input_data,
    input wire [ADDR_BITS-1:0] output_rdptr, output_addr,
    output reg [31:0] output_data,
    output reg [ADDR_BITS-1:0] output_wrptr,
    output wire busy
);
localparam HEADER=0, SPACE=1, COPY=2, LOAD=3, MAC_ADDR=4,
    MAC_LOAD=5, MAC_WAIT=6, MAC_ADD=7, ROW=8, DIV_INIT=9, DIV_RUN=10,
    RX_START=11, RX_WAIT=12, RX_CAPTURE=13, SX_START=14, SX_WAIT=15,
    SX_ADD=16, SX_CLAMP=17, RY_START=18, RY_WAIT=19, RY_CAPTURE=20,
    SY_START=21, SY_WAIT=22, SY_ADD=23, SY_CLAMP=24, EMIT=25, COMMIT=26,
    CULL_A=27, CULL_B=28, CULL_C=29, CULL_D=30, CULL_E=31, CULL_F=32,
    CULL_G=33, CULL_H=34, CULL_I=35, CULL_J=36, TRI_HEADER=37, TRI_WORD=38,
    DECODE=39
`ifdef INCLUDE_GEOM_CULL_PIPE
    , CULL_K=40
`endif
    ;
localparam PASS=0, OBJECT=1, RAW=2, CLIP=3, CULL=4
`ifdef INCLUDE_HLP_WIDE
    , WIDE=5 // Half-Life 0x5d: Q24.8 positions, >>22 matrix scale
`endif
`ifdef INCLUDE_GEOM_SHORT
    , SHORT=6 // 0x6a: two words, positions in 1/256 units and matrix scale as 0x5d
`endif
    ;
reg [5:0] state;
reg [2:0] mode;
reg [31:0] header;
reg [12:0] remaining, needed;
reg [5:0] index;
reg [ADDR_BITS-1:0] write_ptr;
(* ramstyle = "M10K" *) reg [31:0] queue [0:(1<<QUEUE_BITS)-1];
(* ramstyle = "M10K" *) reg signed [31:0] matrix [0:15];
reg signed [31:0] matrix_q;
reg [1:0] row, column;
reg signed [31:0] xc, yc, xs, ys, nearclip;
reg signed [31:0] vx, vy, vz, cx, cy, cw;
reg [4:0] slot;
reg [15:0] rgb;
reg [31:0] u, v, depth, zi;
reg signed [31:0] mul_a, mul_b, ratio;
(* multstyle = "dsp" *) reg signed [63:0] product;
`ifdef INCLUDE_HLP_WIDE
// Legacy positions use sum[47:16]; wide positions use sum[53:22].
// A 54-bit modular accumulator preserves both. Winding needs 35 bits.
reg signed [53:0] accumulator;
`else
// Matrix output keeps only sum[47:16]. A 48-bit modular accumulator is
// therefore exact even when the full sum needs more bits. Winding needs 35.
reg signed [47:0] accumulator;
`endif
// A signed 32x32 product shifted by 12 plus a 32-bit viewport shifted by 4
// fits in 52 bits; retain all of them before saturating the screen position.
reg signed [51:0] projected;
reg signed [15:0] sx, sy;
reg [38:0] quotient;
reg [31:0] divisor, remainder;
reg [5:0] iterations;
`ifdef INCLUDE_GEOM_PIPE
// Overlapped vertex arithmetic with unchanged results. The matrix takes one
// product per clock, twelve in all: the row with the depth first, so that the
// divider runs beside the other two. A row's fourth product is its offset
// times 2^16 (2^22 for wide positions), which needs no adder of its own.
//   mac    0  1  2  3 | 4  5  6  7 | 8  9 10 11 |12 13 14
//   mul_*  cw row     | cx row     | cy row     |          operands loaded
//   stored                    cw          cx          cy   accumulator read
// The projection has steps of its own, and the seven output words leave from
// its step 6 on, while the next vertex is being read: every register is sent
// before the next vertex can overwrite it.
//   step   0  1  2  3  4  5  6  7  8  9 10 11 12
//   mul_*  cx cy    xs ys                               operands loaded
//   word                     0  1  2  3  4  5  6
reg       mac_on;
reg [3:0] mac;
reg       projecting;
reg [2:0] step;
reg       sending;
reg [2:0] word;
`ifdef INCLUDE_HLP_WIDE
`ifdef INCLUDE_GEOM_SHORT
wire wide = mode == WIDE || mode == SHORT;
`else
wire wide = mode == WIDE;
`endif
wire [31:0] row_sum = wide ? accumulator[53:22] : accumulator[47:16];
`else
wire wide = 1'b0;
wire [31:0] row_sum = accumulator[47:16];
`endif
`ifdef INCLUDE_GEOM_SHORT
// Vertices without s and t, which gpu_core keeps from a 0x6b (s, t of the
// slots from 0 on, passed on as it is): for models whose texture coordinates
// never change and wait in a command list. The rest is as if sent as 0x5d.
// 0x6a: 1..32 vertices of two words for the slots from 0 on, {y, x} and
//       {rgb565, z} in signed 8.8.
// 0x6c: 1..32 times the first four words of an 0x5d vertex.
// They leave as 0x5c with four words: {rgb565, slot}, {sy, sx}, 1/z, depth.
wire vertex_mode = mode == RAW || mode == CLIP || wide;
reg bare, bare_out;   // of the command being read, of the vertex being sent
// Bit 31 of the object state's last word: depth times 256. A camera space 16
// times as large as the world's keeps a model near the eye accurate; its depth
// is then 16 times that of the world, as gl1's depth range asks for the weapon.
reg depth_256;
`else
wire vertex_mode = mode == RAW || mode == CLIP || wide;
`endif
wire [3:0] mac_next = mac_on ? mac + 1'b1 : 4'd0;
// The clamped divisor is at least 4096 or 65536 if one of its two sources is.
// Then the quotient begins with 12 or 16 zeros, and the remainder up to there
// is just the dividend's 1 and the 11 or 15 zeros behind it.
wire divisor_17 = (!cw[31] && cw[30:16] != 0) || (!nearclip[31] && nearclip[30:16] != 0);
wire divisor_13 = (!cw[31] && cw[15:12] != 0) || (!nearclip[31] && nearclip[15:12] != 0);
`endif
reg surface_valid;
reg [31:0] triangle, point0, point_q;
(* ramstyle = "M10K" *) reg [31:0] points [0:31];
reg [4:0] point_addr;
reg signed [16:0] dx1, dy1;
wire signed [16:0] dx2 = $signed({point_q[15],point_q[15:0]})
                             - $signed({point0[15],point0[15:0]});
wire signed [16:0] dy2 = $signed({point_q[31],point_q[31:16]})
                             - $signed({point0[31],point0[31:16]});
wire signed [34:0] determinant = $signed(accumulator[34:0]) - $signed(product[34:0]);
`ifdef INCLUDE_GEOM_PIPE
reg det_zero_q, det_neg_q;
`elsif INCLUDE_GEOM_CULL_PIPE
// Timing only, same output: the determinant's zero/sign tests are registered
// in CULL_J and the cull decision is taken in CULL_K, one cycle later, so the
// multiplier output no longer reaches the state register in one cycle.
reg det_zero_q, det_neg_q;
`endif
wire [32:0] trial = {remainder, quotient[38]};
wire subtract = trial >= {1'b0, divisor};
wire [38:0] next_quotient = {quotient[37:0], subtract};
wire [31:0] next_remainder = subtract ? trial[31:0]-divisor : trial[31:0];
wire input_empty = input_rdptr == input_wrptr;
wire [ADDR_BITS-1:0] used_words = write_ptr - output_rdptr;
`ifdef INCLUDE_HLP_WIDE
// Reservations keep used_words below the power-of-two queue size.
// Use its bitwise complement instead of a second subtraction.
wire [QUEUE_BITS-1:0] free_words = ~used_words[QUEUE_BITS-1:0];
`else
wire [ADDR_BITS:0] free_words = (1 << QUEUE_BITS)-1 - {1'b0,used_words};
`endif
wire take_input = enable && !input_empty
    && ((state == HEADER) || (state == LOAD)
        || (state == COPY && (mode != PASS || free_words != 0)));
// Look ahead on consumption so the synchronous RAM delivers the next word
// on the following cycle. Empty cycles continue refreshing the current head.
assign input_addr = input_rdptr + {{(ADDR_BITS-1){1'b0}},take_input};
`ifdef INCLUDE_GEOM_PIPE
assign busy = !input_empty || state != HEADER || sending;
`else
assign busy = !input_empty || state != HEADER;
`endif
// Explicit finite decode: Quartus implements even an 8-bit "% 5" here as
// a long subtract chain. These are the only valid 1..32 vertex payloads.
function valid_raw;
    input [12:0] count;
    begin
        case (count)
            5,10,15,20,25,30,35,40,45,50,55,60,65,70,75,80,
            85,90,95,100,105,110,115,120,125,130,135,140,145,150,155,160:
                valid_raw=1'b1;
            default: valid_raw=1'b0;
        endcase
    end
endfunction
`ifdef INCLUDE_HLP_WIDE
// 0x5d payloads: 1..32 six-word vertices.
function valid_wide;
    input [12:0] count;
    begin
        case (count)
            6,12,18,24,30,36,42,48,54,60,66,72,78,84,90,96,102,108,114,120,126,132,138,144,150,156,162,168,174,180,186,192: valid_wide=1'b1;
            default: valid_wide=1'b0;
        endcase
    end
endfunction
`endif
`ifdef INCLUDE_GEOM_SHORT
function valid_short;
    input [12:0] count;
    begin
        case (count)
            2,4,6,8,10,12,14,16,18,20,22,24,26,28,30,32,34,36,38,40,42,44,46,48,50,52,54,56,58,60,62,64: valid_short=1'b1;
            default: valid_short=1'b0;
        endcase
    end
endfunction
function valid_bare;
    input [12:0] count;
    begin
        case (count)
            4,8,12,16,20,24,28,32,36,40,44,48,52,56,60,64,68,72,76,80,84,88,92,96,100,104,108,112,116,120,124,128: valid_bare=1'b1;
            default: valid_bare=1'b0;
        endcase
    end
endfunction
`endif
function signed [15:0] sat16;
    input signed [63:0] value;
    begin
        sat16 = value < -64'sd32768 ? -16'sd32768
              : value > 64'sd32767 ? 16'sd32767 : value[15:0];
    end
endfunction

reg emit;
reg [31:0] emit_data;
always @(*) begin
    emit = 1'b0;
    emit_data = 32'd0;
`ifdef INCLUDE_DATA_NO_RESET
    // emit_data is stored only under emit, so the queue-space and input tests
    // gate the write enable alone, not the 32 data bits.
    case (state)
        COPY: emit_data = input_data;
        EMIT: case (index)
            0: emit_data = 32'h5c000006;
            1: emit_data = {rgb, 11'd0, slot};
            2: emit_data = {sy, sx};
            3: emit_data = zi;
            4: emit_data = u;
            5: emit_data = v;
            default: emit_data = depth;
        endcase
        TRI_HEADER: emit_data = 32'h54000001;
        TRI_WORD: emit_data = triangle;
        default: emit_data = header;
    endcase
    if (enable) case (state)
        SPACE: emit = (free_words >= needed) && mode == PASS;
        COPY: emit = !input_empty && mode == PASS && free_words != 0;
        EMIT, TRI_HEADER, TRI_WORD: emit = 1'b1;
        default: ;
    endcase
`else
    if (enable) case (state)
        SPACE: if (free_words >= needed && mode == PASS) begin
            emit = 1'b1; emit_data = header;
        end
        COPY: if (!input_empty && mode == PASS && free_words != 0) begin
            emit = 1'b1; emit_data = input_data;
        end
        EMIT: begin
            emit = 1'b1;
            case (index)
                0: emit_data = 32'h5c000006;
                1: emit_data = {rgb, 11'd0, slot};
                2: emit_data = {sy, sx};
                3: emit_data = zi;
                4: emit_data = u;
                5: emit_data = v;
                6: emit_data = depth;
                default: emit_data = 0;
            endcase
        end
        TRI_HEADER: begin emit=1'b1; emit_data=32'h54000001; end
        TRI_WORD: begin emit=1'b1; emit_data=triangle; end
        default: ;
    endcase
`endif
`ifdef INCLUDE_GEOM_PIPE
    // Space was reserved before the vertex was read. SPACE waits for the last
    // word before it lets anything else into the queue.
    if (sending) begin
        emit = enable;
        case (word)
`ifdef INCLUDE_GEOM_SHORT
            0: emit_data = bare_out ? 32'h5c000004 : 32'h5c000006;
`else
            0: emit_data = 32'h5c000006;
`endif
            1: emit_data = {rgb, 11'd0, slot};
            2: emit_data = {sy, sx};
            3: emit_data = zi;
            4: emit_data = u;
            5: emit_data = v;
            default: emit_data = depth;
        endcase
    end
`endif
end
always @(posedge clk) begin
    output_data <= queue[output_addr[QUEUE_BITS-1:0]];
    if (emit && reset_n && !soft_reset && !ring_reset)
        queue[write_ptr[QUEUE_BITS-1:0]] <= emit_data;
`ifdef INCLUDE_GEOM_PIPE
    matrix_q <= matrix[{mac_next[3:2] == 0, mac_next[3], mac_next[1:0]}];
`else
    matrix_q <= matrix[{row,column}];
`endif
    point_q <= points[point_addr];
`ifdef INCLUDE_GEOM_PIPE
    if (enable && sending && word == 2 && surface_valid)
`else
    if (emit && state == EMIT && index == 2 && surface_valid)
`endif
        points[slot] <= {sy,sx};
    if (take_input && state == COPY && mode == OBJECT && index < 12)
        matrix[index[3:0]] <= input_data;
    product <= mul_a * mul_b;
end
always @(posedge clk) begin
`ifdef INCLUDE_DATA_NO_RESET
    if (enable) begin
`else
    if (!reset_n || soft_reset || ring_reset) begin
        input_rdptr <= (reset_n && soft_reset && !ring_reset) ? input_wrptr : 0;
        write_ptr <= 0; output_wrptr <= 0; state <= HEADER;
        mode <= PASS; index <= 0; remaining <= 0; needed <= 0;
`ifdef INCLUDE_GEOM_PIPE
        mac_on <= 1'b0; mac <= 0; projecting <= 1'b0; sending <= 1'b0;
`endif
`ifdef INCLUDE_GEOM_SHORT
        if (!reset_n) depth_256 <= 1'b0;
`endif
        if (!reset_n || soft_reset) surface_valid <= 0;
        // A viewport must normally be bound before any vertex is submitted.
        if (!reset_n) begin xc <= 0; yc <= 0; xs <= 0; ys <= 0; nearclip <= 0; end
    end else if (enable) begin
`endif
        if (take_input) input_rdptr <= input_rdptr + 1'b1;
        if (emit) begin write_ptr <= write_ptr + 1'b1; output_wrptr <= write_ptr + 1'b1; end
        case (state)
            HEADER: if (!input_empty) begin
                header <= input_data;
                remaining <= input_data[12:0]; index <= 0; state <= DECODE;
            end
            DECODE: begin
                state <= SPACE;
                mode <= PASS; needed <= 1;
`ifdef INCLUDE_GEOM_SHORT
                bare <= header[29];   // 0x6a, 0x6c; not 0x59, 0x5d, 0x56
`endif
                if (header[31:24] == 8'h4a && (header[12:0] == 16 || header[12:0] == 17))
                    surface_valid <= 1'b1;
                if ((header[31:24] == 8'h48 && header[12:0] >= 11)
                    || (header[31:24] == 8'h4c && header[12:0] >= 9 && header[12:0] <= 24)
                    || (header[31:24] == 8'h49 && header[12:0] == 36))
                    surface_valid <= 1'b0;
                if (header[31:24] == 8'h50 && header[12:0] == 26) begin
                    mode <= OBJECT; needed <= 0;
                end else if (header[31:24] == 8'h59 && valid_raw(header[12:0])) begin
                    mode <= RAW;
                    // Publish each completed vertex separately. This permits
                    // 32-vertex batches without reserving an expanded batch
                    // in the output ring or waiting for all vertices to finish.
`ifdef INCLUDE_GEOM_PIPE
                    needed <= 14;   // and what is still to leave of the vertex before
`else
                    needed <= 7;
`endif
`ifdef INCLUDE_HLP_WIDE
                end else if (header[31:24] == 8'h5d && valid_wide(header[12:0])) begin
`ifdef INCLUDE_GEOM_PIPE
                    mode <= WIDE; needed <= 14;   // and what is still to leave of the vertex before
`else
                    mode <= WIDE; needed <= 7;
`endif
`endif
`ifdef INCLUDE_GEOM_SHORT
                end else if (header[31:24] == 8'h6a && valid_short(header[12:0])) begin
                    mode <= SHORT; needed <= 14; slot <= 5'd31;   // the first vertex adds one
                end else if (header[31:24] == 8'h6c && valid_bare(header[12:0])) begin
                    mode <= WIDE; needed <= 14;
`endif
                end else if (header[31:24] == 8'h56 && header[12:0] == 8) begin
`ifdef INCLUDE_GEOM_PIPE
                    mode <= CLIP; needed <= 14;   // and what is still to leave of the vertex before
`else
                    mode <= CLIP; needed <= 7;
`endif
`ifdef INCLUDE_GEOM_SHORT
                end else if (header[31:24] == 8'h5b && header[12:7] == 0 && header[6:0] != 0) begin   // 1..127 triangles
`else
                end else if (header[31:24] == 8'h5b && header[12:0] == 1) begin
`endif
                    mode <= CULL; needed <= 2;
                end
            end
`ifdef INCLUDE_GEOM_PIPE
            // A vertex may follow while the words of the one before still leave.
            SPACE: if (free_words >= needed && (!sending || vertex_mode))
`else
            SPACE: if (free_words >= needed)
`endif
`ifdef INCLUDE_GEOM_PIPE
                state <= remaining == 0 ? HEADER
`else
                state <= remaining == 0 ? COMMIT
`endif
                       : (mode == RAW ||
`ifdef INCLUDE_HLP_WIDE
                         mode == WIDE ||
`endif
`ifdef INCLUDE_GEOM_SHORT
                         mode == SHORT ||
`endif
                         mode == CLIP || mode == CULL) ? LOAD : COPY;
            COPY: if (take_input) begin
                if (mode == OBJECT) case (index)
                    20: xc <= input_data;
                    21: yc <= input_data;
                    22: xs <= input_data;
                    23: ys <= input_data;
                    24: nearclip <= input_data;
`ifdef INCLUDE_GEOM_SHORT
                    25: depth_256 <= input_data[31];
`endif
                    default: ;
                endcase
                remaining <= remaining - 1'b1; index <= index + 1'b1;
`ifdef INCLUDE_GEOM_PIPE
                if (remaining == 1) state <= HEADER;
`else
                if (remaining == 1) state <= COMMIT;
`endif
            end
            LOAD: if (!input_empty) begin
                remaining <= remaining - 1'b1; index <= index + 1'b1;
                if (mode == CULL) begin
                    triangle <= input_data; point_addr <= input_data[4:0];
`ifdef INCLUDE_GEOM_SHORT
                    state <= (!surface_valid || input_data[16:15] == 3) ? (remaining == 1 ? HEADER : SPACE)
`elsif INCLUDE_GEOM_PIPE
                    state <= (!surface_valid || input_data[16:15] == 3) ? HEADER
`else
                    state <= (!surface_valid || input_data[16:15] == 3) ? COMMIT
`endif
                           : input_data[16:15] == 0 ? TRI_HEADER : CULL_A;
`ifdef INCLUDE_HLP_WIDE
                end else if (mode == WIDE) begin
                    // slot|RGB565<<16, signed X/Y/Z (1/256 unit), Q16.16 S, T.
                    case (index)
                        0: begin slot <= input_data[4:0]; rgb <= input_data[31:16]; end
                        1: vx <= input_data;
                        2: vy <= input_data;
`ifdef INCLUDE_GEOM_SHORT
                        3: begin vz <= input_data; mac_on <= 1'b1; if (bare) state <= MAC_ADDR; end
`elsif INCLUDE_GEOM_PIPE
                        3: begin vz <= input_data; mac_on <= 1'b1; end
`else
                        3: vz <= input_data;
`endif
                        4: u <= input_data;
`ifdef INCLUDE_GEOM_PIPE
                        5: begin v <= input_data; state <= MAC_ADDR; end
`else
                        5: begin v <= input_data; row <= 0; column <= 0; state <= MAC_ADDR; end
`endif
                        default: ;
                    endcase
`endif
`ifdef INCLUDE_GEOM_SHORT
                end else if (mode == SHORT) begin
                    case (index)
                        0: begin vx <= {{16{input_data[15]}},input_data[15:0]};
                                 vy <= {{16{input_data[31]}},input_data[31:16]};
                                 slot <= slot + 1'b1; end
                        1: begin vz <= {{16{input_data[15]}},input_data[15:0]};
                                 mac_on <= 1'b1; state <= MAC_ADDR;
                                 rgb <= input_data[31:16]; end
                        default: ;
                    endcase
`endif
                end else if (mode == RAW) begin
                    case (index)
                        0: slot <= input_data[4:0];
                        1: begin vx <= {{16{input_data[15]}},input_data[15:0]};
                                 vy <= {{16{input_data[31]}},input_data[31:16]}; end
                        2: begin vz <= {{16{input_data[15]}},input_data[15:0]};
`ifdef INCLUDE_GEOM_PIPE
                                 mac_on <= 1'b1;
`endif
                                 rgb <= input_data[31:16]; end
                        3: u <= input_data;
`ifdef INCLUDE_GEOM_PIPE
                        4: begin v <= input_data; state <= MAC_ADDR; end
`else
                        4: begin v <= input_data; row <= 0; column <= 0; state <= MAC_ADDR; end
`endif
                        default: ;
                    endcase
                end else begin
                    case (index)
                        0: slot <= input_data[4:0];
                        1: cx <= input_data;
                        2: cy <= input_data;
                        3: cw <= input_data;
                        4: u <= input_data;
                        5: v <= input_data;
                        6: rgb <= input_data[15:0];
                        7: begin depth <= input_data; state <= DIV_INIT; end
                        default: ;
                    endcase
                end
            end
`ifdef INCLUDE_GEOM_PIPE
            MAC_ADDR: if (!mac_on || mac[3] || mac[2:1] == 2'd3) state <= DIV_INIT;   // cw is there or being stored
`else
            MAC_ADDR: state <= MAC_LOAD;
            MAC_LOAD: begin
                if (column == 3) state <= ROW;
                else begin
                    mul_a <= matrix_q;
                    mul_b <= column == 0 ? vx : column == 1 ? vy : vz;
                    state <= MAC_WAIT;
                end
            end
            MAC_WAIT: state <= MAC_ADD;
            MAC_ADD: begin
                accumulator <= column == 0 ? product : accumulator + product;
                column <= column + 1'b1; state <= MAC_ADDR;
            end
            ROW: begin
                case (row)
                    0: 
`ifdef INCLUDE_HLP_WIDE
cx <= (mode == WIDE ? (accumulator >>> 22) : (accumulator >>> 16)) + matrix_q;
`else
cx <= (accumulator >>> 16) + matrix_q;
`endif

                    1: 
`ifdef INCLUDE_HLP_WIDE
cy <= (mode == WIDE ? (accumulator >>> 22) : (accumulator >>> 16)) + matrix_q;
`else
cy <= (accumulator >>> 16) + matrix_q;
`endif

                    2: 
`ifdef INCLUDE_HLP_WIDE
cw <= (mode == WIDE ? (accumulator >>> 22) : (accumulator >>> 16)) + matrix_q;
`else
cw <= (accumulator >>> 16) + matrix_q;
`endif

                    default: ;
                endcase
                row <= row+1'b1; column <= 0;
                state <= row == 2 ? DIV_INIT : MAC_ADDR;
            end
`endif
            DIV_INIT: begin
                divisor <= cw < nearclip ? nearclip : cw;
`ifdef INCLUDE_GEOM_PIPE
                remainder <= divisor_17 ? 32'h8000 : divisor_13 ? 32'h800 : 0;
                quotient <= (divisor_17 || divisor_13) ? 39'd0 : 39'h4000000000;
                iterations <= mode == CLIP ? (divisor_17 ? 17 : divisor_13 ? 21 : 33)
                                           : (divisor_17 ? 23 : divisor_13 ? 27 : 39);
                index <= 0; state <= DIV_RUN;
`else
                remainder <= 0; quotient <= 39'h4000000000;
                iterations <= 
`ifdef INCLUDE_HLP_WIDE
(mode == RAW || mode == WIDE) ?
`else
mode == RAW ?
`endif
 39 : 33; state <= DIV_RUN;
`endif
            end
            DIV_RUN: begin
                quotient <= next_quotient; remainder <= next_remainder;
                iterations <= iterations - 1'b1;
                if (iterations == 1) begin
`ifdef INCLUDE_GEOM_SHORT
                    zi <= mode != CLIP ? {6'd0,next_quotient[31:6]} : next_quotient[31:0];
                    if (mode != CLIP) depth <= next_quotient[31:0];
`else
                    zi <= 
`ifdef INCLUDE_HLP_WIDE
(mode == RAW || mode == WIDE) ?
`else
mode == RAW ?
`endif
 {6'd0,next_quotient[31:6]} : next_quotient[31:0];
                    
`ifdef INCLUDE_HLP_WIDE
if (mode == RAW || mode == WIDE) depth
`else
if (mode == RAW) depth
`endif
 <= next_quotient[31:0];
`endif
                    state <= RX_START;
`ifdef INCLUDE_GEOM_PIPE
                    projecting <= 1'b1; step <= 0;
`endif
                end
            end
`ifdef INCLUDE_GEOM_PIPE
            // Step 8 stores the position under its slot for the winding test:
            // the next vertex may bring another slot at the end of that clock.
            RX_START: if (step == 6 && remaining != 0) state <= SPACE;
                      else if (step == 7) state <= HEADER;
`else
            RX_START: begin mul_a <= cx; 
`ifdef INCLUDE_HLP_WIDE
mul_b <= mode == WIDE ? depth : zi;
`else
mul_b <= zi;
`endif
 state <= RX_WAIT; end
            RX_WAIT: state <= RX_CAPTURE;
            RX_CAPTURE: begin 
`ifdef INCLUDE_HLP_WIDE
ratio <= mode == WIDE ? product[53:22] : product[47:16];
`else
ratio <= product[47:16];
`endif
 state <= SX_START; end
            SX_START: begin mul_a <= xs; mul_b <= ratio; state <= SX_WAIT; end
            SX_WAIT: state <= SX_ADD;
            SX_ADD: begin projected <= ($signed({{32{xc[31]}},xc}) <<< 4)
                                    + (product >>> 12); state <= SX_CLAMP; end
            SX_CLAMP: begin sx <= sat16(projected); state <= RY_START; end
            RY_START: begin mul_a <= cy; 
`ifdef INCLUDE_HLP_WIDE
mul_b <= mode == WIDE ? depth : zi;
`else
mul_b <= zi;
`endif
 state <= RY_WAIT; end
            RY_WAIT: state <= RY_CAPTURE;
            RY_CAPTURE: begin 
`ifdef INCLUDE_HLP_WIDE
ratio <= mode == WIDE ? product[53:22] : product[47:16];
`else
ratio <= product[47:16];
`endif
 state <= SY_START; end
            SY_START: begin mul_a <= ys; mul_b <= ratio; state <= SY_WAIT; end
            SY_WAIT: state <= SY_ADD;
            SY_ADD: begin projected <= $signed({{32{yc[31]}},yc})
                                    - (product >>> 16); state <= SY_CLAMP; end
            SY_CLAMP: begin sy <= sat16(projected); index <= 0; state <= EMIT; end
            EMIT: begin
                index <= index + 1'b1;
                if (index == 6) begin
                    index <= 0;
                    state <= COMMIT;
                end
            end
`endif
`ifdef INCLUDE_GEOM_PIPE
            CULL_A: begin point_addr <= triangle[9:5]; state <= CULL_B; end
            CULL_B: begin point0 <= point_q; point_addr <= triangle[14:10]; state <= CULL_C; end
            CULL_C: begin dx1 <= dx2; dy1 <= dy2; state <= CULL_D; end
            CULL_D: begin mul_a <= dx1; mul_b <= dy2; vx <= dx2; state <= CULL_E; end
            CULL_E: begin mul_a <= vx; mul_b <= dy1; state <= CULL_F; end
            CULL_F: begin accumulator <= product; state <= CULL_G; end
            CULL_G: begin
                det_zero_q <= determinant == 0; det_neg_q <= determinant[34];
                state <= CULL_H;
            end
            CULL_H: state <= (det_zero_q
                            || (triangle[15] && det_neg_q)
                            || (triangle[16] && !det_neg_q)) ?
`ifdef INCLUDE_GEOM_SHORT
                             (remaining != 0 ? SPACE : HEADER) : TRI_HEADER;
`else
                             HEADER : TRI_HEADER;
`endif
`else
            CULL_A: state <= CULL_B;
            CULL_B: begin point0 <= point_q; point_addr <= triangle[9:5]; state <= CULL_C; end
            CULL_C: state <= CULL_D;
            CULL_D: begin dx1 <= dx2; dy1 <= dy2; point_addr <= triangle[14:10]; state <= CULL_E; end
            CULL_E: state <= CULL_F;
            CULL_F: begin mul_a <= dx1; mul_b <= dy2; vx <= dx2; state <= CULL_G; end
            CULL_G: state <= CULL_H;
            CULL_H: begin accumulator <= product; mul_a <= vx; mul_b <= dy1; state <= CULL_I; end
            CULL_I: state <= CULL_J;
`ifdef INCLUDE_GEOM_CULL_PIPE
            CULL_J: begin
                det_zero_q <= determinant == 0; det_neg_q <= determinant[34];
                state <= CULL_K;
            end
            CULL_K: state <= (det_zero_q
                            || (triangle[15] && det_neg_q)
                            || (triangle[16] && !det_neg_q)) ? COMMIT : TRI_HEADER;
`else
            CULL_J: state <= (determinant == 0
                            || (triangle[15] && determinant[34])
                            || (triangle[16] && !determinant[34])) ? COMMIT : TRI_HEADER;
`endif
`endif
            TRI_HEADER: state <= TRI_WORD;
`ifdef INCLUDE_GEOM_SHORT
            TRI_WORD: state <= remaining != 0 ? SPACE : HEADER;
`elsif INCLUDE_GEOM_PIPE
            TRI_WORD: state <= HEADER;
`else
            TRI_WORD: state <= COMMIT;
`endif
            COMMIT: begin
                output_wrptr <= write_ptr;
                
`ifdef INCLUDE_HLP_WIDE
state <= (mode == RAW || mode == WIDE) && remaining != 0 ? SPACE : HEADER;
`else
state <= mode == RAW && remaining != 0 ? SPACE : HEADER;
`endif

            end
            default: state <= HEADER;
        endcase
`ifdef INCLUDE_GEOM_PIPE
        mac <= mac == 14 ? 4'd0 : mac_next;
        if (mac == 14) mac_on <= 1'b0;
        if (mac_on) begin
            mul_a <= matrix_q;
            mul_b <= mac[1:0] == 0 ? vx : mac[1:0] == 1 ? vy : mac[1:0] == 2 ? vz
                   : wide ? 32'h400000 : 32'h10000;
            accumulator <= (mac[1:0] == 2 ? 54'sd0 : accumulator) + product;
            if (mac == 6)  cw <= row_sum;
            if (mac == 10) cx <= row_sum;
            if (mac == 14) cy <= row_sum;
        end
        if (projecting) begin   // both coordinates, one clock apart
            step  <= step + 1'b1;
            mul_a <= step == 0 ? cx : step == 1 ? cy : step == 3 ? xs : ys;
            mul_b <= step[2:1] != 0 ? ratio : wide ? depth : zi;
            ratio <= wide ? product[53:22] : product[47:16];
            projected <= step == 5 ? ($signed({{32{xc[31]}},xc}) <<< 4) + (product >>> 12)
                                   : $signed({{32{yc[31]}},yc}) - (product >>> 16);
            if (step == 5) begin sending <= 1'b1; word <= 0; end   // word 2 leaves after step 7
`ifdef INCLUDE_GEOM_SHORT
            if (step == 5) bare_out <= bare;
`endif
`ifdef INCLUDE_GEOM_SHORT
            // Steps 0 and 1 have used the depth for the projection.
            if (step == 2 && depth_256 && mode != CLIP)
                depth <= {1'b0, depth[22:0] | {23{depth[31:23] != 0}}, 8'd0};
`endif
            if (step == 6) sx <= sat16(projected);
            if (step == 7) begin sy <= sat16(projected); projecting <= 1'b0; end
        end
        if (sending) begin
`ifdef INCLUDE_GEOM_SHORT
            word <= word == 3 && bare_out ? 3'd6 : word + 1'b1;
`else
            word <= word + 1'b1;
`endif
            if (word == 6) sending <= 1'b0;
        end
`endif
    end
`ifdef INCLUDE_DATA_NO_RESET
    // Reset last: control registers only.  mode, index, remaining and needed are
    // set by HEADER/DECODE before any use.
    if (!reset_n || soft_reset || ring_reset) begin
        input_rdptr <= (reset_n && soft_reset && !ring_reset) ? input_wrptr : 0;
        write_ptr <= 0; output_wrptr <= 0; state <= HEADER;
`ifdef INCLUDE_GEOM_PIPE
        mac_on <= 1'b0; mac <= 0; projecting <= 1'b0; sending <= 1'b0;
`endif
        surface_valid <= (!reset_n || soft_reset) ? 1'b0 : surface_valid;
        if (!reset_n) begin xc <= 0; yc <= 0; xs <= 0; ys <= 0; nearclip <= 0; end
`ifdef INCLUDE_GEOM_SHORT
        if (!reset_n) depth_256 <= 1'b0;
`endif
    end
`endif
end
endmodule
`default_nettype wire
