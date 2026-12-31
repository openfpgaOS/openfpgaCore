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
 .reg_rdata(q),.link_si_i(si),.link_sck_i(sck),.link_so_o(so),.link_so_oe(oe),.irq(irq),
 .link_sd_i(1'b1),.link_sck_o(),.link_sck_oe(sckoe),.link_sd_o(),.link_sd_oe(sdoe));
wire sckoe, sdoe;
reg cable_go=0; wire cable_done; wire [31:0] cp, cf;
cable_pair pair(.go(cable_go),.done(cable_done),.pass(cp),.fail(cf));
// The same with CABLE=2, whose additions are off until asked for, then those.
wire more_done, new_done; wire [31:0] mp, mf, np, nf;
cable_pair #(.CABLE(2)) pair2(.go(cable_go),.done(more_done),.pass(mp),.fail(mf));
cable_more more(.go(cable_go),.done(new_done),.pass(np),.fail(nf));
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
 ck(!sckoe&&!sdoe,"never drives SCK or SD without CABLE");
 cable_go=1; wait(cable_done&&more_done&&new_done);
 $display("=== Results: %0d passed, %0d failed ===",pass+cp+mp+np,fail+cf+mf+nf); $finish; end
endmodule

// Two Pockets with slightly different clocks on a cable. Side 0 makes the clock.
module cable_pair #(parameter CABLE=1) (input go, output reg done, output reg [31:0] pass, output reg [31:0] fail);
reg rst=0;
wire [1:0] so, soe, ck_o, ck_oe, sd_o, sd_oe, irq; reg crossed=1;
wire sck = ck_oe[0] ? ck_o[0] : ck_oe[1] ? ck_o[1] : 1'b1;
wire sd  = sd_oe[0] ? sd_o[0] : sd_oe[1] ? sd_o[1] : 1'b1;
// A GBA cable: side 0 hears ground on SI, side 1 hears SO of side 0.
wire [1:0] si = {so[0], crossed ? so[1] : 1'b0};
genvar g; generate for (g=0; g<2; g=g+1) begin : side
 reg clk=0, wr=0, rd=0; reg [4:0] a=0; reg [31:0] wd=0; wire [31:0] q;
 always #(g ? 5.263 : 5.0) clk=~clk;
 task w(input [4:0] ad, input [31:0] v); begin @(negedge clk) wr=1; a=ad; wd=v; @(negedge clk) wr=0; end endtask
 task r(input [4:0] ad, output [31:0] v); begin @(negedge clk) a=ad; rd=1; #1 v=q; @(negedge clk) rd=0; end endtask
 link_gba #(.CABLE(CABLE)) p(.clk(clk),.reset_n(rst),.reg_wr(wr),.reg_rd(rd),.reg_addr(a),
  .reg_wdata(wd),.reg_rdata(q),.link_si_i(si[g]),.link_sck_i(sck),.link_sd_i(sd),
  .link_so_o(so[g]),.link_so_oe(soe[g]),.link_sck_o(ck_o[g]),.link_sck_oe(ck_oe[g]),
  .link_sd_o(sd_o[g]),.link_sd_oe(sd_oe[g]),.irq(irq[g]));
end endgenerate
integer clash=0; always @(posedge side[0].clk) if (&sd_oe || &ck_oe) clash=clash+1;
task ck(input ok, input [8*40-1:0] n); if(ok) pass=pass+1; else begin fail=fail+1; $display("FAIL cable: %0s @%0t",n,$time); end endtask
task both(input dummy); integer k; begin for(k=0;k<20000&&!(&irq);k=k+1) #10; ck(&irq,"word finished on both sides"); end endtask
integer i, from; reg [31:0] x, y, m, n; time t;
initial begin done=0; pass=0; fail=0; wait(go); #100 rst=1; #100;
 // crossed SI/SO: both ways at once
 side[0].w(0,32'h5); side[1].w(0,32'h1);
 for(i=0;i<60;i=i+1) begin x=$random; y=$random; side[0].r(0,m); ck(m[10]&&m[9]&&m[2],"peer not ready");
  side[1].w(1,y); #100 side[0].r(0,m); ck(!m[10],"peer ready on SI"); side[0].w(1,x); t=$time; both(1); t=$time-t;
  ck(t>122000&&t<127000,"256 kHz"); side[0].r(2,m); side[1].r(2,n); ck(m===y,"master got word"); ck(n===x,"slave got word"); #100; end
 // GBA cable: words in turn on SD
 crossed=0;
 for(i=0;i<60;i=i+1) begin from=$random&1; x=$random; side[0].w(0,from?32'hD:32'h1D); side[1].w(0,from?32'h19:32'h9);
  side[1].w(1,from?x:0); #100 side[0].w(1,from?0:x); both(1); side[0].r(2,m); side[1].r(2,n);
  ck(m===x&&n===x,"word on SD"); #60 ck(sd_oe==0&&sck,"lines released"); end
 ck(clash==0,"one driver per line"); side[0].w(0,2); side[1].w(0,2); #100 ck({soe,ck_oe,sd_oe}==0,"all off after reset"); done=1; end
endmodule

// CABLE=2: a chain of three, the faster clocks, and a wireless adapter's signals.
module cable_more(input go, output reg done, output reg [31:0] pass, output reg [31:0] fail);
reg rst=0;
wire [2:0] so, soe, ck_o, ck_oe, sd_o, sd_oe, irq;
wire sck = ck_oe[0] ? ck_o[0] : ck_oe[1] ? ck_o[1] : ck_oe[2] ? ck_o[2] : 1'b1;
wire sd  = sd_oe[0] ? sd_o[0] : sd_oe[1] ? sd_o[1] : sd_oe[2] ? sd_o[2] : 1'b1;
// The lines are slow: 40 ns of cable.
wire #40 sck_c = sck; wire #40 sd_c = sd; wire [2:0] si; reg adapter=0, asi=0; assign #40 si = {adapter?asi:so[1], so[0], 1'b0};
genvar g; generate for (g=0; g<3; g=g+1) begin : side
 reg clk=0, wr=0, rd=0; reg [4:0] a=0; reg [31:0] wd=0; wire [31:0] q;
 always #(5.0+g*0.13) clk=~clk;
 task w(input [4:0] ad, input [31:0] v); begin @(negedge clk) wr=1; a=ad; wd=v; @(negedge clk) wr=0; end endtask
 task r(input [4:0] ad, output [31:0] v); begin @(negedge clk) a=ad; rd=1; #1 v=q; @(negedge clk) rd=0; end endtask
 link_gba #(.CABLE(2)) p(.clk(clk),.reset_n(rst),.reg_wr(wr),.reg_rd(rd),.reg_addr(a),
  .reg_wdata(wd),.reg_rdata(q),.link_si_i(si[g]),.link_sck_i(g==2?sck:sck_c),.link_sd_i(g==2?sd:sd_c),
  .link_so_o(so[g]),.link_so_oe(soe[g]),.link_sck_o(ck_o[g]),.link_sck_oe(ck_oe[g]),
  .link_sd_o(sd_o[g]),.link_sd_oe(sd_oe[g]),.irq(irq[g]));
end endgenerate
task ck(input ok, input [8*40-1:0] n); if(ok) pass=pass+1; else begin fail=fail+1; $display("FAIL more: %0s @%0t",n,$time); end endtask
// A peer that samples 200 ns late.
reg [31:0] late; reg sck_l=1; always @(sck) sck_l <= #200 sck; always @(posedge sck_l) late={late[30:0],so[2]};
integer i,k,f; reg [31:0] x,m,n,o; time t, want;
initial begin done=0; pass=0; fail=0; wait(go); #100 rst=1; #100;
 side[2].w(0,32'h1); #50 side[2].r(0,m); ck(m[12],"says that it can");
 // Side 2 makes the clock. Its SI is low only when 1 and 0 both wait for a word.
 for(f=0;f<4;f=f+1) for(i=0;i<20;i=i+1) begin x=$random; k=i%3;
  side[2].w(0,32'hD|(k==2?32'h10:0)|f<<6);
  side[1].w(0,32'h29|(k==1?32'h10:0)); side[0].w(0,32'h29|(k==0?32'h10:0)); #100;
  side[2].r(0,m); ck(m[10],"nobody ready");
  side[1].w(1,k==1?x:0); #200 side[2].r(0,m); ck(m[10],"the first is not ready"); ck(so[1],"so neither the second");
  side[0].w(1,k==0?x:0); #200 side[2].r(0,m); ck(!m[10],"all ready");
  t=$time; side[2].w(1,k==2?x:0); wait(irq[2]); t=$time-t; #200 ck(&irq,"word finished everywhere");
  want=131300>>f; ck(t>want*96/100&&t<want*103/100,"clock");
  side[0].r(2,m); side[1].r(2,n); side[2].r(2,o); ck(m===x&&n===x&&o===x,"the same word everywhere"); #2100; ck(sd_oe==0,"SD released"); end
 // The adapter: reset, a word with the last bit held, then SO by hand.
 side[0].w(0,2); side[1].w(0,2); side[2].w(0,32'h205); #50 ck(sd_oe[2]&&sd_o[2],"SD high without a word");
 side[2].w(0,32'h405); #50 ck(!sd_oe[2]&&so[2]&&ck_oe[2]&&sck,"SD released, SO high");
 for(f=0;f<4;f=f+3) for(i=0;i<20;i=i+1) begin x={$random}&~32'h1|(i&1);
  side[2].w(1,x); wait(irq[2]); #250 ck(late===x,"a late peer gets the last bit"); #2000 ck(so[2],"SO high after a word");
  side[2].w(0,32'h505|f<<6); #30 ck(!so[2]&&sck,"SO low by hand"); #500; side[2].w(0,32'h405|f<<6); #30 ck(so[2]&&sck,"SO high by hand"); #100; end
 // The ready signals by hardware.
 adapter=1; side[2].w(0,2); side[2].w(0,32'hDC5); #50 ck(!so[2]&&soe[2],"SO low while waiting");
 for(i=0;i<20;i=i+1) begin asi=i&1; side[2].w(1,32'h5A5A0000|i); #60; side[2].r(0,m); while(m[21:16]!=0) side[2].r(0,m);
  asi=0; #300; ck(!irq[2]&&!so[2],"SO low after the word"); side[2].r(0,m); ck(m[13]&&!m[5]&&m[4],"no word before the signals are over");
  #($random&1023); ck(!so[2],"it waits for SI"); asi=1; #150 ck(so[2]&&!irq[2],"SO high"); #($random&4095); ck(so[2]&&!irq[2],"it waits for SI low");
  asi=0; #150 ck(!so[2]&&irq[2],"then the word"); ck(late===(32'h5A5A0000|i),"adapter got the word"); side[2].r(2,m); side[2].r(0,m); ck(!m[13]&&!m[5],"over"); end
 side[2].w(1,0); wait(ck_oe[2]&&!sck); #200000; side[2].r(0,m); ck(m[13]&&!m[5],"a silent adapter shows"); side[2].w(0,2); side[2].r(0,m); ck(!m[13],"reset ends it");
 side[2].w(0,2); #100 ck({soe,ck_oe,sd_oe}==0,"all off after reset"); done=1; end
endmodule
