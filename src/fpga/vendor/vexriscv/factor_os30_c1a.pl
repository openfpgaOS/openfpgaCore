#!/usr/bin/env perl
# SPDX-License-Identifier: Apache-2.0
# os30_c1a only: the os30 factor chain (factor_os30_fp_rs3 .. endpoint_paths)
# as one exact patch.  Those six scripts bind the os30 bytes and refuse this
# elaboration (32-bit I$ banks, 14-bit BTB hash), so their blocks were ported
# hunk by hunk and qualified by lockstep against VexiiRiscv_os30.v.
# Hash-locked on both sides; every hunk must match its line and context
# exactly (no fuzz, no offset, no reject).  Unknown generator output fails.
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempfile);
my ($variant,$path,$patch)=@ARGV;
@ARGV==3 && $variant eq 'os30_c1a' or die "Usage: factor_os30_c1a.pl os30_c1a <staging-netlist> <patch>\n";
open my $in,'<:raw',$path or die "$path: $!\n";
my $source=do {local $/; <$in>}; close $in;
my $before='d24742a5c18b2299a50be4cfcac47720cbc77ce3467e63425212b13507265ef1';
my $after='b08ac9eb3d60242122c7e1969300943eb2b6c0846e6b842718d1a5fc3c00ff17';
exit 0 if sha256_hex($source) eq $after;
# Source archives and the private RVC elaboration copy omit Git metadata.
# Normalize only the leading emitter comments, after checking their exact
# grammar (as factor_os30_fp_rs3.pl); the complete body remains bound.
my ($header,$body)=split(/\n\n/,$source,2);
defined($body) && $header =~ /\A\/\/ Generator : [^\n]+\n\/\/ Component : VexiiRiscv(?:\n\/\/ Git hash  : [^\n]+)?\z/
    or die "Unexpected generator provenance header\n";
my $qualified_header=<<'HEADER';
// Generator : SpinalHDL dev    git head : 6f8510cdbb8ad7b8bcc0f6d58395669c4c4d7e2d
// Component : VexiiRiscv
// Git hash  : 81842b296999de1087b814227bd5296bac0bf361
HEADER
chomp $qualified_header;
$source=$qualified_header."\n\n".$body;
sha256_hex($source) eq $before
    or die "Unqualified os30_c1a CPU body (".sha256_hex($source)."); retaining prior output\n";

open my $pf,'<:raw',$patch or die "$patch: $!\n";
my @patch=<$pf>; close $pf;
my @old=split(/^/,$source);
my (@new,$hunks);
my $at=0;                                   # next unconsumed input line (0-based)
my $i=0;
$i++ while $i<@patch && $patch[$i]!~/^@@ /; # skip the ---/+++ file header
while($i<@patch){
    $patch[$i]=~/^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/ or die "Malformed hunk header at patch line ".($i+1)."\n";
    my ($start,$olen,$nstart,$nlen)=($1,$2//1,$3,$4//1);
    $start-1>=$at or die "Overlapping hunk at patch line ".($i+1)."\n";
    push @new,@old[$at..$start-2]; $at=$start-1;
    @new==$nstart-1 or die "Hunk at patch line ".($i+1)." lands on the wrong output line\n";
    $i++; $hunks++;
    my ($seen_old,$seen_new)=(0,0);
    while($i<@patch && $patch[$i]!~/^@@ /){
        my ($tag,$text)=$patch[$i]=~/\A([ +-])(.*)\z/s or die "Malformed patch line ".($i+1)."\n";
        if($tag ne '+'){
            $at<@old && $old[$at] eq $text or die "Hunk $hunks rejected at netlist line ".($at+1)."\n";
            $at++; $seen_old++;
        }
        if($tag ne '-'){ push @new,$text; $seen_new++; }
        $i++;
    }
    $seen_old==$olen && $seen_new==$nlen or die "Hunk $hunks has the wrong length\n";
}
$hunks or die "$patch: no hunks\n";
push @new,@old[$at..$#old];
$source=join('',@new);
sha256_hex($source) eq $after or die "Unexpected os30_c1a transformed hash\n";
my ($out,$temporary)=tempfile($path.'.XXXXXX',UNLINK=>0);
binmode $out; print {$out} $source or die "$temporary: $!\n";
close $out or die "$temporary: $!\n";
chmod((stat($path))[2]&07777,$temporary) or die "$temporary chmod: $!\n";
rename($temporary,$path) or die "$path rename: $!\n";
print "os30_c1a exact output $after ($hunks hunks)\n";
