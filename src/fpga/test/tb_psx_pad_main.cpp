//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
// A pad model on each reader. The new one must drive its pins like the old one and return the same buttons and sticks.
#include <cstdio>
#include <cstdint>
#include <vector>
#include <string>
#include <cstdlib>
#include "Vtb_psx_pad.h"
#include "verilated.h"

struct Pad {                                            // answers on the falling edge, listens on the rising edge
    std::vector<uint8_t> tx, rx; int bit = 0; bool pc = true, pa = true, dat = true;
    void step(bool clk, bool cmd, bool att) {
        if (pa && !att) { bit = 0; rx.assign(9, 0); }
        if (!att && !pa) {
            if (pc && !clk) { size_t n = bit / 8; dat = n < tx.size() ? (tx[n] >> (bit % 8)) & 1 : 1; }
            if (!pc && clk) { if (bit < 72 && cmd) rx[bit / 8] |= 1 << (bit % 8); bit++; }
        }
        if (att) dat = true;
        pc = clk; pa = att;
    }
};
struct Trace {                                          // changes of each pin (clk, cmd, att) since ATT fell
    bool p[3] = {true, true, true}, on = false; uint64_t t0 = 0; std::vector<uint64_t> ev[3];
    void step(uint64_t t, bool c, bool d, bool a) {
        bool n[3] = {c, d, a};
        if (p[2] && !a) { for (auto &e : ev) e.clear(); t0 = t; on = true; }
        for (int i = 0; i < 3; i++) if (on && n[i] != p[i]) ev[i].push_back(t - t0);
        if (!p[2] && a) on = false;
        for (int i = 0; i < 3; i++) p[i] = n[i];
    }
};
static int passed, failed;
static void check(bool ok, const std::string &what) { ok ? passed++ : failed++; if (!ok) printf("FAIL %s\n", what.c_str()); }

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    struct Case { const char *name; std::vector<uint8_t> a; bool sticks; };
    std::vector<Case> cases = {
        {"digital 41", {0xFF,0x41,0x5A,0xFF,0xFF}, false},
        {"DualShock 73", {0xFF,0x73,0x5A,0xFF,0xFF,0x12,0x34,0x56,0xF8}, true},
        {"stick 53", {0xFF,0x53,0x5A,0xFF,0xFF,0x80,0x00,0xFF,0x7F}, true},
        {"DualShock 2 79", {0xFF,0x79,0x5A,0xFF,0xFF,0x12,0x34,0x56,0xF8}, false},
        {"no pad", {}, false}};
    for (int fast = 0; fast < 2; fast++) for (auto &c : cases) {
        auto *tb = new Vtb_psx_pad; Pad pn, po; Trace tn, to; uint64_t t = 0;
        auto run = [&](uint64_t n) { while (n--) {
            tb->dat_new = pn.dat; tb->dat_old = po.dat; tb->clk = 0; tb->eval(); tb->clk = 1; tb->eval(); t++;
            pn.step(tb->clk_new, tb->cmd_new, tb->att_new); po.step(tb->clk_old, tb->cmd_old, tb->att_old);
            tn.step(t, tb->clk_new, tb->cmd_new, tb->att_new); to.step(t, tb->clk_old, tb->cmd_old, tb->att_old); } };
        const uint64_t poll = 2048ull * (fast ? 400 : 800);
        std::string id = std::string(c.name) + (fast ? " fast" : "");
        tb->fast = fast; tb->ena = 0; tb->reset = 1; run(20); tb->reset = 0; run(20);
        check(tb->att_new && tb->clk_new && tb->cmd_new && !tb->key_new && tb->joy_new == 0x80808080, id + ": idle");
        tb->ena = 1;
        for (int k = 0; k < (c.a.empty() ? 1 : 17); k++) {   // each button alone, then all released
            pn.tx = c.a; if (!c.a.empty()) { uint16_t b = k < 16 ? ~(1u << k) : 0xFFFF; pn.tx[3] = b & 255; pn.tx[4] = b >> 8; }
            po.tx = pn.tx; run(2 * poll);
            std::string w = id + " button " + std::to_string(k);
            check(tb->key_new == tb->key_old, w + ": buttons");
            check(__builtin_popcount(tb->key_new) == (!c.a.empty() && k < 16), w + ": one button");
            if (c.sticks) { check(tb->joy_new == tb->joy_old, w + ": sticks as before");
                check(tb->joy_new == (uint32_t)(c.a[5] | c.a[6] << 8 | c.a[7] << 16 | c.a[8] << 24)
                      || tb->joy_new == ((uint32_t)c.a[6] << 24 | (uint32_t)c.a[5] << 16 | (uint32_t)c.a[8] << 8 | c.a[7]), w + ": stick values"); }
            else check(tb->joy_new == 0x80808080, w + ": sticks centered");
            // The pins: the same changes, at most two clocks apart (the bit clock now comes out of a register).
            bool same = true;
            for (int p = 0; p < 3; p++) {
                same = same && !tn.ev[p].empty() && tn.ev[p].size() == to.ev[p].size();
                for (size_t i = 0; same && i < tn.ev[p].size(); i++) same = llabs((long long)tn.ev[p][i] - (long long)to.ev[p][i]) <= 2;
            }
            check(same, w + ": pins");
            check(pn.rx.size() == 9 && pn.rx[0] == 1 && pn.rx[1] == 0x42 && !pn.rx[2] && !pn.rx[3] && !pn.rx[4], w + ": command");
        }
        printf("%-22s new %04x %08x  old %04x %08x\n", id.c_str(), tb->key_new, tb->joy_new, tb->key_old, tb->joy_old);
        tb->ena = 0; run(3); check(tb->att_new && !tb->key_new && tb->joy_new == 0x80808080, id + ": off");
        delete tb;
    }
    printf("=== Results: %d passed, %d failed ===\n", passed, failed);
    return failed != 0;
}
