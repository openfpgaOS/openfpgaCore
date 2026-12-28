// GPU colour/depth render cache (write-back, M10K-backed) between gpu_core's
// SDRAM master ports and the arbiter.  Enabled per target by
// INCLUDE_GPU_RENDER_CACHE (Pocket os30); see core_top.v for the barrier
// wiring.  Promoted from src/fpga/experimental/gpu_color_depth_cache_bram.sv
// (tools/experiments/sm64_cache_fit_20260922, sm64_cache_20260924).
//
// Coherence contract: the cache only sees GPU traffic.  gpu_core requests a
// flush (write back dirty lines, invalidate everything) before fence
// publication, display flips and clear commands, and on GPU_TEX_FLUSH; the
// wrapper also flushes when the GPU goes idle and reports busy until then.
// CPU writes to memory the GPU may have cached must follow the existing
// texture-cache rule (wait for idle/fence, or write GPU_TEX_FLUSH).
// Data + byte-valid/dirty masks use 40-bit simple-dual-port M10K banks.
// Banks are at most 2048 words; reads retain the original one-cycle latency.
// Four synchronous tag banks hold tags and dirty bounds. A miss initializes one line before
// accepting writes; reads fill directly. Cache words never reset globally.
// Dirty victims are written back without waiting for B (see "Posted
// writebacks" below); bus_reset_n clears only that tracking, so a GPU soft
// reset on reset_n cannot lose count of writes still completing downstream.
`default_nettype none
module gpu_color_depth_cache #(
    parameter ADDR_W = 32,
    parameter SET_BITS = 6,
    parameter WAYS = 4,
    parameter WORD_BITS = 4,
    // For a dedicated GPU physical-address bus, omit range decode and the
    // uncached-read path. Flush/idle still govern CPU ownership transfers.
    parameter CACHE_ALL = 0,
    parameter MAX_WRITE_WORDS = 8,
    // Preserve AW/W timing. Capture AR before its hot/tag/data lookup, using
    // existing addr/left registers; one extra cycle for overlapping reads.
    parameter REGISTER_READ_LOOKUP = 0,
    // Break address/posted-line compare -> downstream AR-valid timing.
    // Stable fill ownership makes a one-cycle-late B retirement conservative.
    parameter REGISTER_FILL_HAZARD = 0,
    // Speculate on hot0's data slot before AW is registered. A hot1-only
    // hit re-reads through existing W_WAIT; no live AW tag selects data RAM.
    // With unstaged reads, AR retains its original immediate hot-slot path.
    parameter SPECULATE_WRITE_HOT0 = 0
) (
    input wire clk, reset_n, bus_reset_n,
    input wire [ADDR_W-1:0] range0_lo, range0_hi, range1_lo, range1_hi,
    input wire write_no_allocate,
`ifdef INCLUDE_RC_FAST_CLEAR
    // Fast clear: fc_start with base and value, then fc_run for one clock per line of the region.
    input wire fc_start, fc_run,
`ifdef INCLUDE_RC_LARGE_CLEAR
    // Here fc_run says that fc_lines, the number of lines of the region, is complete. Both stay until fc_done.
    input wire [13:0] fc_lines,
`endif
    input wire [ADDR_W-1:0] fc_base_in,
    input wire [7:0] fc_value_in,
    output reg fc_done,
`endif
    input wire flush_req,
    output wire flush_done, busy, has_lines,
    input wire s_arvalid,
    output wire s_arready,
    input wire [ADDR_W-1:0] s_araddr,
    input wire [7:0] s_arlen,
    output reg s_rvalid,
    output reg [31:0] s_rdata,
    output reg s_rlast,
    input wire s_awvalid,
    output wire s_awready,
    input wire [ADDR_W-1:0] s_awaddr,
    input wire [7:0] s_awlen,
    input wire s_wvalid,
    output wire s_wready,
    input wire [31:0] s_wdata,
    input wire [3:0] s_wstrb,
    input wire s_wlast,
    output reg s_bvalid,
    output reg m_arvalid,
    input wire m_arready,
    output reg [ADDR_W-1:0] m_araddr,
    output reg [7:0] m_arlen,
    input wire m_rvalid,
    input wire [31:0] m_rdata,
    input wire m_rlast,
    output reg m_awvalid,
    input wire m_awready,
    output reg [ADDR_W-1:0] m_awaddr,
    output reg [7:0] m_awlen,
    output reg m_wvalid,
    input wire m_wready,
    output reg [31:0] m_wdata,
    output reg [3:0] m_wstrb,
    output reg m_wlast,
    input wire m_bvalid,
    output reg [31:0] hits, misses, writebacks,
    output reg protocol_error
);
localparam WORDS=1<<WORD_BITS, SETS=1<<SET_BITS, WAY_BITS=$clog2(WAYS);
localparam LINE_BITS=WORD_BITS+2, INDEX_BITS=SET_BITS+WAY_BITS;
localparam LINES=SETS*WAYS, DATA_BITS=INDEX_BITS+WORD_BITS;
localparam TAG_BITS=ADDR_W-LINE_BITS-SET_BITS;
localparam META_TAG=2+2*WORD_BITS;
// Power-of-two lanes make a variable way selection a shift. Quartus otherwise
// implements way * (tag width + bounds width) with three DSP multipliers.
localparam META_USED=TAG_BITS+META_TAG, META_BITS=1<<$clog2(META_USED);
localparam INIT=0, IDLE=1, LOOK_WAIT=2, LOOK=3, R_WAIT=4, R_WORD=5,
           W_WAIT=6, W_GET=7, ALLOC=8, WCLEAR=9, FILL_AR=10, FILL_R=11,
           WB_FIRST=14, WB_AW=15, WB_DATA=16,
           BY_AR=18, BY_R=19, BY_AW=20, BY_W=21, BY_B=22,
           MAINT_WAIT=23, MAINT=24, MAINT_DONE=25, R_ACCEPT=26, FILL_CHECK=27;
`ifdef INCLUDE_RC_FAST_CLEAR
localparam FC_BY=28, FC_BY2=29;
`endif
`ifdef INCLUDE_RC_WB_BUFFER
localparam MAINT_READ=17;
`elsif INCLUDE_RC_EARLY_FILL
`define RC_FILL_AHEAD       // the fill overtakes the old line within the one state machine
`endif
reg [4:0] state;
reg [ADDR_W-1:0] addr;
reg [8:0] left;
`ifdef INCLUDE_RC_FIRST_LEN
// Timing: length of the accepted burst. A whole bypass has not counted left down before BY_AR and BY_AW.
reg [7:0] first_len;
`endif
reg read_op, bypass_whole, maintenance, replacing_valid, fill_new;
reg [INDEX_BITS-1:0] walk, slot;
reg [INDEX_BITS:0] live_lines;
reg [WORD_BITS-1:0] beat, dirty_first, dirty_last, wb_pos, wb_last;
reg [TAG_BITS-1:0] victim_tag;
reg bounds_fresh;
reg fwd_stop;       // early restart reached a word the fill does not cover
`ifdef INCLUDE_RC_FILL_WRAP
reg [WORD_BITS-1:0] fill_last;      // the fill begins with the requested word and wraps in the line
`define RC_FILL_LAST fill_last
`else
`define RC_FILL_LAST WORD_BITS'(WORDS-1)
`endif
`ifdef INCLUDE_RC_WB_BUFFER
`elsif INCLUDE_RC_QUICK_CLEAR
// The groups of four words are cleared in the order last dirty group+1 ... last dirty group. clr is the group cleared last.
reg [WORD_BITS-3:0] clr;
wire [WORD_BITS-3:0] clr_next=clr+1'b1, clr_end=dirty_last[WORD_BITS-1:2];
wire clr_done=clr_next==clr_end;
// Behind the reader of a writeback: groups after the last dirty word or completely read. A line with the clear value waits for WCLEAR.
`ifdef RC_FILL_AHEAD
wire clr_free=!read_op && !clr_done && (clr_next>clr_end || clr_next<wb_pos[WORD_BITS-1:2]);
// Read miss on a dirty line: the fill is requested before the old line is written back.
reg wb_pending;     // the replaced line is dirty and has not left yet
reg fill_act;       // beats of a fill are still to come
reg fill_redo;      // a beat came before its old word had left: empty the line, then look the request up again
wire fill_early=fill_act && (state==WB_FIRST || state==WB_AW || state==WB_DATA);
wire fill_safe=!fill_redo && beat<wb_pos;
`else
wire clr_free=!clr_done && (clr_next>clr_end || clr_next<wb_pos[WORD_BITS-1:2]);
`endif
`endif
reg [WORD_BITS-1:0] current_first, current_last;
// Two recently used lines avoid a tag-RAM lookup on alternating color/depth
// accesses. Entries are invalidated on replacement and on maintenance entry.
reg hot0_valid, hot1_valid;
reg [ADDR_W-LINE_BITS-1:0] hot0_line, hot1_line;
reg [INDEX_BITS-1:0] hot0_slot, hot1_slot;
(* ramstyle = "M10K, no_rw_check" *) reg [WAY_BITS-1:0] victim [0:SETS-1];
reg [WAY_BITS-1:0] victim_q;
wire [SET_BITS-1:0] set_index=addr[LINE_BITS+:SET_BITS];
wire [WORD_BITS-1:0] word_index=addr[2+:WORD_BITS];
wire [TAG_BITS-1:0] tag=addr[LINE_BITS+SET_BITS+:TAG_BITS];
wire [ADDR_W-1:0] next_addr=addr+ADDR_W'(4);
wire same_line=(word_index!=WORD_BITS'(WORDS-1)) && cacheable(next_addr);
`ifdef INCLUDE_RC_WB_BUFFER
// Write-back buffer. The four data banks give four neighbouring words at once, so a replaced dirty line moves into small
// memories in four clocks while its miss goes on: the fill is requested, or the line is emptied right behind the copy. Both
// begin with the group of the requested word, which LOOK has read. The lines leave in the background, each as one burst.
// The last group is read in the clock behind FILL_AR at the latest: a fill's first word must not come in the clock right
// behind the one that took its request. The memory path needs far more.
//
// Ring of the bursts on their way to the SDRAM: from wb_head, whose answer comes next, to wb_tail, the next free entry.
// vb_wait: this line has not left the buffer yet, vb_send is the next one to leave. A posted bypass burst takes an entry, too.
// The Pocket arbiter lets reads overtake queued writes without address checks, so a fill waits while the ring holds its line.
// The ring compares signatures: they differ for any two lines of a set, two lines of different sets rarely share one.
`ifndef RC_WB_LINES
`define RC_WB_LINES 8
`endif
localparam WB_POST=`RC_WB_LINES, WB_PTR=$clog2(WB_POST), GRP_BITS=WORD_BITS-2;
function automatic [TAG_BITS-1:0] line_sign(input [TAG_BITS-1:0] t, input [SET_BITS-1:0] s);
    line_sign=t ^ TAG_BITS'({s,s});
endfunction
reg wb_pending;                         // the replaced line is dirty and has not been copied yet
reg [WB_POST-1:0] wb_valid, wb_cross, vb_wait;
reg [TAG_BITS-1:0] wb_sign [0:WB_POST-1];
reg [WB_PTR-1:0] wb_head, wb_tail, vb_send;
reg wb_full;                            // one clock late; entries are taken at least three clocks apart
wire wb_any=|wb_valid;
// Copy: the banks' outputs hold group cp_grp of the old line, cp_left more follow.
reg [GRP_BITS-1:0] cp_left, cp_grp;
wire cp_go=(state==ALLOC || state==WB_FIRST) && wb_pending && !wb_full;
wire vb_we=cp_go || cp_left!=0;
// Sender: the address of a line (vb_aw), then its words (vb_w). vb_q is the word on the channel, vb_pos the next one to
// read, vb_left the number of words behind the one on the channel.
(* ramstyle = "MLAB, no_rw_check" *) reg [ADDR_W-LINE_BITS+2*WORD_BITS-1:0] vb_head [0:WB_POST-1];
reg vb_aw, vb_w;
reg [ADDR_W-LINE_BITS-1:0] vb_line;
reg [WORD_BITS-1:0] vb_pos, vb_left;
reg [WB_PTR-1:0] vb_ent;
reg [35:0] vb_q;
wire vb_last=vb_left==0;
// A line leaves as soon as its last group is being stored and the channel is free, so an idle sender means an empty buffer.
wire vb_take=vb_wait[vb_send] && cp_left<=1 && !vb_aw && (!vb_w || (m_wready && vb_last));
wire vb_quiet=!vb_aw && !vb_w;          // the write channel is free for a bypass burst
// A line is emptied in the order of its copy. clr is the group emptied last.
reg [GRP_BITS-1:0] clr;
wire [GRP_BITS-1:0] clr_next=clr+1'b1;
wire clr_first=clr_next==word_index[WORD_BITS-1:2];
wire clr_done=clr_next+1'b1==word_index[WORD_BITS-1:2];
`endif

// Keep each data RAM at most 2048 words deep so its 40 bits pack into
// eight M10Ks. The registered bank selector follows the same read edge as
// the RAM address; selecting with live data_ra would misalign prefetches.
wire [39:0] data_q;
reg data_we;
`ifdef INCLUDE_RC_QUICK_CLEAR
reg data_wall;      // write four neighbouring words at once: data_wa[1:0] is ignored
`endif
reg [DATA_BITS-1:0] data_ra, data_wa;
reg [39:0] data_w;
genvar b;
generate if(DATA_BITS<=11) begin: data_single
    (* ramstyle = "M10K, no_rw_check" *) reg [39:0] data_mem [0:LINES*WORDS-1];
    reg [39:0] q;
    always @(posedge clk) begin
        if(data_we) data_mem[data_wa]<=data_w;
        q<=data_mem[data_ra];
`ifdef CACHE_POISON_COLLISIONS
        if(data_we && data_wa==data_ra) q<=~data_w;
`endif
    end
    assign data_q=q;
end else begin: data_banked
    localparam BANK_BITS=DATA_BITS-11, BANKS=1<<BANK_BITS;
    wire [39:0] bank_q [0:BANKS-1];
    reg [BANK_BITS-1:0] read_bank;
`ifdef INCLUDE_RC_QUICK_CLEAR
    // Neighbouring words lie in different banks.
    always @(posedge clk) read_bank<=data_ra[BANK_BITS-1:0];
    wire [10:0] bank_wa=data_wa[DATA_BITS-1:BANK_BITS], bank_ra=data_ra[DATA_BITS-1:BANK_BITS];
`else
    always @(posedge clk) read_bank<=data_ra[DATA_BITS-1:11];
`endif
    for(b=0;b<BANKS;b=b+1) begin: bank
        (* ramstyle = "M10K, no_rw_check" *) reg [39:0] data_mem [0:2047];
        reg [39:0] q;
`ifdef INCLUDE_RC_QUICK_CLEAR
        wire write_here=data_we && (data_wall || data_wa[BANK_BITS-1:0]==BANK_BITS'(b));
        always @(posedge clk) begin
            if(write_here) data_mem[bank_wa]<=data_w;
            q<=data_mem[bank_ra];
`ifdef CACHE_POISON_COLLISIONS
            if(write_here && bank_wa==bank_ra) q<=~data_w;
`endif
        end
`else
        wire write_here=data_we && data_wa[DATA_BITS-1:11]==BANK_BITS'(b);
        always @(posedge clk) begin
            if(write_here) data_mem[data_wa[10:0]]<=data_w;
            q<=data_mem[data_ra[10:0]];
`ifdef CACHE_POISON_COLLISIONS
            if(write_here && data_wa[10:0]==data_ra[10:0]) q<=~data_w;
`endif
        end
`endif
        assign bank_q[b]=q;
    end
    assign data_q=bank_q[read_bank];
`ifdef INCLUDE_RC_WB_BUFFER
    // One memory for all four banks: they have the same addresses.  Four words {dirty, data} per entry, WB_POST lines.
    (* ramstyle = "MLAB, no_rw_check" *) reg [4*36-1:0] vb_mem [0:WB_POST*(1<<GRP_BITS)-1];
    wire [4*36-1:0] vb_in={bank_q[3][39:36],bank_q[3][31:0],bank_q[2][39:36],bank_q[2][31:0],
                           bank_q[1][39:36],bank_q[1][31:0],bank_q[0][39:36],bank_q[0][31:0]};
    always @(posedge clk) if(vb_we) vb_mem[{wb_tail,cp_grp}]<=vb_in;
    wire [4*36-1:0] vb_row=vb_mem[{vb_ent,vb_pos[WORD_BITS-1:2]}];
    always @(posedge clk) if(vb_aw || m_wready) vb_q<=vb_row[36*vb_pos[1:0] +: 36];
`endif
end endgenerate
wire [3:0] word_valid=data_q[35:32], word_dirty=data_q[39:36];
reg meta_we;
reg [INDEX_BITS-1:0] meta_wa;
reg [META_BITS-1:0] meta_w;
// Start the synchronous lookup with the accepted request, before addr is
// registered. The selected data word is fetched during LOOK below.
`ifdef INCLUDE_WRITE_FLOW
// The last word of a write burst is stored in this clock: the next request is taken at the same edge.
wire last_beat=((state==W_GET) || (SPECULATE_WRITE_HOT0 && state==W_WAIT && s_wstrb==4'hf)) && s_wvalid && left==1;
wire take=state==IDLE || last_beat;
wire [ADDR_W-1:0] lookup_addr=take ? s_awaddr : addr;
`ifndef SYNTHESIS
initial if(!REGISTER_READ_LOOKUP || !CACHE_ALL) $fatal(1, "INCLUDE_WRITE_FLOW needs REGISTER_READ_LOOKUP and CACHE_ALL");
`endif
`else
wire [ADDR_W-1:0] lookup_addr=state==IDLE
    ? (REGISTER_READ_LOOKUP ? s_awaddr : (s_awvalid ? s_awaddr : s_araddr)) : addr;
`endif
wire [SET_BITS-1:0] meta_ra=maintenance ? walk[INDEX_BITS-1:WAY_BITS]
                                      : lookup_addr[LINE_BITS+:SET_BITS];
// Replacement metadata shares the tag lookup's registered read address.
// INIT/ALLOC writes are never consumed by LOOK on the following cycle, so
// mixed-port read-during-write remains unowned, just as for the tag banks.
wire victim_we=reset_n && ((state==INIT && walk[WAY_BITS-1:0]==0) || state==ALLOC);
wire [SET_BITS-1:0] victim_wa=state==INIT ? walk[INDEX_BITS-1:WAY_BITS] : set_index;
wire [WAY_BITS-1:0] victim_w=state==INIT ? {WAY_BITS{1'b0}} : slot[WAY_BITS-1:0]+1'b1;
always @(posedge clk) begin
    if(victim_we) victim[victim_wa]<=victim_w;
    victim_q<=victim[meta_ra];
`ifdef CACHE_POISON_COLLISIONS
    if(victim_we && victim_wa==meta_ra) victim_q<=~victim_w;
`endif
end
wire [WAYS*META_BITS-1:0] meta_q;
wire hot0_hit=hot0_valid && hot0_line==lookup_addr[ADDR_W-1:LINE_BITS];
wire hot1_hit=hot1_valid && hot1_line==lookup_addr[ADDR_W-1:LINE_BITS];
wire [INDEX_BITS-1:0] hot_slot=hot0_hit ? hot0_slot : hot1_slot;
`ifdef INCLUDE_SHORT_PATHS
// A write accept in IDLE owns s_awaddr, every later state owns addr. Separate compares keep the live AW address out of
// the register inputs of the later states; the shared lookup mux only serves the read accept without REGISTER_READ_LOOKUP.
wire hot0_aw=hot0_valid && hot0_line==s_awaddr[ADDR_W-1:LINE_BITS];
wire hot1_aw=hot1_valid && hot1_line==s_awaddr[ADDR_W-1:LINE_BITS];
`ifdef INCLUDE_SHORT_PATHS2
// Only used in R_ACCEPT, the cycle after IDLE took s_araddr. The hot lines do not change in an IDLE cycle that accepts a read.
reg hot0_ad, hot1_ad;
always @(posedge clk) begin
    hot0_ad<=hot0_valid && hot0_line==s_araddr[ADDR_W-1:LINE_BITS];
    hot1_ad<=hot1_valid && hot1_line==s_araddr[ADDR_W-1:LINE_BITS];
end
`else
wire hot0_ad=hot0_valid && hot0_line==addr[ADDR_W-1:LINE_BITS];
wire hot1_ad=hot1_valid && hot1_line==addr[ADDR_W-1:LINE_BITS];
`endif
`elsif INCLUDE_FASTPATH
wire hot0_aw=hot0_hit, hot1_aw=hot1_hit;
wire hot0_ad=hot0_hit, hot1_ad=hot1_hit;
`endif
`ifdef INCLUDE_FASTPATH
`ifdef VERILATOR
always @(posedge clk) if(reset_n) begin
    if(state==IDLE && s_awvalid && (hot0_aw!=hot0_hit || hot1_aw!=hot1_hit)) $fatal(1, "MISMATCH hot aw");
    if(state==R_ACCEPT && (hot0_ad!=hot0_hit || hot1_ad!=hot1_hit)) $fatal(1, "MISMATCH hot ad");
end
`endif
`endif
wire [META_BITS-1:0] active_meta=meta_q[slot[WAY_BITS-1:0]*META_BITS+:META_BITS];
wire old_dirty=bounds_fresh ? active_meta[1] : 1'b1;
wire [WORD_BITS-1:0] old_first=bounds_fresh ? active_meta[2+:WORD_BITS] : current_first;
wire [WORD_BITS-1:0] old_last=bounds_fresh ? active_meta[2+WORD_BITS+:WORD_BITS] : current_last;
wire [WORD_BITS-1:0] new_first=(!old_dirty || word_index<old_first) ? word_index : old_first;
wire [WORD_BITS-1:0] new_last=(!old_dirty || word_index>old_last) ? word_index : old_last;
genvar w;
generate for(w=0;w<WAYS;w=w+1) begin: tag_bank
    (* ramstyle = "M10K, no_rw_check" *) reg [META_BITS-1:0] mem [0:SETS-1];
    reg [META_BITS-1:0] q;
    always @(posedge clk) begin
        if(meta_we && meta_wa[WAY_BITS-1:0]==WAY_BITS'(w))
            mem[meta_wa[INDEX_BITS-1:WAY_BITS]]<=meta_w;
        q<=mem[meta_ra];
`ifdef CACHE_POISON_COLLISIONS
        if(meta_we && meta_wa[WAY_BITS-1:0]==WAY_BITS'(w)
           && meta_wa[INDEX_BITS-1:WAY_BITS]==meta_ra) q<=~meta_w;
`endif
    end
    assign meta_q[w*META_BITS+:META_BITS]=q;
end endgenerate
wire [META_BITS-1:0] walk_meta=meta_q[walk[WAY_BITS-1:0]*META_BITS+:META_BITS];
`ifdef INCLUDE_RC_FAST_CLEAR
// One bit per line of the cleared region: the SDRAM does not have the clear value yet. addr is stable from the state
// after its acceptance until the miss is served: fc_off is ready one clock later, fc_hit two clocks later, that is in
// ALLOC for reads (REGISTER_READ_LOOKUP only) and in WCLEAR for all. The walk writes all bits, so none survives from an
// older region.
generate if(!REGISTER_READ_LOOKUP) begin: fc_config
    fast_clear_needs_REGISTER_READ_LOOKUP error();
end endgenerate
`ifdef INCLUDE_RC_LARGE_CLEAR
// 10,240 lines in one M10K: line n of the region is bit n/2048 of word n%2048.
localparam FC_BITS=11, FC_COLS=5;
(* ramstyle = "M10K, no_rw_check" *) reg [FC_COLS-1:0] fc_mem [0:(1<<FC_BITS)-1];
reg fc_on, fc_walk, fc_part;
reg [FC_COLS-1:0] fc_q, fc_sel, fc_set;
reg [ADDR_W-LINE_BITS-1:0] fc_base, fc_off;
reg [FC_BITS-1:0] fc_idx;
reg [7:0] fc_value;
wire fc_near=fc_off[ADDR_W-LINE_BITS-1:FC_BITS]<(ADDR_W-LINE_BITS-FC_BITS)'(FC_COLS);
`else
localparam FC_BITS=12;
(* ramstyle = "M10K, no_rw_check" *) reg fc_mem [0:(1<<FC_BITS)-1];
reg fc_on, fc_walk, fc_q, fc_in;
reg [ADDR_W-LINE_BITS-1:0] fc_base, fc_off;
reg [FC_BITS-1:0] fc_idx;
reg [7:0] fc_value;
wire fc_near=fc_off[ADDR_W-LINE_BITS-1:FC_BITS]==0;
`endif
// A burst of up to one line that starts in the line before the region may end inside it.
`ifdef INCLUDE_RC_FIRST_LEN
wire fc_touch=fc_near || &fc_off || first_len>=8'(WORDS);
`else
wire fc_touch=fc_near || &fc_off || left>9'(WORDS);
`endif
`ifdef INCLUDE_RC_LARGE_CLEAR
wire fc_hit=|(fc_q & fc_sel);
`else
wire fc_hit=fc_in && fc_q;
`endif
`ifdef INCLUDE_RC_QUICK_CLEAR
wire fc_take=state==WCLEAR && fc_hit && clr_done;
`else
wire fc_take=state==WCLEAR && fc_hit && beat==WORD_BITS'(WORDS-1);
`endif
wire fc_we=fc_walk || fc_take;
wire [FC_BITS-1:0] fc_wa=fc_walk ? fc_idx : fc_off[FC_BITS-1:0];
`ifdef INCLUDE_RC_LARGE_CLEAR
// The columns below fc_lines/2048 are set in all words, the next one in the first fc_lines%2048 words. A line that is taken
// clears its own bit in the word that was read for it.
always @* for(int c=0;c<FC_COLS;c++)
    fc_set[c]=3'(c)<fc_lines[13:FC_BITS] || (3'(c)==fc_lines[13:FC_BITS] && fc_part);
always @(posedge clk) begin
    if(fc_we) fc_mem[fc_wa]<=fc_walk ? fc_set : fc_q & ~fc_sel;
    fc_q<=fc_mem[fc_off[FC_BITS-1:0]];
`ifdef CACHE_POISON_COLLISIONS
    if(fc_we && fc_wa==fc_off[FC_BITS-1:0]) fc_q<=~(fc_walk ? fc_set : fc_q & ~fc_sel);
`endif
    fc_off<=addr[ADDR_W-1:LINE_BITS]-fc_base;
    for(int c=0;c<FC_COLS;c++)
        fc_sel[c]<=fc_on && fc_off[ADDR_W-LINE_BITS-1:FC_BITS]==(ADDR_W-LINE_BITS-FC_BITS)'(c);
    fc_done<=fc_walk && (&fc_idx);
    if(fc_start) begin fc_base<=fc_base_in[ADDR_W-1:LINE_BITS]; fc_value<=fc_value_in; fc_idx<=0; end
    else if(fc_walk) fc_idx<=fc_idx+1'b1;
    if(!fc_walk) fc_part<=fc_lines[FC_BITS-1:0]!=0;
    else if(fc_idx+1'b1==fc_lines[FC_BITS-1:0]) fc_part<=0;
    if(!reset_n) begin fc_on<=0; fc_walk<=0; end
    else begin
        if(fc_start) fc_on<=1;
        fc_walk<=fc_run && !fc_done && !(fc_walk && (&fc_idx));
    end
end
`else
always @(posedge clk) begin
    if(fc_we) fc_mem[fc_wa]<=fc_walk && fc_run;
    fc_q<=fc_mem[fc_off[FC_BITS-1:0]];
`ifdef CACHE_POISON_COLLISIONS
    if(fc_we && fc_wa==fc_off[FC_BITS-1:0]) fc_q<=~(fc_walk && fc_run);
`endif
    fc_off<=addr[ADDR_W-1:LINE_BITS]-fc_base;
    fc_in<=fc_on && fc_near;
    fc_done<=fc_walk && fc_idx=={FC_BITS{1'b1}};
    if(fc_start) begin fc_base<=fc_base_in[ADDR_W-1:LINE_BITS]; fc_value<=fc_value_in; fc_idx<=0; end
    else if(fc_walk) fc_idx<=fc_idx+1'b1;
    if(!reset_n) begin fc_on<=0; fc_walk<=0; end
    else if(fc_start) begin fc_on<=1; fc_walk<=1; end
    else if(fc_idx=={FC_BITS{1'b1}}) fc_walk<=0;
end
`endif
`endif
`ifdef INCLUDE_RC_WB_BUFFER
`elsif INCLUDE_RC_QUICK_CLEAR
`ifdef INCLUDE_RC_FAST_CLEAR
wire clr_go=clr_free && !fc_hit;
`else
wire clr_go=clr_free;
`endif
`endif
reg hit, empty;
reg [INDEX_BITS-1:0] selected;
reg [META_BITS-1:0] selected_meta;
always @* begin
    hit=0; empty=0;
    selected={set_index,victim_q};
    selected_meta=meta_q[victim_q*META_BITS+:META_BITS];
    for(integer i=0;i<WAYS;i=i+1) begin
        if(!meta_q[i*META_BITS] && !empty) begin
            empty=1;
            selected={set_index,WAY_BITS'(i)};
            selected_meta=meta_q[i*META_BITS+:META_BITS];
        end
    end
    for(integer i=0;i<WAYS;i=i+1) begin
        if(meta_q[i*META_BITS] && meta_q[i*META_BITS+META_TAG+:TAG_BITS]==tag) begin
            hit=1; selected={set_index,WAY_BITS'(i)};
            selected_meta=meta_q[i*META_BITS+:META_BITS];
        end
    end
end

function automatic cacheable(input [ADDR_W-1:0] a);
    cacheable=CACHE_ALL || (a>=range0_lo && a<range0_hi) || (a>=range1_lo && a<range1_hi);
endfunction
function automatic overlaps(input [ADDR_W-1:0] a,input [7:0] len);
    reg [ADDR_W:0] finish;
    begin
        finish={1'b0,a}+((ADDR_W+1)'(len)+1)*4;
        overlaps=CACHE_ALL || (range0_lo<range0_hi && a<range0_hi && finish>{1'b0,range0_lo})
              || (range1_lo<range1_hi && a<range1_hi && finish>{1'b0,range1_lo});
    end
endfunction
`ifdef INCLUDE_WQ_LINES
`define RC_BURST_WORDS WORDS            // the arbiter takes a whole line as one burst
`else
`define RC_BURST_WORDS MAX_WRITE_WORDS
`endif
function automatic [WORD_BITS-1:0] chunk_end(input [WORD_BITS-1:0] first,last);
    if (`RC_BURST_WORDS<WORDS && ((WORD_BITS+1)'(last)-(WORD_BITS+1)'(first))>=(WORD_BITS+1)'(`RC_BURST_WORDS))
        chunk_end=first+WORD_BITS'(`RC_BURST_WORDS-1);
    else chunk_end=last;
endfunction

// Posted writes: a victim's W beats leave and the line is refilled while its
// B is still pending, instead of stalling the waiting GPU read for a full
// SDRAM write commit (os30 SM64: ~20% of GPU cycles).  Bypass write bursts of
// at most one line (clears, uncached words) are posted the same way and get
// their upstream B at once.  The Pocket arbiter lets reads overtake queued
// writes without address checks, so a fill of a line with a posted write in
// flight waits for it.  Bypass reads and longer bypass bursts wait until none
// is pending, which also keeps every B unambiguous (B returns in order).  busy
// and flush_done cover posted writes, so barriers still mean "in SDRAM".
`ifdef INCLUDE_RC_WB_BUFFER
// cur_sign belongs to the address of the clock before. addr reaches its line at least two clocks before FILL_AR.
reg [TAG_BITS-1:0] cur_sign;
reg fill_hazard, fill_blocked;
always @* begin
    fill_hazard=|(wb_valid & wb_cross);     // a bypass burst over two lines: every fill waits
    for(integer i=0;i<WB_POST;i=i+1) if(wb_valid[i] && wb_sign[i]==cur_sign) fill_hazard=1;
end
always @(posedge clk) begin
    cur_sign<=line_sign(tag,set_index);
    fill_blocked<=fill_hazard;
end
`else
localparam WB_POST=4, WB_PTR=$clog2(WB_POST);
reg [WB_POST-1:0] wb_valid, wb_cross;   // cross: the burst also covers line+1
reg [ADDR_W-LINE_BITS-1:0] wb_line [0:WB_POST-1];
reg [WB_PTR-1:0] wb_head, wb_tail;
wire wb_any=|wb_valid, wb_full=&wb_valid;
`ifdef INCLUDE_SHORT_PATHS2
wire [ADDR_W-LINE_BITS-1:0] cur_line=addr[ADDR_W-1:LINE_BITS];
reg [ADDR_W-LINE_BITS-1:0] prev_line;   // addr is stable for a cycle before FILL_CHECK and FILL_AR
always @(posedge clk) prev_line<=cur_line-1'b1;
`ifdef VERILATOR
always @(posedge clk) if(reset_n && (state==FILL_CHECK || state==FILL_AR) && prev_line!=cur_line-1'b1)
    $fatal(1, "MISMATCH prev_line");
`endif
`else
wire [ADDR_W-LINE_BITS-1:0] cur_line=addr[ADDR_W-1:LINE_BITS], prev_line=cur_line-1'b1;
`endif
reg fill_hazard;
reg fill_hazard_r;
wire fill_blocked=REGISTER_FILL_HAZARD ? fill_hazard_r : fill_hazard;
// FILL_CHECK is visited on both fill entrances before AR can become valid.
// During FILL_CHECK/FILL_AR addr cannot change and no downstream AW is
// generated, so posted hazards can only disappear as B responses retire.
always @(posedge clk) begin
    if(!reset_n) fill_hazard_r<=1'b1;
    else if(state==FILL_CHECK || state==FILL_AR) fill_hazard_r<=fill_hazard;
end
always @* begin
    fill_hazard=0;
    for(integer i=0;i<WB_POST;i=i+1)
        if(wb_valid[i] && (wb_line[i]==cur_line || (wb_cross[i] && wb_line[i]==prev_line)))
            fill_hazard=1;
end
`endif
// A bypass burst is posted when it spans at most one line's worth of words.
wire [8:0] by_len=bypass_whole ? left : 9'd1;
`ifdef INCLUDE_RC_FIRST_LEN
wire [7:0] by_len1=bypass_whole ? first_len : 8'd0;     // by_len-1
wire by_post=by_len1<8'(WORDS);
wire by_cross=(9'(word_index)+9'(by_len1))>=9'(WORDS);
`define RC_BY_LEN1 by_len1
`ifdef VERILATOR
always @(posedge clk) if(reset_n && (state==BY_AR || state==BY_AW || state==FC_BY2) && by_len1!=8'(by_len-9'd1)) $fatal(1, "MISMATCH first_len");
`endif
`else
wire by_post=by_len<=9'(WORDS);
wire by_cross=(9'(word_index)+by_len-9'd1)>=9'(WORDS);
`define RC_BY_LEN1 bypass_whole ? 8'(left-1) : 0
`endif
reg by_posted;
// Early restart: forward the current requested word while its fill beat lands.
`ifdef RC_FILL_AHEAD
wire fwd_now=((state==FILL_R && !fill_redo) || (fill_early && fill_safe)) && m_rvalid && left!=0 && !fwd_stop && beat==word_index;
// Room for the two bursts of a whole line among the posted writes, so also in the write queue behind them.
wire [WB_PTR-1:0] wb_tail_1=wb_tail+1'b1;
wire wb_room=!wb_valid[wb_tail] && !wb_valid[wb_tail_1];
wire early_ok=wb_room;   // room for both groups of the old line: the fill may go first
`else
wire fwd_now=state==FILL_R && m_rvalid && left!=0 && !fwd_stop && beat==word_index;
`endif
`ifdef INCLUDE_RC_WB_BUFFER
wire by_push=state==BY_AW && vb_quiet && by_post && !wb_full && m_awready;       // the buffer is empty: vb_send==wb_tail
always @(posedge clk) begin
    wb_full<=&wb_valid;
    cp_grp<=vb_we ? cp_grp+1'b1 : word_index[WORD_BITS-1:2];
    if(cp_go) vb_head[wb_tail]<={victim_tag,slot[INDEX_BITS-1:WAY_BITS],dirty_first,WORD_BITS'(dirty_last-dirty_first)};
    if(cp_go || by_push) begin
        wb_sign[wb_tail]<=state==BY_AW ? line_sign(tag,set_index) : line_sign(victim_tag,slot[INDEX_BITS-1:WAY_BITS]);
        wb_cross[wb_tail]<=state==BY_AW && by_cross;
    end
    if(vb_take) begin {vb_line,vb_pos,vb_left}<=vb_head[vb_send]; vb_ent<=vb_send; end
    else if((vb_aw && m_awready) || (vb_w && m_wready)) begin vb_pos<=vb_pos+1'b1; if(vb_w) vb_left<=vb_left-1'b1; end
    if(!bus_reset_n) begin
        wb_valid<=0; wb_head<=0; wb_tail<=0; wb_full<=0; vb_wait<=0; vb_send<=0; vb_aw<=0; vb_w<=0; cp_left<=0;
    end else begin
        cp_left<=cp_go ? {GRP_BITS{1'b1}} : cp_left!=0 ? cp_left-1'b1 : cp_left;
        if(cp_go || by_push) wb_valid[wb_tail]<=1;
        if(cp_go) vb_wait[wb_tail]<=1;
        if(by_push || cp_left==1) wb_tail<=wb_tail+1'b1;
        if(vb_take) vb_wait[vb_send]<=0;
        if(by_push || vb_take) vb_send<=vb_send+1'b1;
        if(vb_take) vb_aw<=1; else if(m_awready) vb_aw<=0;
        if(vb_aw && m_awready) vb_w<=1; else if(m_wready && vb_last) vb_w<=0;
        if(m_bvalid && wb_valid[wb_head]) begin wb_valid[wb_head]<=0; wb_head<=wb_head+1'b1; end
    end
end
`ifdef VERILATOR
always @(posedge clk) if(bus_reset_n) begin
    if(by_push && (vb_send!=wb_tail || cp_left!=0 || vb_wait!=0)) $fatal(1, "MISMATCH bypass burst with buffered lines");
    if(vb_we && (vb_aw || vb_w) && vb_ent==wb_tail) $fatal(1, "MISMATCH copy into the line that leaves");
    if((cp_go || by_push) && wb_valid[wb_tail]) $fatal(1, "MISMATCH ring entry in use");
    if(cp_go && cp_left!=0) $fatal(1, "MISMATCH two copies at once");
    // The arriving word's group, counted from the first group of the copy, must be stored already or be stored now.
    if(m_rvalid && cp_left!=0 && 4'(GRP_BITS'(beat[WORD_BITS-1:2]-cp_grp-cp_left))+4'(cp_left)>4'd4)
        $fatal(1, "MISMATCH a fill overtakes the copy of the old line");
end
`endif
`else
always @(posedge clk) begin
    if(!bus_reset_n) begin
        wb_valid<=0; wb_head<=0; wb_tail<=0;
    end else begin
        if(m_awvalid && m_awready && (state==WB_AW || (state==BY_AW && by_post))) begin
            wb_valid[wb_tail]<=1; wb_cross[wb_tail]<=state==BY_AW && by_cross;
            wb_line[wb_tail]<=state==WB_AW ? {victim_tag,slot[INDEX_BITS-1:WAY_BITS]} : cur_line;
            wb_tail<=wb_tail+1'b1;
        end
        if(m_bvalid && wb_valid[wb_head]) begin
            wb_valid[wb_head]<=0; wb_head<=wb_head+1'b1;
        end
    end
end
`endif

assign has_lines=(live_lines!=0);
assign busy=(state!=IDLE && state!=MAINT_DONE) || wb_any;
assign flush_done=state==MAINT_DONE && !wb_any;
`ifdef INCLUDE_WRITE_FLOW
assign s_awready=take && !flush_req && !s_arvalid;
assign s_arready=take && !flush_req;
`elsif INCLUDE_RC_READ_FIRST
assign s_awready=state==IDLE && !flush_req && !s_arvalid;
assign s_arready=state==IDLE && !flush_req;
`else
assign s_awready=state==IDLE && !flush_req;
assign s_arready=state==IDLE && !flush_req && !s_awvalid;
`endif
// A full word replaces all 40 data/valid/dirty bits. W_WAIT already
// owns its slot and metadata, so its stale data_q is irrelevant for this beat.
wire write_get=(state==W_GET) || (SPECULATE_WRITE_HOT0 && state==W_WAIT && s_wstrb==4'hf);
assign s_wready=write_get || (state==BY_W && m_wready);

always @* begin
    m_arvalid=0; m_araddr=addr; m_arlen=0;
    m_awvalid=0; m_awaddr=addr; m_awlen=0;
    m_wvalid=0; m_wdata=s_wdata; m_wstrb=s_wstrb; m_wlast=left==1;
    case(state)
        FILL_AR: begin
`ifdef INCLUDE_RC_FILL_WRAP
            m_arvalid=!fill_blocked; m_araddr={addr[ADDR_W-1:2],2'b01};     // bit 0: the memory path wraps
`else
            m_arvalid=!fill_blocked; m_araddr={addr[ADDR_W-1:LINE_BITS],{LINE_BITS{1'b0}}};
`endif
            m_arlen=8'(WORDS-1);
        end
        BY_AR: begin m_arvalid=!wb_any; m_arlen=`RC_BY_LEN1; end
`ifdef INCLUDE_RC_WB_BUFFER
        BY_AW: begin m_awvalid=vb_quiet && (by_post ? !wb_full : !wb_any); m_awlen=`RC_BY_LEN1; end
        BY_W: begin m_wvalid=s_wvalid; m_wlast=bypass_whole ? left==1 : 1'b1; end
`else
        BY_AW: begin m_awvalid=by_post ? !wb_full : !wb_any; m_awlen=`RC_BY_LEN1; end
        BY_W: begin m_wvalid=s_wvalid; m_wlast=bypass_whole ? left==1 : 1'b1; end
        WB_AW: begin
            m_awvalid=!wb_full;
            m_awaddr={victim_tag,slot[INDEX_BITS-1:WAY_BITS],wb_pos,2'b00};
            m_awlen=8'(wb_last-wb_pos);
        end
        WB_DATA: begin
            m_wvalid=1; m_wdata=data_q[31:0]; m_wstrb=word_dirty; m_wlast=wb_pos==wb_last;
        end
`endif
        default: ;
    endcase
`ifdef INCLUDE_RC_WB_BUFFER
    if(vb_aw) begin m_awvalid=1; m_awaddr={vb_line,vb_pos,2'b00}; m_awlen=8'(vb_left); end
    if(vb_w) begin m_wvalid=1; m_wdata=vb_q[31:0]; m_wstrb=vb_q[35:32]; m_wlast=vb_last; end
`endif
end

// Only this mux writes each storage array; RAM inference must not depend on
// proving mutually exclusive assignments scattered through the control FSM.
always @* begin
    data_we=0; data_wa={slot,word_index}; data_w=data_q;
`ifdef INCLUDE_RC_QUICK_CLEAR
    data_wall=0;
`endif
    data_ra={slot,word_index};
    meta_we=0; meta_wa=slot; meta_w=0;
    case(state)
        INIT: begin meta_we=reset_n; meta_wa=walk; end
        IDLE: data_ra={(SPECULATE_WRITE_HOT0 && (REGISTER_READ_LOOKUP || s_awvalid))
                       ? hot0_slot : hot_slot,lookup_addr[2+:WORD_BITS]};
        // R_ACCEPT owns addr. Do not route the live IDLE address mux
        // through this RAM input: hot_slot is equivalent in this state,
        // but includes an otherwise unowned upstream AW tag comparison.
`ifdef INCLUDE_SHORT_PATHS2
        R_ACCEPT: data_ra={hot0_ad ? hot0_slot : hot1_slot,word_index};
`else
        R_ACCEPT: data_ra={(hot0_valid && hot0_line==addr[ADDR_W-1:LINE_BITS])
                           ? hot0_slot : hot1_slot,word_index};
`endif
        LOOK: data_ra={selected,word_index};
        ALLOC: begin meta_we=1; meta_w={tag,{(2*WORD_BITS){1'b0}},2'b01}; end
`ifdef INCLUDE_RC_FAST_CLEAR
        WCLEAR: begin
            // A cleared line becomes valid and dirty as a whole: the SDRAM still has older data everywhere.
`ifdef INCLUDE_RC_QUICK_CLEAR
            data_we=1; data_wall=1; data_wa={slot,clr_next,2'b00}; data_w=fc_hit ? {8'hff,{4{fc_value}}} : 40'd0;
            // Written once, in the first of four clocks, so that W_WAIT reads the new bounds without a collision.
`ifdef INCLUDE_RC_WB_BUFFER
            if(fc_hit && clr_first) begin meta_we=1; meta_w={tag,{WORD_BITS{1'b1}},{WORD_BITS{1'b0}},2'b11}; end
`else
            if(fc_hit && clr==clr_end) begin meta_we=1; meta_w={tag,{WORD_BITS{1'b1}},{WORD_BITS{1'b0}},2'b11}; end
`endif
`else
            data_we=1; data_wa={slot,beat}; data_w=fc_hit ? {8'hff,{4{fc_value}}} : 40'd0;
            // Written once, in the first clock, so that W_WAIT reads the new bounds without a collision.
            if(fc_hit && beat==0) begin meta_we=1; meta_w={tag,{WORD_BITS{1'b1}},{WORD_BITS{1'b0}},2'b11}; end
`endif
        end
`else
`ifdef INCLUDE_RC_QUICK_CLEAR
        WCLEAR: begin data_we=1; data_wall=1; data_wa={slot,clr_next,2'b00}; data_w=0; end
`else
        WCLEAR: begin data_we=1; data_wa={slot,beat}; data_w=0; end
`endif
`endif
        W_WAIT, W_GET: begin
            if(write_get && s_wvalid) begin
                data_we=1;
                data_w[39:36]=word_dirty|s_wstrb;
                data_w[35:32]=word_valid|s_wstrb;
                for(integer b=0;b<4;b=b+1) if(s_wstrb[b])
                    data_w[b*8+:8]=s_wdata[b*8+:8];
                if(s_wstrb!=0) begin meta_we=1; meta_w={tag,new_last,new_first,2'b11}; end
                if(left!=1 && same_line) data_ra={slot,word_index+WORD_BITS'(1)};
`ifdef INCLUDE_WRITE_FLOW
                if(left==1) data_ra={hot0_slot,s_awaddr[2+:WORD_BITS]};
`endif
            end
        end
// An invalid word enters FILL_CHECK/FILL_AR, which do not consume
        // this speculative read. FILL_AR fetches word zero before FILL_R
        // can merge any data. Keep validity in the response/FSM decision,
        // but remove the RAM-output feedback from next-word read address.
        R_WORD: if(left!=1 && same_line)
            data_ra={slot,word_index+WORD_BITS'(1)};
`ifndef INCLUDE_RC_FILL_WRAP
        FILL_AR: data_ra={slot,{WORD_BITS{1'b0}}};
`endif
        FILL_R: begin
            data_ra={slot,beat};
            if(m_rvalid) begin
                data_we=1; data_wa={slot,beat};
                data_w[39:36]=fill_new ? 4'd0 : word_dirty;
                data_w[35:32]=4'hf;
                for(integer b=0;b<4;b=b+1) if(fill_new || !word_valid[b])
                    data_w[b*8+:8]=m_rdata[b*8+:8];
                data_ra={slot,beat+WORD_BITS'(1)};
            end
        end
`ifdef INCLUDE_RC_WB_BUFFER
        WB_FIRST: meta_we=!wb_full;             // maintenance: the line is empty as soon as its copy has begun
`else
`ifdef RC_FILL_AHEAD
        WB_FIRST: begin
            data_ra={slot,dirty_first};
            data_we=fill_act && m_rvalid && fill_safe; data_wa={slot,beat}; data_w={8'h0f,m_rdata};
        end
`else
        WB_FIRST: data_ra={slot,dirty_first};
`endif
`ifdef INCLUDE_RC_QUICK_CLEAR
        // The writes are harmless for a line with the clear value: WCLEAR writes it again.
`ifdef RC_FILL_AHEAD
        WB_AW: begin
            data_ra={slot,wb_pos};
            if(fill_act) begin data_we=m_rvalid && fill_safe; data_wa={slot,beat}; data_w={8'h0f,m_rdata}; end
            else begin data_we=clr_free; data_wall=1; data_wa={slot,clr_next,2'b00}; data_w=0; end
        end
`else
        WB_AW: begin data_ra={slot,wb_pos}; data_we=clr_free; data_wall=1; data_wa={slot,clr_next,2'b00}; data_w=0; end
`endif
`else
        WB_AW: data_ra={slot,wb_pos};
`endif
        WB_DATA: begin
`ifdef RC_FILL_AHEAD
            if(fill_act) begin data_we=m_rvalid && fill_safe; data_wa={slot,beat}; data_w={8'h0f,m_rdata}; end
            else begin data_we=clr_free; data_wall=1; data_wa={slot,clr_next,2'b00}; data_w=0; end
`elsif INCLUDE_RC_QUICK_CLEAR
            data_we=clr_free; data_wall=1; data_wa={slot,clr_next,2'b00}; data_w=0;
`endif
            data_ra={slot,wb_pos};
            if(m_wready && wb_pos!=wb_last) data_ra={slot,wb_pos+WORD_BITS'(1)};
        end
`endif
        MAINT: if(!walk_meta[1] || !walk_meta[0]) begin meta_we=1; meta_wa=walk; end
        default: ;
    endcase
`ifdef INCLUDE_RC_WB_BUFFER
    if(vb_we) data_ra={slot,GRP_BITS'(cp_grp+1'b1),2'b00};      // the next group of the old line
`else
    if(state==WB_DATA && m_wready && wb_pos==wb_last && wb_last==dirty_last && maintenance) begin
        meta_we=1; meta_wa=walk; meta_w=0;
    end
`endif
end

always @(posedge clk) begin
`ifdef INCLUDE_DATA_NO_RESET
    begin
`else
    if(!reset_n) begin
        state<=INIT; walk<=0; slot<=0; live_lines<=0;
        addr<=0; left<=0; read_op<=0; bypass_whole<=0; maintenance<=0;
        replacing_valid<=0; fill_new<=0; beat<=0; dirty_first<=0; dirty_last<=0;
`ifdef INCLUDE_RC_WB_BUFFER
        wb_pending<=0;
`elsif RC_FILL_AHEAD
        wb_pending<=0; fill_act<=0; fill_redo<=0;
`endif
        by_posted<=0; fwd_stop<=0;
        wb_pos<=0; wb_last<=0; victim_tag<=0;
        bounds_fresh<=1; current_first<=0; current_last<=0;
        hot0_valid<=0; hot1_valid<=0; hot0_line<=0; hot1_line<=0; hot0_slot<=0; hot1_slot<=0;
        s_rvalid<=0; s_rdata<=0; s_rlast<=0; s_bvalid<=0;
        hits<=0; misses<=0; writebacks<=0; protocol_error<=0;
    end else begin
`endif
        s_rvalid<=0; s_rlast<=0; s_bvalid<=0;
`ifdef RC_FILL_AHEAD
        if(m_rvalid && m_rlast) fill_act<=0;
        // The beats of a fill that land while the old line still leaves.
        if(fill_early && m_rvalid) begin
            beat<=beat+1'b1;
            if(!fill_safe) fill_redo<=1;
            if(fwd_now) begin
                s_rvalid<=1; s_rdata<=data_w[31:0]; s_rlast<=left==1;
                if(left==1) left<=0;
                else begin
                    addr<=next_addr; left<=left-1;
                    if(!same_line) fwd_stop<=1;
                end
            end
        end
`endif
        case(state)
            INIT: begin
                if(walk==INDEX_BITS'(LINES-1)) state<=IDLE;
                else walk<=walk+1'b1;
            end
            IDLE: begin
                maintenance<=0;
                if(flush_req) begin
                    walk<=0; maintenance<=1; state<=MAINT_WAIT;
                    hot0_valid<=0; hot1_valid<=0;
                end
`ifdef INCLUDE_RC_READ_FIRST
                else if(s_awvalid && !s_arvalid) begin
`else
                else if(s_awvalid) begin
`endif
                    // The accepted AW owns this candidate slot. On a miss,
                    // LOOK replaces it before any data/metadata consumer;
                    // bypass states never consume it. Flush still wins above.
                    // Use the owned AW address, avoiding the shared live/
                    // registered lookup mux and hit qualification on slot CE.
                    slot<=(hot0_valid && hot0_line==s_awaddr[ADDR_W-1:LINE_BITS])
                        ? hot0_slot : hot1_slot;
                    addr<=s_awaddr; left<={1'b0,s_awlen}+9'd1; read_op<=0;
`ifdef INCLUDE_RC_FIRST_LEN
                    first_len<=s_awlen;
`endif
                    if(!overlaps(s_awaddr,s_awlen) || (!has_lines && (write_no_allocate || s_awlen>=7))) begin
`ifdef INCLUDE_RC_FAST_CLEAR
                        bypass_whole<=1; state<=fc_on ? FC_BY : BY_AW;
`else
                        bypass_whole<=1; state<=BY_AW;
`endif
                    end else begin
                        bypass_whole<=0; bounds_fresh<=1;
`ifdef INCLUDE_FASTPATH
                        if((hot0_aw || hot1_aw) && cacheable(s_awaddr)) begin
                            hits<=hits+1;
                            state<=(SPECULATE_WRITE_HOT0 && !hot0_aw) ? W_WAIT : W_GET;
`else
                        if((hot0_hit || hot1_hit) && cacheable(s_awaddr)) begin
                            hits<=hits+1;
                            state<=(SPECULATE_WRITE_HOT0 && !hot0_hit) ? W_WAIT : W_GET;
`endif
                        end else state<=LOOK;
                    end
                end else if(s_arvalid) begin
                    addr<=s_araddr; left<={1'b0,s_arlen}+9'd1; read_op<=1;
`ifdef INCLUDE_RC_FIRST_LEN
                    first_len<=s_arlen;
`endif
                    if(!overlaps(s_araddr,s_arlen)) begin bypass_whole<=1; state<=BY_AR; end
                    else begin
                        bypass_whole<=0;
                        if(REGISTER_READ_LOOKUP) state<=R_ACCEPT;
                        else if((hot0_hit || hot1_hit) && cacheable(s_araddr)) begin
                            slot<=hot_slot; hits<=hits+1; state<=R_WORD;
                        end else state<=LOOK;
                    end
                end
            end
            // IDLE already accepted and owns the read: AW and flush cannot
            // overtake it. Both RAMs now see registered addr. Their outputs
            // are ready when R_WORD/LOOK execute on the next cycle.
            R_ACCEPT: begin
`ifdef INCLUDE_FASTPATH
                if((hot0_ad || hot1_ad) && cacheable(addr)) begin
                    slot<=hot0_ad ? hot0_slot : hot1_slot; hits<=hits+1; state<=R_WORD;
`else
                if((hot0_hit || hot1_hit) && cacheable(addr)) begin
                    slot<=hot_slot; hits<=hits+1; state<=R_WORD;
`endif
                end else state<=LOOK;
            end
            LOOK_WAIT: state<=LOOK;
            LOOK: begin
                if(!cacheable(addr)) state<=read_op ? BY_AR : BY_AW;
                else begin
                    slot<=selected;
                    bounds_fresh<=1;
                    if(hit) begin
                        hits<=hits+1; state<=read_op ? R_WORD : W_GET;
                        if(!hot0_valid || hot0_line!=addr[ADDR_W-1:LINE_BITS]) begin
                            hot1_valid<=hot0_valid; hot1_line<=hot0_line; hot1_slot<=hot0_slot;
                            hot0_valid<=1; hot0_line<=addr[ADDR_W-1:LINE_BITS]; hot0_slot<=selected;
                        end
                    end
                    else begin
                        misses<=misses+1; replacing_valid<=selected_meta[0];
                        victim_tag<=selected_meta[META_BITS-1:META_TAG];
                        dirty_first<=selected_meta[2+:WORD_BITS];
                        dirty_last<=selected_meta[2+WORD_BITS+:WORD_BITS];
`ifdef INCLUDE_RC_WB_BUFFER
                        clr<=word_index[WORD_BITS-1:2]-1'b1;
                        wb_pending<=selected_meta[0] && selected_meta[1]; state<=ALLOC;
`else
`ifdef INCLUDE_RC_QUICK_CLEAR
                        clr<=selected_meta[2+WORD_BITS+2+:WORD_BITS-2];
`endif
`ifdef RC_FILL_AHEAD
                        wb_pending<=selected_meta[0] && selected_meta[1]; state<=ALLOC;
`else
                        if(selected_meta[0] && selected_meta[1]) state<=WB_FIRST;
                        else state<=ALLOC;
`endif
`endif
                    end
                end
            end
`ifdef INCLUDE_RC_WB_BUFFER
            // A dirty old line needs an entry of the ring. Meanwhile the banks read its first group again and again.
            ALLOC: if(!wb_pending || !wb_full) begin
                if(wb_pending) writebacks<=writebacks+1;
                wb_pending<=0;
`else
            ALLOC: begin
`endif
                if(!replacing_valid) live_lines<=live_lines+1;
                hot1_valid<=hot0_valid && hot0_slot!=slot;
                hot1_line<=hot0_line; hot1_slot<=hot0_slot;
                hot0_valid<=1; hot0_line<=addr[ADDR_W-1:LINE_BITS]; hot0_slot<=slot;
                beat<=0; fill_new<=1;
`ifdef INCLUDE_RC_WB_BUFFER
`ifdef INCLUDE_RC_FAST_CLEAR
                state<=(read_op && !fc_hit) ? FILL_AR : WCLEAR;
`else
                state<=read_op ? FILL_AR : WCLEAR;
`endif
`elsif RC_FILL_AHEAD
                fill_redo<=0;
`ifdef INCLUDE_RC_FAST_CLEAR
                if(read_op && !fc_hit && (!wb_pending || early_ok)) state<=REGISTER_FILL_HAZARD ? FILL_CHECK : FILL_AR;
`else
                if(read_op && (!wb_pending || early_ok)) state<=REGISTER_FILL_HAZARD ? FILL_CHECK : FILL_AR;
`endif
                else state<=wb_pending ? WB_FIRST : WCLEAR;
`elsif INCLUDE_RC_FAST_CLEAR
                state<=(read_op && !fc_hit) ? (REGISTER_FILL_HAZARD ? FILL_CHECK : FILL_AR) : WCLEAR;
`else
                state<=read_op ? (REGISTER_FILL_HAZARD ? FILL_CHECK : FILL_AR) : WCLEAR;
`endif
            end
            WCLEAR: begin
`ifdef INCLUDE_RC_QUICK_CLEAR
                clr<=clr_next;
`ifdef RC_FILL_AHEAD
                // An emptied line: wait for the end of its fill, then look up what is left of the request.
                if(clr_done && !(fill_redo && fill_act)) begin
                    fill_redo<=0;
                    state<=fill_redo ? (left==0 ? IDLE : LOOK_WAIT) : read_op ? R_WAIT : W_WAIT;
                end
`elsif INCLUDE_RC_FAST_CLEAR
                if(clr_done) state<=read_op ? R_WAIT : W_WAIT;
`else
                if(clr_done) state<=W_WAIT;
`endif
            end
`else
`ifdef INCLUDE_RC_FAST_CLEAR
                if(beat==WORD_BITS'(WORDS-1)) state<=read_op ? R_WAIT : W_WAIT;
`else
                if(beat==WORD_BITS'(WORDS-1)) state<=W_WAIT;
`endif
                else beat<=beat+1'b1;
            end
`endif
            W_WAIT, W_GET: begin
                // W_WAIT without an accepted full beat fetches current data;
                // an accepted same-line beat fetches the next word instead.
                state<=W_GET;
                if(write_get && s_wvalid) begin
                if(s_wstrb!=0) begin
                    current_first<=new_first; current_last<=new_last; bounds_fresh<=0;
                end
                if(s_wlast!=(left==1)) protocol_error<=1;
`ifdef INCLUDE_WRITE_FLOW
                if(left==1) begin
                    s_bvalid<=1; state<=IDLE;
                    if(s_arvalid && s_arready) begin
                        addr<=s_araddr; left<={1'b0,s_arlen}+9'd1; read_op<=1; state<=R_ACCEPT;
`ifdef INCLUDE_RC_FIRST_LEN
                        first_len<=s_arlen;
`endif
                    end else if(s_awvalid && s_awready) begin
                        // As in IDLE. A line of the cache was written just now, so no burst goes around the cache here.
                        addr<=s_awaddr; left<={1'b0,s_awlen}+9'd1; slot<=hot0_aw ? hot0_slot : hot1_slot;
`ifdef INCLUDE_RC_FIRST_LEN
                        first_len<=s_awlen;
`endif
                        if(hot0_aw || hot1_aw) begin
                            hits<=hits+1;
                            // The same line again: its new bounds are in current_first and current_last, its word may be the one
                            // that is written now, so W_WAIT reads it again. The other line: as in IDLE.
                            if(hot0_aw ? slot==hot0_slot : slot==hot1_slot) state<=W_WAIT;
                            else begin bounds_fresh<=1; state<=(SPECULATE_WRITE_HOT0 && !hot0_aw) ? W_WAIT : W_GET; end
                        end else begin bounds_fresh<=1; state<=LOOK_WAIT; end     // LOOK_WAIT: the tags of this set are written now
                    end
                end
`else
                if(left==1) begin s_bvalid<=1; state<=IDLE; end
`endif
                else begin
                    addr<=next_addr; left<=left-1;
                    if(!same_line) state<=LOOK_WAIT;
                end
            end
            end
            R_WAIT: state<=R_WORD;
            R_WORD: begin
`ifdef INCLUDE_RC_WB_BUFFER
                if(word_valid!=4'hf) begin fill_new<=0; state<=FILL_AR; end
`else
                if(word_valid!=4'hf) begin fill_new<=0; state<=REGISTER_FILL_HAZARD ? FILL_CHECK : FILL_AR; end
`endif
                else begin
                    s_rvalid<=1; s_rdata<=data_q[31:0]; s_rlast<=left==1;
                    if(left==1) state<=IDLE;
                    else begin
                        addr<=next_addr; left<=left-1;
                        if(!same_line) state<=LOOK_WAIT;
                    end
                end
            end
`ifdef INCLUDE_RC_FAST_CLEAR
            // A write burst that would go around the cache must not do so near the cleared region.
            FC_BY: state<=FC_BY2;
            FC_BY2: if(fc_touch) begin bypass_whole<=0; bounds_fresh<=1; state<=LOOK; end else state<=BY_AW;
`endif
            FILL_CHECK: state<=FILL_AR;
`ifdef RC_FILL_AHEAD
            FILL_AR: begin
                wb_pos<=dirty_first; wb_last<=chunk_end(dirty_first,dirty_last);
                if(m_arready && !fill_blocked) begin
                    beat<=0; fwd_stop<=0; fill_act<=1; state<=wb_pending ? WB_AW : FILL_R;
                end
            end
            FILL_R: if(fill_redo) state<=WCLEAR;
            else if(m_rvalid) begin
`else
`ifdef INCLUDE_RC_FILL_WRAP
            FILL_AR: if(m_arready && !fill_blocked) begin
                beat<=word_index; fill_last<=word_index-1'b1; fwd_stop<=0; state<=FILL_R;
            end
`else
            FILL_AR: if(m_arready && !fill_blocked) begin beat<=0; fwd_stop<=0; state<=FILL_R; end
`endif
            FILL_R: if(m_rvalid) begin
`endif
                // Early restart: each requested word goes upstream as its beat
                // arrives (the merged value written below), not after the fill.
                if(m_rlast!=(beat==`RC_FILL_LAST)) protocol_error<=1;
                if(fwd_now) begin
                    s_rvalid<=1; s_rdata<=data_w[31:0]; s_rlast<=left==1;
                    if(left==1) left<=0;
                    else begin
                        addr<=next_addr; left<=left-1;
                        if(!same_line) fwd_stop<=1;
                    end
                end
                if(beat==`RC_FILL_LAST) begin
                    if(left==0 || (fwd_now && left==1)) state<=IDLE;
                    else if(fwd_stop || fwd_now) state<=LOOK_WAIT;
                    else state<=R_WAIT;
                end
                else beat<=beat+1'b1;
            end
`ifdef INCLUDE_RC_WB_BUFFER
            // Maintenance: the first group of the line is read, then the copy starts and the walk goes on beside it.
            MAINT_READ: state<=WB_FIRST;
            WB_FIRST: if(!wb_full) begin
                wb_pending<=0; writebacks<=writebacks+1; live_lines<=live_lines-1;
                if(walk==INDEX_BITS'(LINES-1)) state<=MAINT_DONE;
                else begin walk<=walk+1'b1; state<=MAINT_WAIT; end
            end
`else
            WB_FIRST: begin wb_pos<=dirty_first; wb_last<=chunk_end(dirty_first,dirty_last); state<=WB_AW; end
`ifdef INCLUDE_RC_QUICK_CLEAR
            WB_AW: begin
                if(clr_go) clr<=clr_next;
                if(m_awready && !wb_full) state<=WB_DATA;
            end
            WB_DATA: begin
              if(clr_go) clr<=clr_next;
              if(m_wready) begin
`else
            WB_AW: if(m_awready && !wb_full) state<=WB_DATA;
            WB_DATA: if(m_wready) begin
`endif
                if(wb_pos!=wb_last) wb_pos<=wb_pos+1'b1;
                else begin
                    // Posted: the next chunk, the refill or the next flush line
                    // starts now; the tracker above waits for this burst's B.
                    writebacks<=writebacks+1;
                    if(wb_last!=dirty_last) begin dirty_first<=wb_last+1'b1; state<=WB_FIRST; end
                    else if(maintenance) begin
                        live_lines<=live_lines-1;
                        if(walk==INDEX_BITS'(LINES-1)) state<=MAINT_DONE;
                        else begin walk<=walk+1'b1; state<=MAINT_WAIT; end
`ifdef RC_FILL_AHEAD
                    end else begin
                        // Early fill: its remaining beats, or the end of a failed one. Otherwise the new line starts now.
                        wb_pending<=0;
                        if(fill_act || fill_redo) state<=FILL_R;
`ifdef INCLUDE_RC_FAST_CLEAR
                        else if(read_op && !fc_hit) state<=REGISTER_FILL_HAZARD ? FILL_CHECK : FILL_AR;
`else
                        else if(read_op) state<=REGISTER_FILL_HAZARD ? FILL_CHECK : FILL_AR;
`endif
                        else state<=WCLEAR;
                    end
`else
                    end else state<=ALLOC;
`endif
                end
`ifdef INCLUDE_RC_QUICK_CLEAR
              end
`endif
            end
`endif
            BY_AR: if(m_arready && !wb_any) state<=BY_R;
            BY_R: if(m_rvalid) begin
                s_rvalid<=1; s_rdata<=m_rdata; s_rlast<=left==1;
                if(m_rlast!=(bypass_whole ? left==1 : 1'b1)) protocol_error<=1;
                if(left==1) state<=IDLE;
                else begin addr<=next_addr; left<=left-1; if(!bypass_whole) state<=LOOK_WAIT; end
            end
`ifdef INCLUDE_RC_WB_BUFFER
            BY_AW: if(m_awready && vb_quiet && (by_post ? !wb_full : !wb_any)) begin by_posted<=by_post; state<=BY_W; end
`else
            BY_AW: if(m_awready && (by_post ? !wb_full : !wb_any)) begin by_posted<=by_post; state<=BY_W; end
`endif
            BY_W: if(s_wvalid && m_wready) begin
                if(s_wlast!=(left==1)) protocol_error<=1;
                if(bypass_whole && left!=1) begin addr<=next_addr; left<=left-1; end
                else if(!by_posted) state<=BY_B;
                // Posted: the tracker waits for this burst's B.
                else if(left==1) begin s_bvalid<=1; state<=IDLE; end
                else begin addr<=next_addr; left<=left-1; state<=LOOK_WAIT; end
            end
            BY_B: if(m_bvalid) begin
                if(left==1) begin s_bvalid<=1; state<=IDLE; end
                else begin addr<=next_addr; left<=left-1; state<=LOOK_WAIT; end
            end
            MAINT_WAIT: state<=MAINT;
            MAINT: begin
                if(walk_meta[0] && walk_meta[1]) begin
                    slot<=walk; victim_tag<=walk_meta[META_BITS-1:META_TAG];
                    dirty_first<=walk_meta[2+:WORD_BITS];
`ifdef INCLUDE_RC_WB_BUFFER
                    dirty_last<=walk_meta[2+WORD_BITS+:WORD_BITS]; wb_pending<=1; state<=MAINT_READ;
`else
                    dirty_last<=walk_meta[2+WORD_BITS+:WORD_BITS]; state<=WB_FIRST;
`endif
                end else begin
                    if(walk_meta[0]) live_lines<=live_lines-1;
                    if(walk==INDEX_BITS'(LINES-1)) state<=MAINT_DONE;
                    else begin walk<=walk+1'b1; state<=MAINT_WAIT; end
                end
            end
            MAINT_DONE: if(!flush_req) begin maintenance<=0; state<=IDLE; end
            default: begin protocol_error<=1; state<=INIT; walk<=0; live_lines<=0; end
        endcase
    end
`ifdef INCLUDE_DATA_NO_RESET
    // Reset last, so it overrides the assignments above.  Control registers only:
    // data registers are written before they are read.
    if (!reset_n) begin
        state<=INIT; walk<=0; live_lines<=0;
        maintenance<=0;
`ifdef INCLUDE_RC_WB_BUFFER
        wb_pending<=0;
`elsif RC_FILL_AHEAD
        wb_pending<=0; fill_act<=0; fill_redo<=0;
`endif
        by_posted<=0; fwd_stop<=0;
        hot0_valid<=0; hot1_valid<=0;
        s_rvalid<=0; s_rlast<=0; s_bvalid<=0;
        hits<=0; misses<=0; writebacks<=0; protocol_error<=0;
    end
`endif
end
initial begin
    if(WAYS<2 || (WAYS & (WAYS-1))!=0 || SET_BITS<1 || WORD_BITS<1 || WORD_BITS>8 || TAG_BITS<1)
        $fatal(1,"unsupported cache geometry");
    if(MAX_WRITE_WORDS<1 || MAX_WRITE_WORDS>256) $fatal(1,"unsupported write burst limit");
`ifdef INCLUDE_RC_QUICK_CLEAR
    if(DATA_BITS!=13 || WORD_BITS<3) $fatal(1,"INCLUDE_RC_QUICK_CLEAR needs four data banks");
`endif
`ifdef INCLUDE_RC_WB_BUFFER
`ifndef INCLUDE_RC_QUICK_CLEAR
    $fatal(1,"INCLUDE_RC_WB_BUFFER needs INCLUDE_RC_QUICK_CLEAR");
`endif
`ifndef INCLUDE_WQ_LINES
    $fatal(1,"INCLUDE_RC_WB_BUFFER needs INCLUDE_WQ_LINES");
`endif
    if(TAG_BITS>2*SET_BITS) $fatal(1,"INCLUDE_RC_WB_BUFFER: tag too long for line_sign");
`endif
end
endmodule
`ifdef RC_FILL_AHEAD
`undef RC_FILL_AHEAD
`endif
`default_nettype wire
