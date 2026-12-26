#------------------------------------------------------------------------------
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileType: SOURCE
# SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
#------------------------------------------------------------------------------
"""Cut the data-slot command CDC out of a core_top.v for tb_ds_params.

usage: tb_ds_params_section.py core_top.v out_dir
A renamed marker in core_top.v stops the build here instead of testing less.
"""
import sys

source = open(sys.argv[1]).read()
first = source.index("    synch_3 sync_ds_read(")
last = source.index("// ====", first)
open(sys.argv[2] + "/section.vh", "w").write(source[first:last])
