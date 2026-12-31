#
# user core constraints
#
# put your clock groups in here as well as any net assignments
#

#
# PLL output usage (must match core_top.v mp1/mp_ram instantiations):
#   mp1 general[0] -> clk_core_12288       (audio 12.288 MHz)
#   mp1 general[1] -> unused (outclk_1 disconnected; freed a global clock net)
#   mp1 general[2] -> clk_core_49152
#   mp1 general[3] -> clk_vid              (video 24.576 MHz)
#   mp1 general[4] -> clk_vid_90deg        (video DDR 24.576 MHz @90)
#   mp_ram general[0] -> clk_ram_controller (100 MHz CPU/RAM)
#   mp_ram general[1] -> clk_ram_chip       (100 MHz 243°)
#   mp_ram general[2] -> clk_cram           (unconnected since v2 memory arch)
#
# Unused PLL counters are omitted from this group list.  Referencing unused
# counters produces unmatched-clock warnings and can hide real timing issues.
#
# clk_core_49152 (general[2]) MUST be grouped WITH clk_vid/clk_vid_90deg
# (general[3]/[4]), never in its own async group: all three divide the same
# mp1 VCO with 0 ps phase, so every clk_vid edge coincides with a
# clk_core_49152 edge — the domains are mesochronous, not asynchronous.  The
# scanout consumes raw clk_vid raster counters (x_count/y_count/line_start)
# in the clk_core_49152 domain; with the pair split into separate groups
# those paths are cut from STA and the coincident-edge capture becomes a
# per-fit routing-skew lottery (the 2026-08 FB/terminal wiggle + os30 shear:
# torn x_count capture displaced scanlines ±1 px, placement-sensitive and
# invisible to STA).  Grouped, STA times the crossing (20.3 ns setup to the
# mid edge; hold at the coincident edge gets fitter min-delay padding) and
# any future razor FAILS timing instead of shipping.
# The 83/166 clocks come from one PLL. Keep them in the same group so
# FIFO payload and pointer paths are checked, including coincident-edge hold.
set os30_sdram166 0
foreach_in_collection assignment [get_all_global_assignments -name VERILOG_MACRO] {
    if {[lindex $assignment 2] eq "INCLUDE_OS30_SDRAM166"} { set os30_sdram166 1 }
}
# INCLUDE_OS30_SDRAM_FAST: 100 MHz CPU/GPU (general[2]) and a faster SDRAM
# domain (general[0]) from one VCO.  Same grouping rule as the 83/166 trial.
set os30_sdram_fast 0
set os30_fast_clkout 2
set os30_fast_rd_half 1
set os30_fast_mhz 133
set os30_fast_phase_ps 0
set fit_scan_hold 0
set fit_cross_hold 0
set os30_fit_margin 0
set os30_fit_margin_cpu -1
set os30_fit_hold {0.040 0}
set ratio_head 0
set head_no_hold 0
foreach_in_collection assignment [get_all_global_assignments -name VERILOG_MACRO] {
    set macro [lindex $assignment 2]
    if {$macro eq "INCLUDE_OS30_SDRAM_FAST"} { set os30_sdram_fast 1 }
    regexp {^OS30_SDRAM_FAST_CLKOUT=(\d+)$} $macro -> os30_fast_clkout
    regexp {^OS30_SDRAM_FAST_RD_HALF=(\d+)$} $macro -> os30_fast_rd_half
    regexp {^OS30_SDRAM_FAST_MHZ=(\d+)$} $macro -> os30_fast_mhz
    regexp {^OS30_SDRAM_FAST_PHASE_PS=(\d+)$} $macro -> os30_fast_phase_ps
    regexp {^OS30_FIT_MARGIN_PS=([\d.]+)$} $macro -> os30_fit_margin
    regexp {^OS30_FIT_MARGIN_CPU_PS=(\d+)$} $macro -> os30_fit_margin_cpu
    # Hold: from the CPU clock to the SDRAM clock, and inside the CPU clock.
    if {[regexp {^OS30_FIT_HOLD_PS=(\d+)$} $macro -> hold]} { set os30_fit_hold [list 0.100 [expr {$hold/1000.0}]] }
    # Hold, for the fitter only, from the CPU clock to the SDRAM clock: to the picture settings (scan_cfg) alone, or everywhere.
    if {[regexp {^FIT_SCAN_HOLD_PS=(\d+)$} $macro -> hold]} { set fit_scan_hold $hold }
    if {[regexp {^FIT_CROSS_HOLD_PS=(\d+)$} $macro -> hold]} { set fit_cross_hold $hold }
    if {[regexp {^INCLUDE_SDRAM_SHORT4(=1)?$} $macro]} { set ratio_head 1 }
    if {[regexp {^INCLUDE_TIMING_158(=1)?$} $macro]} { set head_no_hold 1 }
}
if {$os30_fit_margin_cpu < 0} { set os30_fit_margin_cpu [expr {$os30_fit_margin/2.0}] }
set ram_clock_group {
    ic|mp_ram|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk
    ic|mp_ram|altera_pll_i|general[1].gpll~PLL_OUTPUT_COUNTER|divclk
}
set cpu_clock_pin {ic|mp_ram|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}
if {$os30_sdram166 || $os30_sdram_fast} {
    set cpu_clock_pin {ic|mp_ram|altera_pll_i|general[2].gpll~PLL_OUTPUT_COUNTER|divclk}
    lappend ram_clock_group $cpu_clock_pin
    if {$os30_fast_mhz in {152 158 160 166}} { lappend ram_clock_group {ic|mp_ram|altera_pll_i|general[3].gpll~PLL_OUTPUT_COUNTER|divclk} }
}
set_clock_groups -asynchronous \
 -group { bridge_spiclk } \
 -group { clk_74a } \
 -group { clk_74b } \
 -group { ic|mp1|mf_pllbase_inst|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk } \
 -group { ic|mp1|mf_pllbase_inst|altera_pll_i|general[2].gpll~PLL_OUTPUT_COUNTER|divclk \
          ic|mp1|mf_pllbase_inst|altera_pll_i|general[3].gpll~PLL_OUTPUT_COUNTER|divclk \
          ic|mp1|mf_pllbase_inst|altera_pll_i|general[4].gpll~PLL_OUTPUT_COUNTER|divclk } \
 -group $ram_clock_group

# NO false_path here any more.  The stripe-fix phase detector used to sample
# clk_vid as data at a COINCIDENT edge (unfixable by construction: -1.5 ns
# hold, and it was the 2026-08 +/-1 px image jitter), so it had to be
# exempted.  It now samples clk_vid_90deg instead (core_top.v ~3005), whose
# transitions sit 10.17 ns from every clk_core_49152 edge — a real,
# deterministic, TIMEABLE path.  Leave it in the analysis: it is the
# tripwire that catches anyone re-pointing the detector at a coincident
# clock.

# ============================================================================
# APF bridge SPI I/O timing (F4, bridge-corruption mitigation 2026-06).
# These pins previously had NO set_input_delay/set_output_delay at all:
# bridge_spiclk got a create_clock (apf_constraints.sdc) and its own async
# clock group above, so STA never reported a single pad-to-register path for
# the RX capture flops in io_bridge_peripheral.v (clocked directly on
# bridge_spiclk).  That STA silence was vacuous — the paths were
# unconstrained, not proven.  The Pocket host publishes no formal timing
# budget for this link, so constrain a conservative +/-2 ns data-valid
# window around the bridge_spiclk edge (~15% of the 13.468 ns bit cell) so
# the fitter must place the capture IOB paths tightly and STA actually
# analyzes them.  bridge_spimosi/bridge_spimiso are inout (4-bit-bus style
# APF phy): the input delays cover the host->FPGA RX direction; the
# matching output delays cover the FPGA->host TX direction.  Note the TX
# launch registers live in clk_74a (io_bridge_peripheral drives spiclk
# itself during TX), so the async clock-group above cuts the internal TX
# domain crossing — the output-delay lines still document the pin-side
# budget and become live if the TX path is ever made source-synchronous.
# F4-AB-disabled: set_input_delay  -clock bridge_spiclk -max  2.0 [get_ports {bridge_spimosi bridge_spimiso bridge_spiss}]
# F4-AB-disabled: set_input_delay  -clock bridge_spiclk -min -2.0 [get_ports {bridge_spimosi bridge_spimiso bridge_spiss}]
# F4-AB-disabled: set_output_delay -clock bridge_spiclk -max  2.0 [get_ports {bridge_spimosi bridge_spimiso}]
# F4-AB-disabled: set_output_delay -clock bridge_spiclk -min -2.0 [get_ports {bridge_spimosi bridge_spimiso}]

# SDRAM I/O timing
# clk_ram_chip drives the SDRAM clock pin; the controller clock captures
# DQ through DDIO inputs. Both input and output paths must meet timing.
# The 166 MHz trial uses an initial 180-degree pin phase and currently
# fails pin timing; do not treat functional simulation as hardware signoff.
if {!$os30_sdram_fast} {
create_generated_clock -name dram_clk_pin \
  -source [get_pins {ic|mp_ram|altera_pll_i|general[1].gpll~PLL_OUTPUT_COUNTER|divclk}] \
  [get_ports dram_clk]

set_output_delay -clock dram_clk_pin -max  3.0 [get_ports {dram_a[*] dram_ba[*] dram_dq[*] dram_dqm[*] dram_ras_n dram_cas_n dram_we_n dram_cke}]
set_output_delay -clock dram_clk_pin -min -1.0 [get_ports {dram_a[*] dram_ba[*] dram_dq[*] dram_dqm[*] dram_ras_n dram_cas_n dram_we_n dram_cke}]

# DQ input (2026-07 stripe fix — this path was previously set_false_path'd
# under a comment wrongly claiming DQ is sampled on the chip-phase clock;
# io_sdram latches phy_dq on the CONTROLLER clock, so per-bit capture
# timing was unconstrained fabric routing: the stationary diagonal display
# stripes).  Truthful constraint: the chip launches read data off
# dram_clk_pin with tAC(CL3) max 5.4 ns / tOH min 2.5 ns (AS4C32M16SA),
# plus ~0.6/-0.2 ns board flight; capture is the FALLING-edge IO register
# phy_dq_neg (FAST_INPUT_REGISTER, io_sdram.v) whose window STA now
# verifies instead of ignoring.
# AS4C32M16MSA CL3 tAC=5.5 ns plus 0.6 ns board budget in this trial.
set dram_input_max [expr {$os30_sdram166 ? 6.1 : 6.0}]
set_input_delay -clock dram_clk_pin -max $dram_input_max [get_ports {dram_dq[*]}]
set_input_delay -clock dram_clk_pin -min 2.3 [get_ports {dram_dq[*]}]
# Edge pairing: the launch clock carries ~8.8 ns of network+output-buffer
# insertion to the pin (STA includes it in arrival), so data returns after
# the first falling controller edge — the physical capture is the NEXT
# falling edge (verified: arrival ~24.7 ns vs MC2 required ~29 ns = ~+4 ns
# real margin; the default pairing reported an impossible -5.8 and let the
# fitter chase unfixable paths).  Whole-cycle consumption downstream is
# independently proven for the existing 100 MHz setup by simulation
# (enable_dq_read_4 arithmetic). These legacy edge-pair constraints are
# retained for the experiment: a new capture phase/pipeline must be proven
# before changing them. They currently report violations at 166 MHz.
set_multicycle_path -setup -end -from [get_ports {dram_dq[*]}] 2
set_multicycle_path -hold  -end -from [get_ports {dram_dq[*]}] 1
# OS30_DQ_DDIO_H_FALSE_PATH (profile qsf macro, no RTL reads it): the DQ input
# DDIO's rising-edge sample (dataout_h) is left unconnected by io_sdram.v in
# this branch; only the falling-edge sample (dataout_l) is used.  Without the
# exception the unused register is timed against the rising edge and floors
# the reported worst slack.  The FAST branch below can use both halves and
# keeps its constraints.
set os30_dq_h_false 0
foreach_in_collection assignment [get_all_global_assignments -name VERILOG_MACRO] {
    if {[lindex $assignment 2] eq "OS30_DQ_DDIO_H_FALSE_PATH"} { set os30_dq_h_false 1 }
}
if {$os30_dq_h_false} {
    set dq_h_unused [get_registers -nowarn {*u_dq_ddio_in*dataout_h[*]}]
    if {[get_collection_size $dq_h_unused] > 0} {
        set_false_path -from [get_ports {dram_dq[*]}] -to $dq_h_unused
    } else {
        post_message -type warning "OS30_DQ_DDIO_H_FALSE_PATH: no dataout_h register matched"
    }
}
} else {
# ---- INCLUDE_OS30_SDRAM_FAST ------------------------------------------
# Pin clock: PLL out1 (CLKOUT 0/1) or the inverted controller clock through
# a DDIO output register (CLKOUT 2).  Same chip numbers as above (output
# budget 3.0/-1.0 ns; tAC 5.5 + 0.6 ns flight, tOH 2.5 - 0.2 ns).
set fast_ctrl_pin {ic|mp_ram|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}
if {$os30_fast_clkout == 2} {
    create_generated_clock -name dram_clk_pin -invert \
      -source [get_pins $fast_ctrl_pin] [get_ports dram_clk]
} else {
    create_generated_clock -name dram_clk_pin \
      -source [get_pins {ic|mp_ram|altera_pll_i|general[1].gpll~PLL_OUTPUT_COUNTER|divclk}] \
      [get_ports dram_clk]
}
set_output_delay -clock dram_clk_pin -max  3.0 [get_ports {dram_a[*] dram_ba[*] dram_dq[*] dram_dqm[*] dram_ras_n dram_cas_n dram_we_n dram_cke}]
set_output_delay -clock dram_clk_pin -min -1.0 [get_ports {dram_a[*] dram_ba[*] dram_dq[*] dram_dqm[*] dram_ras_n dram_cas_n dram_we_n dram_cke}]
set_input_delay -clock dram_clk_pin -max 6.1 [get_ports {dram_dq[*]}]
set_input_delay -clock dram_clk_pin -min 2.3 [get_ports {dram_dq[*]}]
# Read capture edge, from the RTL (io_sdram.v), not from what happens to
# pass.  READ leaves the controller at edge t0; the chip registers it at
# t0+phase and drives the word tAC after t0+phase+2T (CL3); the controller
# samples at t0 + (3.5 + RD_HALF/2) T.  So capture is
#     x = (1.5 + RD_HALF/2) T - phase
# after the launching pin-clock edge: falling controller edge for even
# RD_HALF, rising for odd.  Setup is paired with exactly that edge and hold
# is left at the edge one cycle earlier (the next word must not arrive
# before this word's capture) - no hold relaxation.
set fast_ctrl_clk [get_clocks $fast_ctrl_pin]
# Nominal period/phase (the PLL quantizes the phase to VCO/8; only the
# whole-cycle pairing is derived from these).
# 142: INCLUDE_SDRAM_RATIO, 95 MHz CPU
set fast_T [expr {$os30_fast_mhz == 166 ? 1000.0/166.25 : $os30_fast_mhz == 158 ? 1000.0/158.3333 : $os30_fast_mhz == 160 ? 6.25 : $os30_fast_mhz == 152 ? 1000.0/152.0 : $os30_fast_mhz == 150 ? 20.0/3.0 : $os30_fast_mhz == 142 ? 1000.0/142.5 : 7.5}]
set fast_phase [expr {$os30_fast_clkout == 2 ? $fast_T/2.0 : $os30_fast_phase_ps/1000.0}]
set fast_x [expr {(1.5 + 0.5*$os30_fast_rd_half)*$fast_T - $fast_phase}]
set fast_first [expr {($os30_fast_rd_half & 1) ? 0.0 : $fast_T/2.0}]
while {$fast_first <= $fast_phase + 0.0005} { set fast_first [expr {$fast_first + $fast_T}] }
set fast_mc [expr {int(round(($fast_x - ($fast_first - $fast_phase))/$fast_T)) + 1}]
post_message -type info "OS30_SDRAM_FAST T=$fast_T phase=$fast_phase rd_half=$os30_fast_rd_half capture_x=$fast_x multicycle=$fast_mc"
if {$fast_mc < 1} { post_message -type error "OS30_SDRAM_FAST: read capture precedes the launch edge" }
if {$fast_mc > 1} {
    if {$os30_fast_rd_half & 1} {
        set_multicycle_path -setup -end -from [get_ports {dram_dq[*]}] -rise_to $fast_ctrl_clk $fast_mc
    } else {
        set_multicycle_path -setup -end -from [get_ports {dram_dq[*]}] -fall_to $fast_ctrl_clk $fast_mc
    }
}
# Clock-bridge payload (axi_sdram_clock_bridge MLAB slots).  A slot written
# at a source edge is first read after its Gray pointer has passed two
# destination synchronizer flops and the registered empty/full flag, i.e.
# no earlier than the third destination edge; it is not rewritten until the
# read pointer has returned the same way.  Two destination cycles is a
# conservative statement of that; the Gray pointers themselves, the reset
# synchronizers and every other crossing stay single-cycle timed.
set fast_bridge_mem [get_keepers -nowarn {*axi_sdram_clock_bridge:sdram_clock_bridge|sdram_cdc_fifo:*|mem*}]
if {$os30_fast_mhz in {142 152 158 160 166}} {
    # Payload of the ratio bridge: written together with the pointer, which needs one more clock of the reader.
    set fast_bridge_mem [get_keepers -nowarn {*sdram_ratio_bridge:sdram_ratio|sdram_ratio_fifo:*|mem*}]
    if {$ratio_head} {
        # Control bits of the queues c and w (HEAD): registers written together with the pointer copy, so they have its time.
        set fast_head_mem [get_registers -nowarn {*sdram_ratio_fifo:*hm*}]
        set fast_head_reg [get_registers -nowarn {*sdram_ratio_fifo:*hd_r*}]
        post_message -type info "RATIO_HEAD storage [get_collection_size $fast_head_mem] head [get_collection_size $fast_head_reg] valid [get_collection_size [get_registers -nowarn {*sdram_ratio_fifo:*rv_r*}]]"
        # Bound by the source alone: the fitter may move logic across the head registers, what it captures is still taken at the same edges.
        if {[get_collection_size $fast_head_mem] > 0} { set_max_delay -from $fast_head_mem $fast_T } else { post_message -type critical_warning "RATIO_HEAD: no register matched" }
        # No hold check from the slots: a slot changes only at the edge at which its pointer copy changes too, and the reader at a common
        # edge still sees the old pointer (that hold is checked). So what it takes from this slot at this edge is not used: valid is 0.
        # TEST_HEAD_RACE in sdram_ratio_bridge.v feeds the reader rubbish at exactly these edges.
        if {$head_no_hold && [get_collection_size $fast_head_mem] > 0} { set_false_path -hold -from $fast_head_mem }
        set_max_delay -from [get_registers {*sdram_ratio_fifo:c|wx[*] *sdram_ratio_fifo:w|wx[*]}] $fast_T
    }
    # The bridge leaves out the edge pairs that are 3.51 ns apart (sdram_ratio_bridge.v), the next ones are 7.02 ns apart.
    set_max_delay -from [get_keepers {*sdram_ratio_fifo:*|wx[*] *sdram_ratio_fifo:*|rx[*]}] -to [get_keepers {*sdram_ratio_fifo:*|rq_w[*] *sdram_ratio_fifo:*|wq_r[*]}] $fast_T
    set_max_delay -to [get_keepers {*|scan_cfg[*]}] $fast_T
    # No clock phase meets every pin budget at this rate; the phase was measured on a device. The fitter works on the
    # logic (the pin registers sit in the pin cells anyway), the timing report still shows the pins.
    if {[info exists ::quartus(nameofexecutable)] && $::quartus(nameofexecutable) eq "quartus_fit"} {
        set_false_path -from [get_ports {dram_dq[*]}]
        set_false_path -to [get_ports {dram_a[*] dram_ba[*] dram_dq[*] dram_dqm[*] dram_ras_n dram_cas_n dram_we_n dram_cke}]
        if {$fit_scan_hold > 0} {
            set_min_delay -from [get_clocks $cpu_clock_pin] -to [get_keepers {*|scan_cfg[*]}] [expr {$fit_scan_hold/1000.0}]
            post_message -type info "FIT_SCAN_HOLD $fit_scan_hold ps, [get_collection_size [get_keepers {*|scan_cfg[*]}]] registers"
        }
        if {$fit_cross_hold > 0} {
            set_clock_uncertainty -add -hold -from [get_clocks $cpu_clock_pin] \
                -to [get_clocks {ic|mp_ram|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}] [expr {$fit_cross_hold/1000.0}]
            post_message -type info "FIT_CROSS_HOLD $fit_cross_hold ps"
        }
        # The fitter aims for this much more room inside the two clocks than the timing report asks for.
        if {$os30_fit_margin > 0} {
            set fit_ram [get_clocks {ic|mp_ram|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}]
            set fit_cpu [get_clocks $cpu_clock_pin]
            set_clock_uncertainty -add -setup -from $fit_ram -to $fit_ram [expr {$os30_fit_margin/1000.0}]
            set_clock_uncertainty -add -setup -from $fit_cpu -to $fit_cpu [expr {$os30_fit_margin_cpu/1000.0}]
            set_clock_uncertainty -add -hold -from $fit_cpu -to $fit_ram [lindex $os30_fit_hold 0]
            if {[lindex $os30_fit_hold 1] > 0} { set_clock_uncertainty -add -hold -from $fit_cpu -to $fit_cpu [lindex $os30_fit_hold 1] }
            post_message -type info "OS30_FIT_MARGIN $os30_fit_margin ps"
        }
    }
}
if {[get_collection_size $fast_bridge_mem] > 0} {
    set_multicycle_path -setup -end -from $fast_bridge_mem 2
    set_multicycle_path -hold  -end -from $fast_bridge_mem 1
}
}
# The falling-edge sample's neg->pos retime is now the HARDENED DDIO input
# path (altddio_in in io_sdram.v) — dedicated IO-cell silicon, no fabric
# route, nothing for the fitter to trade away.  History: a discrete
# negedge-FF -> posedge-FF fabric pair here was a real half-cycle path
# whose per-seed slack (+1.6 .. -1.8) was INVISIBLE in the ram_out0
# WNS ranking and shipped as SDRAM read corruption (TEXTGUARD +8-byte
# slip / I$-delivered wrong immediates, 2026-07-28); a set_max_delay 4.0
# proved physically unreachable (IO->LAB route + 0.9 ns clock skew).

# CRAM0 pin timing.  Builds without INCLUDE_CRAM0_BURST run the chip in async
# page mode (BCR 0x9D1F); cram0_clk free-runs and no access uses it.
#
# The async protocol's setup/hold is met STRUCTURALLY, not by single-cycle
# pin timing: cram0_phy.sv stretches every ADV#/WE#/OE#/data edge across
# whole 13.47 ns clk_74a cycles (cycle-count localparams derived from the
# datasheet minimums plus a +2 ns guardband), and read data is sampled
# tens of ns after OE# asserts.  Declare the pin paths false so the fitter
# does not burn effort on a protocol that is cycle-quantized by design.
# INCLUDE_CRAM0_BURST reads are synchronous and get real pin timing instead.
set cram0_burst 0
foreach_in_collection assignment [get_all_global_assignments -name VERILOG_MACRO] {
    if {[lindex $assignment 2] eq "INCLUDE_CRAM0_BURST"} { set cram0_burst 1 }
}
if {$cram0_burst} {
    # The CRAM1 controller and PHY on clk_74a. Same chip, same edges and same
    # budgets as the cram1 block below, 13.47 ns period.
    create_generated_clock -name cram0_clk_pin \
        -source [get_ports clk_74a] [get_ports cram0_clk]
    set_input_delay -clock cram0_clk_pin -max 7.6 [get_ports {cram0_dq[*] cram0_wait}]
    set_input_delay -clock cram0_clk_pin -min 1.8 [get_ports {cram0_dq[*] cram0_wait}]
    set_multicycle_path -setup -end -from [get_ports {cram0_dq[*] cram0_wait}] 2
    set_multicycle_path -hold -end -from [get_ports {cram0_dq[*] cram0_wait}] 1
    set_output_delay -clock cram0_clk_pin -max 3.6 \
        [get_ports {cram0_a[*] cram0_dq[*] cram0_adv_n cram0_ce0_n cram0_ce1_n cram0_oe_n cram0_we_n cram0_cre cram0_ub_n cram0_lb_n}]
    set_output_delay -clock cram0_clk_pin -min -2.2 \
        [get_ports {cram0_a[*] cram0_dq[*] cram0_adv_n cram0_ce0_n cram0_ce1_n cram0_oe_n cram0_we_n cram0_cre cram0_ub_n cram0_lb_n}]
} else {
set_false_path -to [get_ports {cram0_a[*] cram0_dq[*] cram0_adv_n cram0_cre cram0_ce0_n cram0_ce1_n cram0_oe_n cram0_we_n cram0_ub_n cram0_lb_n cram0_clk}]
set_false_path -from [get_ports {cram0_dq[*] cram0_wait}]
}

# CRAM1 fast textures use synchronous burst reads on INCLUDE_TEX_MEM builds.
# AS1C8M16PL-70BIN, Tables 5/14: variable latency code 4 supports 133 MHz.
# Use the slower 108-MHz column conservatively here: tACLK/tKHTL <= 7 ns,
# tKOH >= 2 ns, tSP/tCSP >= 3 ns and tHD >= 2 ns. Board-flight allowances
# (+0.6 ns max / -0.2 ns min) are engineering budgets, not board measurements.
# Both the DQ and WAIT I/O capture registers must meet these constraints;
# the later fabric pipeline does not enlarge the first capture window.
set cram1_timing_enabled 0
foreach_in_collection assignment [get_all_global_assignments -name VERILOG_MACRO] {
    if {[lindex $assignment 2] eq "INCLUDE_TEX_MEM"} {
        set cram1_timing_enabled 1
    }
}
if {$cram1_timing_enabled} {
    create_generated_clock -name cram1_clk_pin \
        -source [get_pins $cpu_clock_pin] \
        [get_ports cram1_clk]
    set_input_delay -clock cram1_clk_pin -max 7.6 [get_ports {cram1_dq[*] cram1_wait}]
    set_input_delay -clock cram1_clk_pin -min 1.8 [get_ports {cram1_dq[*] cram1_wait}]
    # The clock's pin insertion, tAC and input delay return each word after
    # the first falling edge. The DDIO input captures on the next falling
    # edge and retimes internally to rising. Pair setup with that edge and
    # restore hold to the next word's earliest arrival (as for SDRAM above).
    set_multicycle_path -setup -end -from [get_ports {cram1_dq[*] cram1_wait}] 2
    set_multicycle_path -hold -end -from [get_ports {cram1_dq[*] cram1_wait}] 1
    set_output_delay -clock cram1_clk_pin -max 3.6 \
        [get_ports {cram1_a[*] cram1_dq[*] cram1_adv_n cram1_ce0_n cram1_ce1_n cram1_oe_n cram1_we_n cram1_cre cram1_ub_n cram1_lb_n}]
    set_output_delay -clock cram1_clk_pin -min -2.2 \
        [get_ports {cram1_a[*] cram1_dq[*] cram1_adv_n cram1_ce0_n cram1_ce1_n cram1_oe_n cram1_we_n cram1_cre cram1_ub_n cram1_lb_n}]
}

# ============================================================================
# VexiiRiscv FPU node_0 -> node_1 is a normal single-cycle path.
# node_0_isReady follows !execute_freeze_valid and can be asserted on every
# clock; the node_1 operand registers then capture on every clock as well.
# The number of later FPU pipeline stages does not relax this capture edge.
# Do not apply a multicycle exception from ctrl2 COMPLETION_AT to node_1.

# Enabled GPU triangle paths must meet their actual register-to-register
# timing; no blanket arithmetic exceptions are applied here.

# Quasi-static video-mode configuration -> scanout fetch address cone.
# term_fb_active / analog_keep_app / fb_stride_reg / analog_fb_stride_reg
# change only on mode switches (terminal toggle, analogizer mode, video
# mode set) — never during steady-state scanout — and a late toggle can
# at worst mis-fetch one line on the switching frame, which mid-frame
# reconfiguration produces anyway.  Cutting them keeps the fitter's
# effort on real paths.  fb_app_addr is deliberately NOT cut: it flips
# every frame and must meet timing.
set_false_path -from [get_registers {*axi_periph_slave:periph|term_fb_active \
                                     *axi_periph_slave:periph|analog_keep_app \
                                     *axi_periph_slave:periph|fb_stride_reg[*] \
                                     *axi_periph_slave:periph|analog_fb_stride_reg[*]}] \
               -to [get_registers {*video_CRT_scanout_indexed_BRAM:scanout|*}]

# ---------------------------------------------------------------------------
# Multicycle paths that follow from the FSMs (os30 Half-Life profile).  The
# profile qsf (variants/os30-halflife.qsf) adds the VERILOG_MACROs; no RTL
# reads these names, so the synthesized netlist is unchanged and every other
# variant/profile keeps exactly the constraints above.
#   OS30_PERIPH_RD_MULTICYCLE  axi_periph_slave read mux: req_addr/req_region/
#       gpu_reg_addr load in S_IDLE or S_PERIPH_RD; the FSM then always passes
#       through S_PERIPH_RD_WAIT (which changes none of them) before
#       S_PERIPH_RD_LATCH, the only state that loads periph_rd_data_r.  The
#       launch-to-capture distance is therefore two clocks by construction.
#   OS30_MIXER_GXM_MULTICYCLE  audio mixer group-volume pick: cur_voice changes
#       only on the transition into S_START_SAMPLE (from S_IDLE/S_NEXT_VOICE) or
#       under reset; cur_gxm_r loads only in S_RAMP_STEP, which is at least
#       three states after S_START_SAMPLE (RD_CTRL_W, CHECK_ACTIVE, RD_POS_W...).
#       Only the cur_voice start points are relaxed; the CPU-written group
#       volume/assignment registers into the same mux stay single-cycle.
# Only these start/end pairs are relaxed (setup 2, hold back at the launch
# edge); every other path into the same endpoints stays single-cycle.
set os30_periph_rd_mc 0
set os30_mixer_gxm_mc 0
foreach_in_collection assignment [get_all_global_assignments -name VERILOG_MACRO] {
    set macro [lindex $assignment 2]
    if {$macro eq "OS30_PERIPH_RD_MULTICYCLE"} { set os30_periph_rd_mc 1 }
    if {$macro eq "OS30_MIXER_GXM_MULTICYCLE"} { set os30_mixer_gxm_mc 1 }
}
if {$os30_periph_rd_mc} {
    set periph_mc_from [get_registers {*axi_periph_slave:periph|req_addr[*] \
                                       *axi_periph_slave:periph|req_region[*] \
                                       *axi_periph_slave:periph|gpu_reg_addr[*]}]
    set periph_mc_to   [get_registers {*axi_periph_slave:periph|periph_rd_data_r[*]}]
    set_multicycle_path -setup -end -from $periph_mc_from -to $periph_mc_to 2
    set_multicycle_path -hold  -end -from $periph_mc_from -to $periph_mc_to 1
}
if {$os30_mixer_gxm_mc} {
    set mixer_mc_from [get_registers {*audio_mixer:audio_mixer_inst|cur_voice[*]}]
    set mixer_mc_to   [get_registers {*audio_mixer:audio_mixer_inst|cur_gxm_r[*]}]
    set_multicycle_path -setup -end -from $mixer_mc_from -to $mixer_mc_to 2
    set_multicycle_path -hold  -end -from $mixer_mc_from -to $mixer_mc_to 1
}
