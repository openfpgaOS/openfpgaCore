// SPDX-License-Identifier: Apache-2.0
// Opt-in os30 PLL (INCLUDE_OS30_SDRAM_FAST): CPU/GPU stay at 100 MHz
// (out2) while the SDRAM controller (out0) and SDRAM pin clock (out1) run
// at a PLL-related higher rate from the SAME VCO:
//   MHZ=133  133.333 MHz  (3:4, VCO 800 MHz)
//   MHZ=150  150.000 MHz  (2:3, VCO 600/1200 MHz)
//   MHZ=166  166.667 MHz  (3:5, VCO 1000 MHz)
// With INCLUDE_SDRAM_RATIO the CPU and GPU run at 95 MHz:
//   MHZ=142  142.500 MHz  (2:3)
// PHASE_PS is the out1 (pin clock) phase; only used when io_sdram forwards
// out1 (FAST_CLKOUT 0/1).  Empty module text unless the define is set, so
// every other build preprocesses to the same tokens.
`ifdef INCLUDE_OS30_SDRAM_FAST
`timescale 1ns/10ps
module mf_pllram_fast #(
    parameter MHZ = 133,
    parameter PHASE_PS = 0
) (
    input  wire refclk,
    input  wire rst,
    output wire outclk_0,
    output wire outclk_1,
    output wire outclk_2,
`ifdef SDRAM_FRAME_CLK
    output wire outclk_3,
`endif
    output wire locked
);
`ifndef SDRAM_FRAME_CLK
    wire unused_outclk3;
`endif
    wire unused_outclk4;

    // "<n> ps" as a Verilog string value (same bits as the literal).
    function [8*10-1:0] ps_string(input integer ps);
        integer v, div, started;
        begin
            ps_string = 0; v = ps; started = 0;
            for (div = 10000; div >= 1; div = div / 10) begin
                if (v / div != 0 || started != 0 || div == 1) begin
                    ps_string = (ps_string << 8) | (8'd48 + ((v / div) % 10));
                    started = 1;
                end
            end
            ps_string = (ps_string << 24) | " ps";
        end
    endfunction
    localparam [8*10-1:0] PHASE1 = ps_string(PHASE_PS);
`ifdef SDRAM_FRAME_CLK
    localparam FAST_FREQ = (MHZ == 166) ? "166.127500 MHz" : (MHZ == 160) ? "160.000000 MHz" : (MHZ == 158) ? "158.333333 MHz" : "152.000000 MHz";
    localparam FRAME_FREQ = (MHZ == 166) ? "23.732500 MHz" : (MHZ == 160) ? "20.000000 MHz" : (MHZ == 158) ? "31.666666 MHz" : "19.000000 MHz";
`else
    localparam FAST_FREQ = (MHZ == 166) ? "166.666666 MHz" :
                           (MHZ == 150) ? "150.000000 MHz" :
`ifdef INCLUDE_SDRAM_RATIO
                           (MHZ == 142) ? "142.500000 MHz" :
`endif
                                          "133.333333 MHz";
`endif

    altera_pll #(
        .fractional_vco_multiplier("true"),
        .reference_clock_frequency("74.25 MHz"),
        .operation_mode("normal"),
        .number_of_clocks(5),
        .output_clock_frequency0(FAST_FREQ),
        .phase_shift0("0 ps"),
        .duty_cycle0(50),
        .output_clock_frequency1(FAST_FREQ),
        .phase_shift1(PHASE1),
        .duty_cycle1(50),
`ifdef INCLUDE_SDRAM_RATIO
        .output_clock_frequency2((MHZ == 166) ? "94.930000 MHz" : (MHZ == 142 || MHZ == 152 || MHZ == 158) ? "95.000000 MHz" : "100.000000 MHz"),
`else
        .output_clock_frequency2("100.000000 MHz"),
`endif
        .phase_shift2("0 ps"),
        .duty_cycle2(50),
`ifdef SDRAM_FRAME_CLK
        .output_clock_frequency3(FRAME_FREQ),
`else
        .output_clock_frequency3("0 MHz"),
`endif
        .phase_shift3("0 ps"),
        .duty_cycle3(50),
        .output_clock_frequency4("0 MHz"),
        .phase_shift4("0 ps"),
        .duty_cycle4(50),
        .pll_type("General"),
        .pll_subtype("General")
    ) altera_pll_i (
        .rst    (rst),
        .outclk ({unused_outclk4, `ifdef SDRAM_FRAME_CLK outclk_3 `else unused_outclk3 `endif , outclk_2, outclk_1, outclk_0}),
        .locked (locked),
        .fboutclk (),
        .fbclk  (1'b0),
        .refclk (refclk)
    );
endmodule
`endif
