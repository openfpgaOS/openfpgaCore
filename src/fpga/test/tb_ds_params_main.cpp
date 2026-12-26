//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

// Every data-slot command must reach the APF host with its OWN parameters,
// whatever command ran before it.

#include "Vtb_ds_params.h"
#include <verilated.h>
#include <cstdio>
#include <cstdint>

static Vtb_ds_params *tb;
static int passes = 0;
static int fails = 0;

static constexpr uint32_t TARGET_CMD = 0xF8001000u;

enum Cmd { READ, WRITE, OPENFILE, GETFILE };
static const char *const NAME[] = {"read", "write", "openfile", "getfile"};
static const uint32_t CODE[] = {0x0180, 0x0184, 0x0192, 0x0190};

static void tick() {
    tb->clk_74a = 0;
    tb->eval();
    tb->clk_74a = 1;
    tb->eval();
}

static uint32_t read32(uint32_t addr) {
    tb->bridge_addr = addr;
    tb->bridge_rd = 1;
    tick();
    tb->bridge_rd = 0;
    tick();
    return tb->bridge_rd_data;
}

static void check_eq(Cmd prev, Cmd cmd, const char *what, uint32_t got, uint32_t expect) {
    if (got == expect) {
        passes++;
    } else {
        fails++;
        std::printf("  FAIL %s after %s: %s got=0x%08x exp=0x%08x\n",
                    NAME[cmd], NAME[prev], what, got, expect);
    }
}

static void strobe(Cmd cmd, int level) {
    if (cmd == READ)     tb->cpu_target_dataslot_read = level;
    if (cmd == WRITE)    tb->cpu_target_dataslot_write = level;
    if (cmd == OPENFILE) tb->cpu_target_dataslot_openfile = level;
    if (cmd == GETFILE)  tb->cpu_target_dataslot_getfile = level;
}

// axi_periph_slave updates the parameters and the strobe on the same edge and
// holds both until DONE.  `n` makes every parameter unique to this command.
static void run(Cmd prev, Cmd cmd, uint32_t n) {
    tb->cpu_target_dataslot_id = 0x100 + n;
    tb->cpu_target_dataslot_slotoffset = 0x01000000 + n;
    tb->cpu_target_dataslot_bridgeaddr = 0x02000000 + n;
    tb->cpu_target_dataslot_length = 0x03000000 + n;
    tb->cpu_target_buffer_param_struct = 0x04000000 + n;
    tb->cpu_target_buffer_resp_struct = 0x05000000 + n;
    strobe(cmd, 1);

    uint32_t status = 0;
    for (int i = 0; i < 32 && (status >> 16) != 0x636D; i++)
        status = read32(TARGET_CMD);
    check_eq(prev, cmd, "command", status, 0x636D0000u | CODE[cmd]);
    check_eq(prev, cmd, "slot id", read32(TARGET_CMD + 0x20), 0x100 + n);
    if (cmd == READ || cmd == WRITE) {
        check_eq(prev, cmd, "slot offset", read32(TARGET_CMD + 0x24), 0x01000000 + n);
        check_eq(prev, cmd, "bridge address", read32(TARGET_CMD + 0x28), 0x02000000 + n);
        check_eq(prev, cmd, "length", read32(TARGET_CMD + 0x2C), 0x03000000 + n);
    } else {
        check_eq(prev, cmd, "struct address", read32(TARGET_CMD + 0x24),
                 (cmd == OPENFILE ? 0x04000000 : 0x05000000) + n);
    }

    tb->bridge_addr = TARGET_CMD;
    tb->bridge_wr_data = 0x6F6B0000u;
    tb->bridge_wr = 1;
    tick();
    tb->bridge_wr = 0;
    strobe(cmd, 0);
    for (int i = 0; i < 8; i++)
        tick();
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    tb = new Vtb_ds_params;
    for (int i = 0; i < 8; i++)
        tick();

    uint32_t n = 1;
    for (int prev = READ; prev <= GETFILE; prev++)
        for (int cmd = READ; cmd <= GETFILE; cmd++) {
            run((Cmd)prev, (Cmd)prev, n++);
            run((Cmd)prev, (Cmd)cmd, n++);
        }

    std::printf("=== Results: %d passed, %d failed ===\n", passes, fails);
    delete tb;
    return fails ? 1 : 0;
}
