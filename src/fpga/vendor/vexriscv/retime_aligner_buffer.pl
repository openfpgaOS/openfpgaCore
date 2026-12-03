#!/usr/bin/env perl
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileType: SOURCE
# SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
# retime_aligner_buffer.pl <netlist> [all|meta]
# os25 front end (fetch skid buffer): register the aligner buffer's late capture enable. raw samples every edge, held keeps the
# last captured word, the registered enable selects; edge-to-edge value equals the original enabled register (no cycle added).
use strict; use warnings;
my ($path,$mode)=@ARGV; $mode//='all'; open my $i,'<',$path or die; my $s=do{local $/;<$i>}; close $i;
my $en='when_AlignerPlugin_l256'; my $anchor="    if($en) begin\n      AlignerPlugin_logic_buffer_data <= fetch_skid_Fetch_WORD;\n";
(my $n=()=$s=~/\Q$anchor\E/g)==1 or die "Unexpected aligner capture\n";
$s=~/(    if\($en\) begin\n      AlignerPlugin_logic_buffer_data <= (?:(?!^    end).)*?^    end\n)/ms or die "No capture block\n"; my $old=$1;
my @f; for my $l (split /\n/,$old){ next if $l=~/^    (if|end)/; $l=~/^      (AlignerPlugin_logic_buffer_\w+) <= (fetch_skid_\w+);$/ or die "Unexpected capture line: $l\n"; push @f,[$1,$2]; }
@f>=10 or die "Too few fields\n"; my $keep=''; my $cap="    al_buf_enabled <= $en;\n"; my $first=1;
for my $p (@f){ my($q,$d)=@$p; if($mode eq 'meta' && $q eq 'AlignerPlugin_logic_buffer_data'){ $keep.="      $q <= $d;\n"; next; }
 my $w=()=$s=~/\b\Q$q\E\s*<=/g; $w==1 or die "Writers of $q: $w\n";
 $s=~/^  reg +(\[\d+:0\])? +\Q$q\E;$/m or die "No declaration: $q\n"; my($decl,$r)=($&,$1//'');
 my $h=$first?"  (* preserve, dont_retime *) reg al_buf_enabled;\n":''; $first=0;
 my $new="$h  wire $r $q;\n  reg $r ${q}_raw;\n  reg $r ${q}_held;\n  assign $q = al_buf_enabled ? ${q}_raw : ${q}_held;";
 $s=~s/^\Q$decl\E$/$new/m; $cap.="    ${q}_raw <= $d;\n    if(al_buf_enabled) ${q}_held <= ${q}_raw;\n"; }
my $rep=$cap.($keep?"    if($en) begin\n$keep    end\n":''); $s=~s/\Q$old\E/$rep/ or die; open my $o,'>',$path or die; print $o $s; close $o; print scalar(@f)," fields, mode $mode\n";
