#!/usr/bin/env perl
# SPDX-License-Identifier: Apache-2.0
# os30-only exact integer late-load forwarding reassociation. Apply AFTER factor_os30_frontend.pl.
# Hash-locked to the qualified output; unknown generator changes fail closed.
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempfile);
my ($variant,$path)=@ARGV;
@ARGV==2 && $variant eq 'os30' or die "Usage: factor_os30_load_forward.pl os30 <staging-netlist>\n";
open my $in,'<:raw',$path or die "$path: $!\n";
my $source=do {local $/; <$in>}; close $in;
my $before='aecbd7d8f63675333909df756c072b767bab269d29188190f80cfb3cde376295';
my $after='82b7e440177b195cbe84f5679c7e88c44b5df2aae004f798c63b4adc3b926534';
# Single-cycle-shift profile (configs/os30.cfg RELAXED_SHIFT=0): the same
# blocks, qualified separately on that elaboration's exact bytes.
my $before_ss='c08778c7722c0d1e59f6b95daf472a5388a0062707d34f1a6af6572a3f4bad95';
my $after_ss='ff88e937d0b6c63f163bad3395e3a92933bb2d0016b03e536d3c53f5b33a0068';
# Single-cycle-shift + early-BTB profile (configs/os30.cfg RELAXED_SHIFT=0,
# RELAXED_BTB=0): the same blocks, qualified on that elaboration's bytes.
my $before_sb='fd56e4acca843a24229f4b2a45e1e61eb993daeed96f28e1ab8dae28c429c8af';
my $after_sb='cbd12320046a2094de0164a5fe619812d72ba72c3752e08673c5a1c4e4935f8d';
exit 0 if sha256_hex($source) eq $after || sha256_hex($source) eq $after_ss ||
    sha256_hex($source) eq $after_sb;
my $sb=sha256_hex($source) eq $before_sb;
# The IntFormatPlugin stage renumbering below applies to both shift profiles.
my $ss=sha256_hex($source) eq $before_ss || $sb;
$ss || sha256_hex($source) eq $before or die "Unqualified os30 load-forward input; retaining prior output\n";
{
 my $old=<<'RS1OLD';
  always @(*) begin
    _zz_execute_ctrl1_down_integer_RS1_lane0_1 = (((_zz_execute_ctrl1_down_integer_RS1_lane0[0] ? execute_ctrl3_down_lane0_integer_WriteBackPlugin_logic_DATA_lane0 : 32'h0) | (_zz_execute_ctrl1_down_integer_RS1_lane0[1] ? execute_ctrl4_down_lane0_integer_WriteBackPlugin_logic_DATA_lane0 : 32'h0)) | ((_zz_execute_ctrl1_down_integer_RS1_lane0[2] ? execute_ctrl5_down_lane0_integer_WriteBackPlugin_logic_DATA_lane0 : 32'h0) | (_zz_execute_ctrl1_down_integer_RS1_lane0[3] ? execute_lane0_bypasser_integer_RS1_port_data : 32'h0)));
    if(when_ExecuteLanePlugin_l196) begin
      _zz_execute_ctrl1_down_integer_RS1_lane0_1 = execute_ctrl2_down_lane0_integer_WriteBackPlugin_logic_DATA_lane0;
    end
  end
RS1OLD
 my $new=<<'RS1NEW';
  // Keep the older writeback register contribution off the late load leg.
  // Architectural writeback, formatting and forwarding priority are unchanged.
  (* keep *) wire [31:0] os30_integer_rs1_early = when_ExecuteLanePlugin_l196
      ? execute_ctrl2_down_lane0_integer_WriteBackPlugin_logic_DATA_lane0
      : (((_zz_execute_ctrl1_down_integer_RS1_lane0[0] ? execute_ctrl3_down_lane0_integer_WriteBackPlugin_logic_DATA_lane0 : 32'h0) | (_zz_execute_ctrl1_down_integer_RS1_lane0[1] ? execute_ctrl4_up_lane0_integer_WriteBackPlugin_logic_DATA_lane0 : 32'h0)) | ((_zz_execute_ctrl1_down_integer_RS1_lane0[2] ? execute_ctrl5_down_lane0_integer_WriteBackPlugin_logic_DATA_lane0 : 32'h0) | (_zz_execute_ctrl1_down_integer_RS1_lane0[3] ? execute_lane0_bypasser_integer_RS1_port_data : 32'h0)));
  (* keep *) wire os30_integer_rs1_late_enable = (!when_ExecuteLanePlugin_l196) && _zz_execute_ctrl1_down_integer_RS1_lane0[1];
  always @(*) begin
    _zz_execute_ctrl1_down_integer_RS1_lane0_1 = os30_integer_rs1_early |
        ({32{os30_integer_rs1_late_enable}} & lane0_integer_WriteBackPlugin_logic_stages_2_muxed);
  end
RS1NEW

 my $count=()=$source=~/\Q$old\E/g;
 $count==1 or die "Expected one qualified integer forwarding block\n";
 $source=~s/\Q$old\E/$new/;
}
{
 my $old=<<'RS2OLD';
  always @(*) begin
    _zz_execute_ctrl1_down_integer_RS2_lane0_1 = (((_zz_execute_ctrl1_down_integer_RS2_lane0[0] ? execute_ctrl3_down_lane0_integer_WriteBackPlugin_logic_DATA_lane0 : 32'h0) | (_zz_execute_ctrl1_down_integer_RS2_lane0[1] ? execute_ctrl4_down_lane0_integer_WriteBackPlugin_logic_DATA_lane0 : 32'h0)) | ((_zz_execute_ctrl1_down_integer_RS2_lane0[2] ? execute_ctrl5_down_lane0_integer_WriteBackPlugin_logic_DATA_lane0 : 32'h0) | (_zz_execute_ctrl1_down_integer_RS2_lane0[3] ? execute_lane0_bypasser_integer_RS2_port_data : 32'h0)));
    if(when_ExecuteLanePlugin_l196_1) begin
      _zz_execute_ctrl1_down_integer_RS2_lane0_1 = execute_ctrl2_down_lane0_integer_WriteBackPlugin_logic_DATA_lane0;
    end
  end
RS2OLD
 my $new=<<'RS2NEW';
  // Keep the older writeback register contribution off the late load leg.
  // Architectural writeback, formatting and forwarding priority are unchanged.
  (* keep *) wire [31:0] os30_integer_rs2_early = when_ExecuteLanePlugin_l196_1
      ? execute_ctrl2_down_lane0_integer_WriteBackPlugin_logic_DATA_lane0
      : (((_zz_execute_ctrl1_down_integer_RS2_lane0[0] ? execute_ctrl3_down_lane0_integer_WriteBackPlugin_logic_DATA_lane0 : 32'h0) | (_zz_execute_ctrl1_down_integer_RS2_lane0[1] ? execute_ctrl4_up_lane0_integer_WriteBackPlugin_logic_DATA_lane0 : 32'h0)) | ((_zz_execute_ctrl1_down_integer_RS2_lane0[2] ? execute_ctrl5_down_lane0_integer_WriteBackPlugin_logic_DATA_lane0 : 32'h0) | (_zz_execute_ctrl1_down_integer_RS2_lane0[3] ? execute_lane0_bypasser_integer_RS2_port_data : 32'h0)));
  (* keep *) wire os30_integer_rs2_late_enable = (!when_ExecuteLanePlugin_l196_1) && _zz_execute_ctrl1_down_integer_RS2_lane0[1];
  always @(*) begin
    _zz_execute_ctrl1_down_integer_RS2_lane0_1 = os30_integer_rs2_early |
        ({32{os30_integer_rs2_late_enable}} & lane0_integer_WriteBackPlugin_logic_stages_2_muxed);
  end
RS2NEW

 my $count=()=$source=~/\Q$old\E/g;
 $count==1 or die "Expected one qualified integer forwarding block\n";
 $source=~s/\Q$old\E/$new/;
}
sha256_hex($source) eq ($sb ? $after_sb : $ss ? $after_ss : $after) or die "Unexpected transformed load-forward hash\n";
my ($out,$temporary)=tempfile($path.'.XXXXXX',UNLINK=>0);
binmode $out; print {$out} $source or die "$temporary: $!\n";
close $out or die "$temporary: $!\n";
chmod((stat($path))[2]&07777,$temporary) or die "$temporary chmod: $!\n";
rename($temporary,$path) or die "$path rename: $!\n";
print "os30 load-forward exact output $after\n";
