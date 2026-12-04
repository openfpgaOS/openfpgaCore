#------------------------------------------------------------------------------
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileType: SOURCE
# SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
#------------------------------------------------------------------------------
"""Cut the CRAM0 path out of a core_top.v for tb_cram0_burst.

usage: tb_cram0_burst_section.py core_top.v out_dir
Writes section.vh (the top-level wiring) and fifo.v (the bridge write FIFO).
A renamed marker in core_top.v stops the build here instead of testing less.
"""
import sys

source = open(sys.argv[1]).read()


def cut(start, end):
    first = source.index(start)
    return source[first:source.index(end, first)]


BAR = "// ============================================================\n"
section = cut("// CRAM0 BCR sanity reset", BAR + "// CRAM1 \u2014 dedicated")
section += cut("// PSRAM Controller for CRAM0", "// SRAM controller (256 KB)")
section += cut("reg  bridge_wr_seen_74a;", "// SDRAM-leg idle term dropped")
open(sys.argv[2] + "/section.vh", "w").write(section.replace("`endif // INCLUDE_TEX_MEM", ""))
open(sys.argv[2] + "/fifo.v", "w").write(cut("module bridge_cram0_write_fifo", "endmodule") + "endmodule\n")
