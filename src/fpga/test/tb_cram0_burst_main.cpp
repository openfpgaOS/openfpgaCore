//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
// Random test of the CRAM0 path: host writes and reads through the APF bridge,
// CPU reads (single words, sequential runs, AXI bursts) and byte writes, and
// ownership changes while a line fill still runs. Every word is compared with a
// reference. Usage: Vtb_cram0_burst [rounds]; TRC=1 traces the bridge side.
#include "Vtb_cram0_burst.h"
#include "Vtb_cram0_burst___024root.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <vector>
static Vtb_cram0_burst *t;
static uint64_t ps;
static const double TC = 10000, TB = 13468;
static double nc, nb;
static uint64_t cyc_c, cyc_b;
double sc_time_stamp() { return ps; }
static std::function<void()> on_b; // called just after each clk_74a rising edge
static void step() {               // advance to the next clock event
    double n = nc < nb ? nc : nb;
    Verilated::time((uint64_t)n);
    ps = (uint64_t)n; /*timeInc*/
    bool c = nc <= n, b = nb <= n, rc = false, rb = false;
    if (c) {
        t->clk_cpu = !t->clk_cpu;
        nc += TC / 2;
        rc = t->clk_cpu;
    }
    if (b) {
        t->clk_74a = !t->clk_74a;
        nb += TB / 2;
        rb = t->clk_74a;
    }
    t->eval();
    if (rc)
        cyc_c++;
    if (rb) {
        cyc_b++;
        if (on_b)
            on_b();
        t->eval();
    }
}
static void cpu(int n = 1) {
    uint64_t e = cyc_c + n;
    while (cyc_c < e)
        step();
}
static void brg(int n = 1) {
    uint64_t e = cyc_b + n;
    while (cyc_b < e)
        step();
}
static uint32_t R() {
    static uint64_t s = 0x9e3779b97f4a7c15ull;
    s ^= s << 13;
    s ^= s >> 7;
    s ^= s << 17;
    return s >> 16;
}
static int fails;
static long checks;
#define CHECK(c, ...)                                                                                        \
    do {                                                                                                     \
        checks++;                                                                                            \
        if (!(c)) {                                                                                          \
            if (fails++ < 20) {                                                                              \
                printf("FAIL @%.1fus ", ps / 1e6);                                                           \
                printf(__VA_ARGS__);                                                                         \
                puts("");                                                                                    \
            }                                                                                                \
        }                                                                                                    \
    } while (0)
static const uint32_t W = 1 << 18; // words exercised per die (model has 2 MB per die)
static std::vector<uint32_t> ref(2 * W, 0xDEADDEADu);
static uint32_t addr_of(uint32_t i) { return ((i / W) << 23) | ((i % W) << 2); } // byte address; bit 23 = die
static double last_rd_ns;
static int last_resp;
static uint32_t memw(uint32_t i) {
    auto &m = i / W ? t->rootp->tb_cram0_burst__DOT__chip__DOT__mem1
                    : t->rootp->tb_cram0_burst__DOT__chip__DOT__mem0;
    uint32_t h = (i % W) * 2;
    return m[h] | (uint32_t)m[h + 1] << 16;
}
static void cpu_read(uint32_t i, int beats, bool expect_err = false, bool backp = false) {
    t->araddr = 0x30000000u | (R() & 1 ? 0x08000000u : 0) | addr_of(i);
    t->arlen = beats - 1;
    t->arvalid = 1;
    uint64_t p0 = ps;
    int to = 0;
    while (1) {
        cpu();
        if (t->arready)
            break;
        if (++to > 100000) {
            CHECK(0, "arready timeout");
            exit(1);
        }
    }
    cpu(0);
    t->arvalid = 0;
    for (int b = 0; b < beats; b++) {
        t->rready = 0;
        if (backp)
            cpu(R() % 5);
        to = 0;
        while (!t->rvalid) {
            cpu();
            if (++to > 100000) {
                CHECK(0, "rvalid timeout i=%x", i);
                exit(1);
            }
        }
        uint32_t d = t->rdata;
        last_resp = t->rresp;
        bool last = t->rlast;
        t->rready = 1;
        cpu();
        t->rready = 0;
        if (expect_err)
            CHECK(last_resp == 2, "expected SLVERR, got %d data %08x", last_resp, d);
        else {
            CHECK(last_resp == 0, "resp %d i=%x", last_resp, i + b);
            CHECK(d == ref[i + b], "read i=%x got %08x want %08x chip %08x", i + b, d, ref[i + b],
                  memw(i + b));
        }
        CHECK(last == (b == beats - 1), "rlast");
    }
    last_rd_ns = (ps - p0) / 1000.0;
}
static int cpu_write(uint32_t i, uint32_t d, int strb, bool apply = true) {
    t->awaddr = 0x30000000u | addr_of(i);
    t->awlen = 0;
    t->awvalid = 1;
    t->wdata = d;
    t->wstrb = strb;
    t->wlast = 1;
    t->wvalid = 1;
    int to = 0;
    bool aw = 0, w = 0;
    while (!t->bvalid) {
        cpu();
        if (t->awready) {
            aw = 1;
            t->awvalid = 0;
        }
        if (t->wready) {
            w = 1;
            t->wvalid = 0;
        }
        if (++to > 100000) {
            CHECK(0, "bvalid timeout");
            exit(1);
        }
    }
    int r = t->bresp;
    cpu();
    if (apply)
        for (int k = 0; k < 4; k++)
            if (strb >> k & 1)
                ref[i] = (ref[i] & ~(255u << 8 * k)) | (d & (255u << 8 * k));
    return r;
}
static void wait_idle() {
    int to = 0;
    cpu(4);
    while (!t->idle_cpu) {
        cpu();
        if (++to > 2000000) {
            CHECK(0, "bridge never idle");
            exit(1);
        }
    }
}
static void mode(int cpu_owns) {
    if (getenv("TRC"))
        printf("@%.1f mode %d\n", ps / 1e6, cpu_owns);
    t->mode_cpu = cpu_owns;
    cpu(8 + R() % 12);
}
// host writes a run of words, one every `gap` clk_74a cycles
static void bridge_write(uint32_t i, int n, int gap) {
    if (getenv("TRC"))
        printf("@%.1f bw i=%x n=%d gap=%d\n", ps / 1e6, i, n, gap);
    for (int k = 0; k < n; k++) {
        t->bridge_addr = 0x20000000u | addr_of(i + k);
        t->bridge_wr_data = ref[i + k] = R() * 2654435761u ^ R();
        t->bridge_wr = 1;
        brg();
        t->bridge_wr = 0;
        brg(gap - 1);
    }
}
static int worst_brd;
static void bridge_read(uint32_t i, int limit) {
    if (getenv("TRC"))
        printf("@%.1f br i=%x\n", ps / 1e6, i);
    t->bridge_addr = 0x20000000u | addr_of(i);
    t->bridge_rd = 1;
    brg();
    t->bridge_rd = 0;
    int n = 1;
    uint32_t want = ref[i];
    int got = -1;
    for (; n < limit; n++) {
        if (t->bridge_rd_data == want) {
            if (got < 0)
                got = n;
        } else
            got = -1;
        brg();
    }
    CHECK(t->bridge_rd_data == want, "bridge read i=%x got %08x want %08x chip %08x", i, t->bridge_rd_data,
          want, memw(i));
    if (got > worst_brd)
        worst_brd = got;
}
int main(int c, char **v) {
    Verilated::commandArgs(c, v);
    int rounds = c > 1 && v[1][0] != '+' ? atoi(v[1]) : 300;
    t = new Vtb_cram0_burst;
    nc = TC / 2;
    nb = TB / 2 + 1234;
    t->reset_n = 0;
    t->rready = 0;
    cpu(50);
    t->reset_n = 1;
    int to = 0;
    while (!t->init_done) {
        cpu();
        if (++to > 100000) {
            puts("no init");
            return 1;
        }
    }
    cpu(200);
    // timing first, quiet: 4 KB copy, single random reads, bridge write rate, bridge read latency
    mode(0);
    for (uint32_t i = 0; i < 2 * W; i += W) {
        bridge_write(i, 1500, 40);
        wait_idle();
    }
    {
        int n = 1000;
        uint64_t b0 = cyc_b;
        bridge_write(W / 2, n, 1);
        wait_idle();
        printf("bridge writes drain: %.1f clk_74a per word\n", (cyc_b - b0) / (double)n);
        CHECK(!t->overrun, "overrun after 1000 back-to-back");
    }
    for (int k = 0; k < 50; k++)
        bridge_read(R() % 1500, 60);
    printf("bridge read latency, worst: %d clk_74a\n", worst_brd);
    int lim = worst_brd + 1;
    mode(1);
    {
        uint64_t p0 = ps;
        for (int k = 0; k < 1024; k++)
            cpu_read(k, 1);
        double ns = (ps - p0) / 1000.0;
        printf("CPU sequential 1-word reads: %.0f ns per word, %.1f MB/s (bus master only)\n", ns / 1024,
               4096 / ns * 1000);
    }
    {
        double s = 0, m = 0;
        for (int k = 0; k < 300; k++) {
            cpu_read(R() % 1500 + (R() & 1) * W, 1);
            s += last_rd_ns;
            if (last_rd_ns > m)
                m = last_rd_ns;
            cpu(R() % 200);
        }
        printf("CPU random 1-word reads: mean %.0f, worst %.0f ns\n", s / 300, m);
    }
    long handoffs = 0, midfill = 0, illegal = 0;
    mode(0);
    for (int r = 0; r < rounds && fails < 20; r++) {
        // host phase
        int own = 0;
        for (int k = 0; k < (int)(R() % 4); k++) {
            uint32_t i = (R() % 1200) + (R() & 1) * W;
            int n = 1 + R() % 250;
            bridge_write(i, n, 1 + R() % 30);
            CHECK(!t->overrun, "overrun");
            if (R() & 1)
                wait_idle();
        }
        wait_idle();
        for (int k = 0; k < (int)(R() % 6); k++)
            bridge_read((R() % 1500) + (R() & 1) * W, lim);
        if (R() % 12 == 0) {
            illegal++;
            if (R() & 1)
                cpu_read(R() % 1500, 1, true);
            else
                CHECK(cpu_write(R() % 1500, R(), 15, false) == 2, "write without ownership must fail");
        }
        wait_idle();
        mode(1);
        // CPU phase
        int ops = 5 + R() % 60;
        uint32_t seq = R() % 1300 + (R() & 1) * W;
        for (int k = 0; k < ops; k++) {
            uint32_t i = (R() % 1500) + (R() & 1) * W;
            switch (R() % 8) {
            case 0:
                CHECK(cpu_write(i, R() * 2654435761u, 1 + R() % 15) == 0, "write resp");
                break;
            case 1: {
                uint32_t a = seq & ~31u;
                CHECK(cpu_write(a + R() % 32, R() * 77777u, 15) == 0, "write resp");
            } break; // into the line being read
            case 2:
                cpu_read(i, 1 + R() % 40, false, R() & 1);
                break;
            case 3:
                cpu_read(i, 1);
                break;
            default:
                for (int q = R() % 40; q > 0; q--) {
                    cpu_read(seq % W < 1499 ? seq : seq - 1, 1);
                    seq++;
                    if (seq % W >= 1499)
                        seq -= 1200;
                    if (R() % 9 == 0)
                        cpu(R() % 120);
                }
            }
        }
        // hand over, often right after the first word of a fresh line
        if (R() & 1) {
            cpu_read(((R() % 40) * 32) + (R() & 1) * W, 1);
            if (t->dbg_ctrl_busy)
                midfill++;
        }
        if (R() & 3) {
            if (R() & 1)
                wait_idle();
        }
        t->mode_cpu = 0;
        cpu(8 + R() % 12);
        handoffs++;
    }
    printf("rounds %d, handoffs %ld (%ld with a fill still running), illegal accesses %ld, checks %ld, chip "
           "errors %d, overrun %d\n",
           rounds, handoffs, midfill, illegal, checks, t->chip_errors, t->overrun);
    CHECK(t->chip_errors == 0, "chip model errors");
    CHECK(t->pin_errors == 0, "write waveform: %u violations", t->pin_errors);
    CHECK(!t->overrun, "overrun");
    printf("%s (%d failures)\n", fails ? "FAILED" : "PASSED", fails);
    t->final();
    return fails != 0;
}
