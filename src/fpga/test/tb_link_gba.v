//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
// link_gba as the CPU sees it, against a GBA-style 32-bit serial master.
`timescale 1ns/1ps
module tb_link_gba;
reg clk=0; always #5.263 clk=~clk;
reg rst=0, wr=0, rd=0; reg [4:0] a=0; reg [31:0] wd=0; wire [31:0] q;
reg si=0, sck=1; wire so, oe, irq;
link_gba d(.clk(clk),.reset_n(rst),.reg_wr(wr),.reg_rd(rd),.reg_addr(a),.reg_wdata(wd),
 .reg_rdata(q),.link_si_i(si),.link_sck_i(sck),.link_so_o(so),.link_so_oe(oe),.irq(irq));
integer pass=0, fail=0, i, k; real half; reg [31:0] mrx, t, m, r;
task ck(input ok, input [8*40-1:0] n); if(ok) pass=pass+1; else begin fail=fail+1; $display("FAIL %0s @%0t",n,$time); end endtask
task w(input [4:0] ad, input [31:0] v); begin @(negedge clk) wr=1; a=ad; wd=v; @(negedge clk) wr=0; end endtask
task rdr(input [4:0] ad, output [31:0] v); begin @(negedge clk) a=ad; rd=1; #1 v=q; @(negedge clk) rd=0; end endtask
task bits(input [31:0] v, input integer n); begin
  for(k=31;k>31-n;k=k-1) begin sck=0; si=v[k]; #(half); sck=1; mrx={mrx[30:0],so}; #(half); end end endtask
initial begin
 #100 rst=1; rdr(0,r); ck(r==32'h110,"id at reset"); ck(!oe,"SO not driven when off");
 w(0,1); #50 ck(oe&&so,"enabled, not ready");
 for(i=0;i<400;i=i+1) begin
  case(i%4) 0:half=1000; 1:half=250; 2:half=125; default:half=83; endcase
  #($random&63); t=$random; m=$random; w(1,t); #30 ck(so===0,"ready low");
  if(i%7==0) w(1,~t);            // write while armed is ignored
  bits(m,32); #60 ck(irq&&so,"done, SO high"); ck(mrx===t,"peer got word");
  rdr(2,r); ck(r===m,"cpu got word"); #30 ck(!irq,"irq cleared"); end
 // short glitch on SCK must not count
 half=250; w(1,32'hA5A55A5A); #50 @(posedge clk) #1 sck=0; #6 sck=1; #200 rdr(0,r); ck(r[21:16]==32,"glitch ignored");
 // abort mid-word, then a clean word
 bits(32'hFFFFFFFF,11); w(0,2); #50 ck(!oe&&!irq,"abort"); w(0,1); w(1,32'h12345678); #50 bits(32'hDEADBEEF,32);
 #60 rdr(2,r); ck(r==32'hDEADBEEF&&mrx==32'h12345678,"word after abort");
 // clocks while not armed are ignored
 bits(32'h0,32); #60 ck(!irq&&so,"unarmed clocks");
 $display("=== Results: %0d passed, %0d failed ===",pass,fail); $finish; end
endmodule
