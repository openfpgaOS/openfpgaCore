// SPDX-License-Identifier: Apache-2.0
// Half-Life geometry fetch. Included at file scope from common/os30/gpu_core.v
// under INCLUDE_HLP_FETCH (a header, so it is never compiled on its own).
// Ordered 0x5f/2: SDRAM byte address, vertex count[5:0] | cull[7:6].
// Expands an immutable wide-coordinate fan into ordinary 0x5d/0x5b commands.
// 0x65/2: SDRAM byte address, word count (1..1024). Fetches an immutable
// indexed command list verbatim. Lists cannot recursively invoke this unit.
// One 128-word queue reserves an entire burst before issuing AXI; returned
// beats never wait for the geometry worker. Reset drains accepted reads.
`default_nettype none
module pocket_geometry_fetch #(parameter ADDR_BITS=12)(
    input wire clk,reset_n,enable,soft_reset,ring_reset,
    input wire [ADDR_BITS-1:0] input_wrptr,
    output reg [ADDR_BITS-1:0] input_rdptr,
    output wire [ADDR_BITS-1:0] input_addr,
    input wire [31:0] input_data,
    input wire [ADDR_BITS-1:0] output_rdptr,output_addr,
    output reg [31:0] output_data,
    output reg [ADDR_BITS-1:0] output_wrptr,
    output wire m_arvalid,input wire m_arready,
    output wire [31:0] m_araddr,output wire [7:0] m_arlen,
    input wire m_rvalid,input wire [31:0] m_rdata,
    input wire m_rlast,input wire [1:0] m_rresp,
    output wire busy,output reg fault
);
localparam HEADER=0,PASS=1,ADDRESS=2,DESCRIPTOR=3,UPLOAD=4,
    RESERVE=5,AR=6,DATA=7,TRI_HEADER=8,TRI_DATA=9,DRAIN_AR=10,DRAIN_DATA=11;
reg [3:0] state;
reg [12:0] left;
reg [25:0] address;
reg [5:0] vertices,triangle;
reg [1:0] cull;
reg [4:0] burst;
reg command_list;
(* ramstyle="M10K" *) reg [31:0] queue[0:127];
reg [ADDR_BITS-1:0] write_ptr;
wire [ADDR_BITS-1:0] used=write_ptr-output_rdptr;
wire space=used<127;
wire available=input_rdptr!=input_wrptr;
wire resetting=soft_reset||ring_reset||!enable;
wire take=enable&&!resetting&&available&&
    ((state==HEADER&&space)||(state==PASS&&space)||state==ADDRESS||state==DESCRIPTOR);
assign input_addr=input_rdptr+{{(ADDR_BITS-1){1'b0}},take};
assign m_arvalid=state==AR||state==DRAIN_AR;
assign m_araddr={6'b0,address};
assign m_arlen={3'b0,burst}-8'd1;
assign busy=available||state!=HEADER||output_wrptr!=output_rdptr;
wire [4:0] boundary=5'd16-{1'b0,address[5:2]};
reg emit;
reg [31:0] word_out;
always @* begin
    emit=0;word_out=0;
    if(!resetting)case(state)
`ifdef INCLUDE_FETCH_DATA_UNGATE
        // Same queue contents: word_out is only stored under emit, so the
        // header compare gates the write enable alone, not the 32 data bits.
        HEADER: begin word_out=input_data;if(take&&input_data!=32'h5f000002&&input_data!=32'h65000002)emit=1;end
        PASS: begin word_out=input_data;if(take)emit=1;end
        // The generated words likewise: only the write enable waits for the
        // queue-space compare (write_ptr - output_rdptr).
        UPLOAD: begin word_out=32'h5d000000|{19'd0,left};if(space)emit=1;end
        DATA: begin word_out=m_rdata;if(m_rvalid)emit=1;end
`ifdef INCLUDE_GEOM_SHORT
        TRI_HEADER: begin word_out=32'h5b000000|{26'd0,vertices-6'd2};if(space)emit=1;end
`else
        TRI_HEADER: begin word_out=32'h5b000001;if(space)emit=1;end
`endif
        TRI_DATA: begin
            word_out=({30'd0,cull}<<15)|({26'd0,triangle+6'd1}<<10)|({26'd0,triangle}<<5);
            if(space)emit=1;
        end
`else
        HEADER: if(take&&input_data!=32'h5f000002&&input_data!=32'h65000002)begin emit=1;word_out=input_data;end
        PASS: if(take)begin emit=1;word_out=input_data;end
        UPLOAD: if(space)begin emit=1;word_out=32'h5d000000|{19'd0,left};end
        DATA: if(m_rvalid)begin emit=1;word_out=m_rdata;end
`ifdef INCLUDE_GEOM_SHORT
        TRI_HEADER: if(space)begin emit=1;word_out=32'h5b000000|{26'd0,vertices-6'd2};end
`else
        TRI_HEADER: if(space)begin emit=1;word_out=32'h5b000001;end
`endif
        TRI_DATA: if(space)begin
            emit=1;word_out=({30'd0,cull}<<15)|({26'd0,triangle+6'd1}<<10)|({26'd0,triangle}<<5);
        end
`endif
        default:;
    endcase
end
always @(posedge clk)begin
    output_data<=queue[output_addr[6:0]];
`ifdef INCLUDE_SHORT_PATHS2
    // At most 127 of the 128 words are in use, so this slot is free; only write_ptr waits for emit.
    queue[write_ptr[6:0]]<=word_out;
`else
    if(emit)queue[write_ptr[6:0]]<=word_out;
`endif
end
always @(posedge clk)begin
    if(!reset_n)begin
        state<=HEADER;input_rdptr<=0;output_wrptr<=0;write_ptr<=0;
        left<=0;address<=0;vertices<=0;triangle<=0;cull<=0;burst<=1;fault<=0;command_list<=0;
    end else if(resetting)begin
        input_rdptr<=(soft_reset&&!ring_reset)?input_wrptr:0;
        output_wrptr<=0;write_ptr<=0;left<=0;fault<=0;
        case(state)
            AR,DRAIN_AR: state<=m_arready?DRAIN_DATA:DRAIN_AR;
            DATA,DRAIN_DATA: state<=m_rvalid&&m_rlast?HEADER:DRAIN_DATA;
            default:state<=HEADER;
        endcase
    end else begin
        if(take)input_rdptr<=input_rdptr+1'b1;
        // Publish one cycle after storage so an empty synchronous FIFO
        // presents its first word before the consumer observes it.
        output_wrptr<=write_ptr;
        if(emit)write_ptr<=write_ptr+1'b1;
        case(state)
            HEADER:if(take)begin
                left<=input_data[12:0];
                command_list<=input_data==32'h65000002;
                if(input_data==32'h5f000002||input_data==32'h65000002)state<=ADDRESS;
                else if(input_data[12:0]!=0)state<=PASS;
            end
            PASS:if(take)begin left<=left-1'b1;if(left==1)state<=HEADER;end
            ADDRESS:if(take)begin
                address<=input_data[25:0];
                // Invalid addresses are marked; descriptor consumption remains ordered.
                fault<=fault||input_data[1:0]!=0||input_data[31:26]!=0;
                state<=DESCRIPTOR;
            end
            DESCRIPTOR:if(take)begin
                vertices<=input_data[5:0];cull<=input_data[7:6];triangle<=1;
                left<=command_list?input_data[12:0]:
                    ({7'd0,input_data[5:0]}<<2)+({7'd0,input_data[5:0]}<<1);
                if((command_list?(input_data==0||input_data>1024||address>26'h3ffefff):
                    (input_data[5:0]<3||input_data[5:0]>32||input_data[31:8]!=0||address>26'h3fffcff))||
                   address[1:0]!=0||fault)begin
                    fault<=1;state<=HEADER;
                end else state<=command_list?RESERVE:UPLOAD;
            end
            UPLOAD:if(emit)state<=RESERVE;
            RESERVE:if(used<=111)begin
                burst<=left<{8'd0,boundary}?left[4:0]:boundary;
                state<=AR;
            end
            AR:if(m_arready)state<=DATA;
            DATA:if(m_rvalid)begin
                if(m_rresp!=0)fault<=1;
                left<=left-1'b1;address<=address+26'd4;
                if(m_rlast)state<=left==1?(command_list?HEADER:TRI_HEADER):RESERVE;
            end
            TRI_HEADER:if(emit)state<=TRI_DATA;
            TRI_DATA:if(emit)begin
                triangle<=triangle+1'b1;
`ifdef INCLUDE_GEOM_SHORT
                state<=triangle+2>=vertices?HEADER:TRI_DATA;   // one command for the fan
`else
                state<=triangle+2>=vertices?HEADER:TRI_HEADER;
`endif
            end
            DRAIN_AR:if(m_arready)state<=DRAIN_DATA;
            DRAIN_DATA:if(m_rvalid&&m_rlast)state<=HEADER;
            default:state<=HEADER;
        endcase
    end
end
endmodule
`default_nettype wire
