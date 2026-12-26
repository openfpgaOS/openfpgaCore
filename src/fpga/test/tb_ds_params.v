//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

// The CPU -> clk_74a data-slot command path of core_top.v as it is
// (section.vh), driving the real core_bridge_cmd.
`default_nettype none

module tb_ds_params (
    input  wire        clk_74a,

    input  wire        cpu_target_dataslot_read,
    input  wire        cpu_target_dataslot_write,
    input  wire        cpu_target_dataslot_openfile,
    input  wire        cpu_target_dataslot_getfile,
    input  wire [15:0] cpu_target_dataslot_id,
    input  wire [31:0] cpu_target_dataslot_slotoffset,
    input  wire [31:0] cpu_target_dataslot_bridgeaddr,
    input  wire [31:0] cpu_target_dataslot_length,
    input  wire [31:0] cpu_target_buffer_param_struct,
    input  wire [31:0] cpu_target_buffer_resp_struct,

    input  wire [31:0] bridge_addr,
    input  wire        bridge_rd,
    output wire [31:0] bridge_rd_data,
    input  wire        bridge_wr,
    input  wire [31:0] bridge_wr_data
);

wire target_dataslot_read;
wire target_dataslot_write;
wire target_dataslot_openfile;
wire target_dataslot_getfile;

`include "section.vh"

core_bridge_cmd bridge (
    .clk                       (clk_74a),
    .bridge_endian_little      (1'b0),
    .bridge_addr               (bridge_addr),
    .bridge_rd                 (bridge_rd),
    .bridge_rd_data            (bridge_rd_data),
    .bridge_wr                 (bridge_wr),
    .bridge_wr_data            (bridge_wr_data),
    .status_boot_done          (1'b1),
    .status_setup_done         (1'b0),
    .status_running            (1'b0),
    .target_dataslot_read      (target_dataslot_read),
    .target_dataslot_write     (target_dataslot_write),
    .target_dataslot_getfile   (target_dataslot_getfile),
    .target_dataslot_openfile  (target_dataslot_openfile),
    .target_dataslot_id        (target_dataslot_id),
    .target_dataslot_slotoffset(target_dataslot_slotoffset),
    .target_dataslot_bridgeaddr(target_dataslot_bridgeaddr),
    .target_dataslot_length    (target_dataslot_length),
    .target_buffer_param_struct(target_buffer_param_struct),
    .target_buffer_resp_struct (target_buffer_resp_struct),
    .datatable_addr            (10'b0),
    .datatable_wren            (1'b0),
    .datatable_data            (32'b0)
);

endmodule
