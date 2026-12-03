#!/usr/bin/env perl
# SPDX-License-Identifier: Apache-2.0
# Precompute integer forwarding register matches alongside the existing ID flops
# (integer counterpart of retime_fpu_matches.pl, stages 2-5, RS1/RS2).
# With two issue lanes every lane compares against both lanes' results, and the
# comparison is made per dispatch candidate, ahead of the late lane selection.
# The execute stages advance together. Valid/write-enable gating remains in
# its original stage, preserving cancellation, stalls and bypass priority.
use strict;
use warnings;
my $path = shift @ARGV or die "Usage: retime_int_matches.pl <netlist>\n";
@ARGV == 0 or die "Unexpected arguments\n";
open my $input, '<', $path or die "$path: $!\n";
my $source = do { local $/; <$input> };
close $input;
sub require_once {
    my ($fragment) = @_;
    my $count = () = $source =~ /\Q$fragment\E/g;
    $count == 1 or die "Unexpected integer match dependency: $fragment\n";
}
my $lanes = $source =~ /^  reg .*\bexecute_lane1_bypasser_integer_RS1_bypassEnables;$/m ? 2 : 1;
# Reject independent stage stalls: all ID registers must share one enable.
for my $stage (0 .. 4) {
    my $next = $stage + 1;
    require_once("  assign execute_ctrl${stage}_down_ready = execute_ctrl${next}_up_ready;");
    require_once("  assign execute_ctrl${stage}_down_isReady = execute_ctrl${stage}_down_ready;");
    require_once("  assign execute_ctrl${stage}_up_ready = execute_ctrl${stage}_down_isReady;");
}
sub check_register {
    my ($stage, $field, $lane) = @_;
    my $prev = $stage - 1;
    my $q = "execute_ctrl${stage}_up_${field}_lane$lane";
    my $d = "execute_ctrl${prev}_down_${field}_lane$lane";
    require_once("  assign execute_ctrl${stage}_down_${field}_lane$lane = $q;");
    my $stmt = "      $q <= $d;";
    require_once($stmt);
    my $writers = () = $source =~ /\b\Q$q\E\s*<=/g;
    $writers == 1 or die "Unexpected ID register writer count: $q\n";
    my @blocks = $source =~ /    if\(execute_ctrl${prev}_down_isReady\) begin\n((?:      [^\n]*\n)+)    end/g;
    my @matching = grep { index($_, $stmt) >= 0 } @blocks;
    @matching == 1 or die "Unexpected ID register enable: $q\n";
    for my $line (split /\n/, $matching[0]) {
        $line =~ /^      \w+ <= [^;]+;$/ or die "Unexpected ID pipeline block: $line\n";
    }
}
for my $lane (0 .. $lanes - 1) {
    for my $rs (1 .. 2) {
        check_register(1, "RS${rs}_PHYS", $lane);
        check_register(1, "RS${rs}_RFID", $lane);
    }
    for my $stage (2 .. 5) {
        check_register($stage, 'RD_PHYS', $lane);
        check_register($stage, 'RD_RFID', $lane);
    }
}
my @lines;
my @replacements;
# Dual issue: the RS fields of a lane are the OR of the selected candidates, so
# each case below compares exactly the value that selection would produce.
for my $lane ($lanes == 2 ? (0 .. 1) : ()) {
    my @sel = map { "_zz_execute_ctrl0_up_LANE_AGE_lane$lane$_" } ('', '_1');
    for my $rs (1 .. 2) {
        for my $field (['PHYS', "5'h0"], ['RFID', "1'b0"]) {
            my ($kind, $zero) = @$field;
            require_once("  assign execute_ctrl0_up_RS${rs}_${kind}_lane$lane = (($sel[0] ? DispatchPlugin_logic_candidates_0_ctx_hm_RS${rs}_$kind : $zero) | ($sel[1] ? DispatchPlugin_logic_candidates_1_ctx_hm_RS${rs}_$kind : $zero));");
            require_once("  assign execute_ctrl0_down_RS${rs}_${kind}_lane$lane = execute_ctrl0_up_RS${rs}_${kind}_lane$lane;");
        }
        for my $stage (2 .. 5) {
            my $prev = $stage - 1;
            for my $from (0 .. 1) {
                my $index = 2 * ($stage - 2) + $from;
                my $name = "int_match_lane${lane}_RS${rs}_${stage}_$from";
                push @lines, "  reg $name;", '  always @(posedge clk) if(execute_ctrl0_down_isReady)', "    case({$sel[1], $sel[0]})";
                for my $s (0 .. 3) {
                    my @expr;
                    for my $field (['PHYS', "5'h0"], ['RFID', "1'b0"]) {
                        my ($kind, $zero) = @$field;
                        my @v = map { "DispatchPlugin_logic_candidates_${_}_ctx_hm_RS${rs}_$kind" } grep { $s & (1 << $_) } (0 .. 1);
                        push @expr, "(execute_ctrl${prev}_down_RD_${kind}_lane$from == " . (@v ? '(' . join(' | ', @v) . ')' : $zero) . ')';
                    }
                    push @lines, sprintf("      2'b%02b: %s <= %s;", $s, $name, join(' && ', @expr));
                }
                push @lines, '    endcase';
                my $lhs = "execute_lane${lane}_bypasser_integer_RS${rs}_bypassEnables[$index]";
                my $gate = "(execute_ctrl${stage}_up_LANE_SEL_lane$from && execute_ctrl${stage}_up_RD_ENABLE_lane$from)";
                push @replacements, [
                    "    $lhs = (($gate && (execute_ctrl${stage}_down_RD_PHYS_lane$from == execute_ctrl1_down_RS${rs}_PHYS_lane$lane)) && (execute_ctrl${stage}_down_RD_RFID_lane$from == execute_ctrl1_down_RS${rs}_RFID_lane$lane));",
                    "    $lhs = $gate && $name;"];
            }
        }
    }
}
for my $rs ($lanes == 1 ? (1 .. 2) : ()) {
    for my $stage (2 .. 5) {
        my $prev = $stage - 1;
        my $index = $stage - 2;
        my $name = "int_match_RS${rs}_${stage}";
        push @lines, "  reg $name;", '  always @(posedge clk) if(execute_ctrl0_down_isReady)',
            "    $name <= (execute_ctrl${prev}_down_RD_PHYS_lane0 == execute_ctrl0_down_RS${rs}_PHYS_lane0) && (execute_ctrl${prev}_down_RD_RFID_lane0 == execute_ctrl0_down_RS${rs}_RFID_lane0);";
        my $lhs = "execute_lane0_bypasser_integer_RS${rs}_bypassEnables[$index]";
        my $old = "    $lhs = (((execute_ctrl${stage}_up_LANE_SEL_lane0 && execute_ctrl${stage}_up_RD_ENABLE_lane0) && (execute_ctrl${stage}_down_RD_PHYS_lane0 == execute_ctrl1_down_RS${rs}_PHYS_lane0)) && (execute_ctrl${stage}_down_RD_RFID_lane0 == execute_ctrl1_down_RS${rs}_RFID_lane0));";
        my $new = "    $lhs = (execute_ctrl${stage}_up_LANE_SEL_lane0 && execute_ctrl${stage}_up_RD_ENABLE_lane0) && $name;";
        push @replacements, [$old, $new];
    }
}
my $block = join("\n", @lines) . "\n";
my $needle = '  assign execute_lane0_bypasser_integer_RS1_port_valid =';
require_once($needle);
if (index($source, $block) >= 0) {
    for my $pair (@replacements) {
        require_once($pair->[1]);
        index($source, $pair->[0]) < 0 or die "Partial integer match retiming\n";
    }
    exit 0;
}
$source !~ /\bint_match_(?:lane\d_)?RS\d_\d+/ or die "Conflicting integer match retiming\n";
for my $pair (@replacements) {
    require_once($pair->[0]);
    $source =~ s/\Q$pair->[0]\E/$pair->[1]/;
}
$source =~ s/\Q$needle\E/$block$needle/;
open my $output, '>', $path or die "$path: $!\n";
print {$output} $source;
close $output or die "$path: $!\n";
