`timescale 1ns/10ps

// 95 MHz variant of mf_pllram_133 for reduced-clock CPU/RAM variants
// (INCLUDE_CLK95).  Same ports and instance role; only the output
// frequencies and the SDRAM chip-clock phase change.  Phase shifts keep
// the DEGREE relationship of the 100 MHz tuning (fractional VCO 950 MHz,
// phase step 1/(8 x 950 MHz) = 131.6 ps):
//   outclk_1: 216.0 deg = 6000 ps @ 100 MHz -> 6316 ps @ 95 MHz (48 steps)
//   outclk_2: 198.0 deg = 5500 ps @ 100 MHz -> 5789 ps @ 95 MHz (unconnected
//             since the v2 memory arch; scaled for consistency only)
// The SDRAM refresh divider is rescaled under INCLUDE_CLK95 in core_top:
// 700 x 10.526 ns = 7.37 us < tREFI 7.8125 us (736 would leave 0.8%).

module mf_pllram_95(
    input  wire refclk,
    input  wire rst,
    output wire outclk_0,
    output wire outclk_1,
    output wire outclk_2,
    output wire locked
);

    wire unused_outclk3;
    wire unused_outclk4;

    altera_pll #(
        .fractional_vco_multiplier("true"),
        .reference_clock_frequency("74.25 MHz"),
        .operation_mode("normal"),
        .number_of_clocks(5),
        .output_clock_frequency0("95.000000 MHz"),
        .phase_shift0("0 ps"),
        .duty_cycle0(50),
        .output_clock_frequency1("95.000000 MHz"),
        .phase_shift1("6316 ps"),  // 216.0 deg, as the 100/96/90 MHz wrappers
        .duty_cycle1(50),
        .output_clock_frequency2("95.000000 MHz"),
        .phase_shift2("5789 ps"),
        .duty_cycle2(50),
        .output_clock_frequency3("0 MHz"),
        .phase_shift3("0 ps"),
        .duty_cycle3(50),
        .output_clock_frequency4("0 MHz"),
        .phase_shift4("0 ps"),
        .duty_cycle4(50),
        .pll_type("General"),
        .pll_subtype("General")
    ) altera_pll_i (
        .rst    (rst),
        .outclk ({unused_outclk4, unused_outclk3, outclk_2, outclk_1, outclk_0}),
        .locked (locked),
        .fboutclk (),
        .fbclk  (1'b0),
        .refclk (refclk)
    );

endmodule
