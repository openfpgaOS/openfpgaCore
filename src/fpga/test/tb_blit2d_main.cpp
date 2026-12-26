//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* tb_blit2d_main.cpp -- blit2d.v against blit2d_ref.h (make blit2d).
 * Vblit2d SEED ROUNDS [late] : random sprites, clips, colour and blend tables, memory timing and resets.
 * With "late" the CPU announces the commands before they have reached memory. */
#include "Vblit2d.h"
#include "Vblit2d___024root.h"
#include "verilated.h"
#include "blit2d_ref.h"
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>
#include <deque>
#include <random>
#include <algorithm>
static const uint32_t M = 0x03FFFFFF;
static std::vector<uint8_t> mem(64u << 20), gold(64u << 20);
static Vblit2d *d;
static uint64_t cyc;
static std::mt19937 rng;
static uint32_t rnd(uint32_t n) { return n ? rng() % n : 0; }
static void dump();
#define FAIL(...)                                                                                            \
    do {                                                                                                     \
        printf("FAIL cycle %llu: ", (unsigned long long)cyc);                                                \
        printf(__VA_ARGS__);                                                                                 \
        printf("\n");                                                                                        \
        dump();                                                                                              \
        exit(1);                                                                                             \
    } while (0)

/* memory port as the arbiter offers it: one read at a time, writes posted in whole bursts, answered when they
 * are in memory */
struct Port {
    int lat_lo = 8, lat_hi = 40, gap = 2, wlat_lo = 8, wlat_hi = 60, stall = 0, wstall = 0;
    struct W {
        uint32_t a;
        int n;
        uint32_t data[8];
        uint8_t strb[8];
        uint64_t due;
    };
    std::deque<W> wq;
    bool w_act = false;
    W cur;
    int w_i = 0;
    bool r_act = false;
    std::vector<uint32_t> r_data;
    size_t r_i = 0;
    uint64_t r_due = 0;
    int ar_wait = 0;
    bool ar_seen = false, aw_seen = false;
    uint32_t ar_a = 0, aw_a = 0;
    uint8_t ar_l = 0, aw_l = 0;
    uint64_t reads = 0, rwords = 0, writes = 0, wwords = 0;
    uint32_t lo = 0, hi = 0; /* allowed write range */
    void eval_inputs()
    {
        d->m_arready = d->m_arvalid && !r_act && ar_wait == 0;
        d->m_awready = !w_act && wq.size() < 2 && !(stall && rnd(100) < (uint32_t)stall);
        d->m_wready = w_act && !(wstall && rnd(100) < (uint32_t)wstall);
        d->m_rvalid = 0;
        d->m_rlast = 0;
        d->m_rdata = rng();
        if (r_act && cyc >= r_due) {
            d->m_rvalid = 1;
            d->m_rdata = r_data[r_i];
            d->m_rlast = r_i + 1 == r_data.size();
        }
        d->m_bvalid = 0;
        if (!wq.empty() && cyc >= wq.front().due) {
            W &w = wq.front();
            for (int i = 0; i < w.n; i++)
                for (int k = 0; k < 4; k++)
                    if (w.strb[i] >> k & 1) {
                        uint32_t a = (w.a + 4 * i + k) & M;
                        if (a < lo || a >= hi)
                            FAIL("write outside the picture %07x", a);
                        mem[a] = w.data[i] >> 8 * k;
                    }
            d->m_bvalid = 1;
            wq.pop_front();
            if (!wq.empty())
                wq.front().due = std::max(wq.front().due, cyc + 4);
        }
    }
    void after_edge(bool arv, bool arr, uint32_t ara, uint8_t arl, bool awv, bool awr, uint32_t awa,
                    uint8_t awl, bool wv, bool wr, uint32_t wd, uint8_t ws, bool wl)
    { /* values as they were at the clock edge */
        if (ar_seen && (!arv || ara != ar_a || arl != ar_l))
            FAIL("AR changed while it waited");
        ar_seen = arv && !arr;
        ar_a = ara;
        ar_l = arl;
        if (aw_seen && (!awv || awa != aw_a || awl != aw_l))
            FAIL("AW changed while it waited");
        aw_seen = awv && !awr;
        aw_a = awa;
        aw_l = awl;
        if (r_act && d->m_rvalid) {
            if (++r_i == r_data.size()) {
                r_act = false;
                ar_wait = stall ? rnd(6) : 0;
            } else
                r_due = cyc + (gap ? rnd(gap + 1) : 0);
        } else if (ar_wait)
            ar_wait--;
        if (arv && arr) {
            if (arl > 31)
                FAIL("read of %d words", arl + 1);
            if ((ara & 3) || (ara >> 7) != ((ara + 4 * arl) >> 7))
                FAIL("read crosses 128 bytes: %07x + %d", ara, arl + 1);
            r_act = true;
            r_i = 0;
            r_data.clear();
            for (int i = 0; i <= arl; i++) {
                uint32_t a = (ara + 4 * i) & M;
                r_data.push_back(mem[a] | mem[a + 1] << 8 | mem[a + 2] << 16 | (uint32_t)mem[a + 3] << 24);
            }
            r_due = cyc + lat_lo + rnd(lat_hi - lat_lo + 1);
            reads++;
            rwords += arl + 1;
        }
        if (awv && awr) {
            if (awl > 7)
                FAIL("write of %d words", awl + 1);
            if ((awa & 3) || (awa >> 5) != ((awa + 4 * awl) >> 5))
                FAIL("write crosses 32 bytes: %07x + %d", awa, awl + 1);
            w_act = true;
            w_i = 0;
            cur.a = awa;
            cur.n = awl + 1;
        }
        if (wv && wr) {
            cur.data[w_i] = wd;
            cur.strb[w_i] = ws;
            if (wl != (w_i + 1 == cur.n))
                FAIL("wlast on beat %d of %d", w_i + 1, cur.n);
            if (!ws)
                FAIL("word without strobes");
            if (++w_i == cur.n) {
                cur.due = cyc + wlat_lo + rnd(wlat_hi - wlat_lo + 1);
                if (!wq.empty())
                    cur.due = std::max(cur.due, wq.back().due + 4);
                wq.push_back(cur);
                w_act = false;
                writes++;
                wwords += cur.n;
            }
        }
    }
    bool idle() { return !r_act && !w_act && wq.empty(); }
} port;

static void dump()
{
#define S(x) (unsigned)d->rootp->blit2d__DOT__##x
    printf("  cs %u cw %u head %u tail %u done %u halt %u more %u | f_n %u f_rq %u f_out %u f_room %u f_map "
           "%u | sq_v %u wp %u rp %u rsv %u | rd_busy %u own %u ar %u | sr_n %u left %u run %u nz %u fill %u "
           "need %u x %u y_end %u drop %u | k_v %u g_n %u hw %u hr %u q_full %u | ws %u b_open %u wv %u d_rq "
           "%u b_rq %u l_v %u l_fill %u l_i %u l_b %u d_n %u\n",
           S(cs), S(cw), S(head), S(tail), S(done), S(halt), S(more), S(f_n), S(f_rq), S(f_out), S(f_room),
           S(f_map), S(sq_v), S(sq_wp), S(sq_rp), S(sq_rsv), S(rd_busy), S(rd_own), (unsigned)d->m_arvalid,
           S(sr_n), S(left), S(run), S(run_nz), S(fill), S(need_val), S(x), S(y_end), S(drop), S(k_v), S(g_n),
           S(h_wp), S(h_rp), S(q_full), S(ws), S(b_open), (unsigned)d->m_wvalid, S(d_rq), S(b_rq), S(l_v),
           S(l_fill), S(l_i), S(l_b),
           (unsigned)d->rootp->blit2d__DOT__d_n[0] | (unsigned)d->rootp->blit2d__DOT__d_n[1] << 4);
}
static void tick()
{
    port.eval_inputs();
    d->clk = 0;
    d->eval();
    bool arv = d->m_arvalid, arr = d->m_arready, awv = d->m_awvalid, awr = d->m_awready, wv = d->m_wvalid,
         wr = d->m_wready, wl = d->m_wlast;
    uint32_t ara = d->m_araddr, awa = d->m_awaddr, wd = d->m_wdata;
    uint8_t arl = d->m_arlen, awl = d->m_awlen, ws = d->m_wstrb;
    if (!d->reset_n) {
        d->clk = 1;
        d->eval();
        cyc++;
        return;
    }
    if (!d->gnt && (arv || awv || wv))
        FAIL("memory access without the port");
    bool rq = d->req, gn = d->gnt;
    static int gw = 0;
    d->clk = 1;
    d->eval();
    cyc++;
    port.after_edge(arv, arr, ara, arl, awv, awr, awa, awl, wv, wr, wd, ws, wl);
    /* port owner: granted some clocks after the request, taken back once req has fallen */
    if (!rq) {
        d->gnt = 0;
        gw = rnd(12);
    } else if (!gn) {
        if (gw)
            gw--;
        else
            d->gnt = 1;
    }
}
static void wreg(int a, uint32_t v)
{
    d->reg_wr = 1;
    d->reg_addr = a;
    d->reg_wdata = v;
    tick();
    d->reg_wr = 0;
    if (rnd(2))
        tick();
}
static void put32(std::vector<uint8_t> &m, uint32_t a, uint32_t v)
{
    for (int i = 0; i < 4; i++)
        m[(a + i) & M] = v >> 8 * i;
}

static uint32_t RING = 0x1230000, BLEND = 0x0205300, MAPS = 0x0301000, SRC = 0x2000000, PIC = 0x3000000;
static const uint32_t PICLEN = 640 * 480;
static void golden(const Cmd &c, Stat &st)
{
    blit_ref(
        c, BLEND, [](uint32_t a) { return gold[a & M]; },
        [](uint32_t a, uint8_t v) {
            a &= M;
            if (a < port.lo || a >= port.hi) {
                printf("the test draws outside the picture: %07x\n", a);
                exit(2);
            }
            gold[a] = v;
        },
        st);
}
static void compare(const char *what)
{
    if (!memcmp(&mem[port.lo], &gold[port.lo], port.hi - port.lo))
        return;
    int n = 0;
    for (uint32_t a = port.lo; a < port.hi; a++)
        if (mem[a] != gold[a]) {
            if (n++ < 10)
                printf("  %07x (x %d y %d): %02x, right %02x\n", a, (a - PIC) % 640, (a - PIC) / 640, mem[a],
                       gold[a]);
        }
    FAIL("%s: %d wrong bytes", what, n);
}

/* one random sprite: run data for width x height with holes, fills and literal runs, sometimes past the row
 * end */
static void sprite(uint32_t &src, uint32_t &len, int width, int height, int style)
{
    std::vector<uint8_t> o;
    int x = 0, y = 0;
    int skip = 0;
    auto flush = [&]() {
        while (skip > 0) {
            int k = std::min(skip, 1 + (int)rnd(127));
            if (rnd(4))
                k = std::min(skip, 127);
            o.push_back(k);
            skip -= k;
        }
    };
    if (style == 3 && rnd(2))
        o.push_back(0);
    while (y < height) {
        int left = width - x, k = rnd(style == 1 ? 6 : 40);
        if (rnd(3) == 0)
            k = left;
        switch (rnd(style == 2 ? 6 : 3)) {
        case 0:
            k = std::min(k, left);
            skip += k;
            x += k;
            break; /* hole */
        case 1:
            if (!k)
                k = 1;
            if (!(style == 2 && rnd(8) == 0))
                k = std::min(k, left);
            k = std::min(k, 63);
            flush();
            o.push_back(0xBF - k);
            o.push_back(rnd(4) ? rng() : 0);
            x += k;
            break;
        default:
            if (!k)
                k = 1;
            if (!(style == 2 && rnd(8) == 0))
                k = std::min(k, left);
            k = std::min(k, 65);
            flush();
            o.push_back(256 - k);
            for (int i = 0; i < k; i++)
                o.push_back(rnd(3) ? rng() : rnd(2) ? 7 : 0);
            x += k;
            break;
        }
        while (x >= width) {
            x -= width;
            y++;
        }
    }
    if (rnd(2))
        flush();
    src = SRC + rnd(0x100000) * 4 + rnd(4);
    if (o.size() > 65000)
        o.resize(65000);
    len = o.size();
    if (rnd(10) == 0 && len > 3)
        len -= rnd(3);
    for (size_t i = 0; i < o.size(); i++) {
        mem[src + i] = gold[src + i] = o[i];
    }
}

static int run_rand(uint32_t seed, int rounds, bool late)
{
    rng.seed(seed);
    Stat st{};
    uint64_t c0 = 0;
    int resets = 0;
    for (auto &b : {BLEND, MAPS})
        for (uint32_t i = 0; i < 65536 + 16; i++)
            mem[b + i] = gold[b + i] = rng();
    port.lo = PIC;
    port.hi = PIC + PICLEN;
    for (uint32_t i = 0; i < PICLEN; i++)
        mem[PIC + i] = gold[PIC + i] = rng();
    d->reset_n = 0;
    d->cpu_reset_n = 1;
    d->reg_wr = 0;
    d->gnt = 0;
    for (int i = 0; i < 5; i++)
        tick();
    d->reset_n = 1;
    tick();
    uint32_t n = 0;
    bool fresh = true;
    for (int r = 0; r < rounds; r++) {
        if (fresh) {
            for (int i = 0; i < 2048; i++)
                put32(mem, RING + 32 * i, 0); /* as the driver must: old tags would match */
            wreg(0, 1);
            wreg(1, RING);
            wreg(4, BLEND);
            n = 0;
            fresh = false;
            int w = 0;
            while ((d->reg_done & 0x8000FFFF) != 0 && w++ < 3000)
                tick();
            if (d->reg_done & 0xFFFF)
                FAIL("DONE is not 0 after a reset");
            if (d->reg_done >> 31)
                FAIL("busy after a reset");
        }
        port.lat_lo = 1 + rnd(20);
        port.lat_hi = port.lat_lo + rnd(50);
        port.gap = rnd(4);
        port.wlat_lo = 1 + rnd(20);
        port.wlat_hi = port.wlat_lo + rnd(200);
        port.stall = rnd(3) ? 0 : 30;
        port.wstall = rnd(3) ? 0 : 30;
        bool tables = rnd(3) == 0;
        if (tables)
            for (int i = 0; i < 3000; i++) {
                uint32_t a = (rnd(2) ? BLEND : MAPS) + rnd(65536);
                mem[a] = gold[a] = rng();
            }
        int k = 1 + rnd(24);
        std::vector<Cmd> cs;
        int style = rnd(4), pix = rnd(4);
        for (int i = 0; i < k; i++) {
            Cmd c{};
            int width = rnd(4) == 0 ? 1 + rnd(16) : rnd(3) ? 64 : 1 + rnd(300), height = 1 + rnd(40);
            uint32_t src, len;
            sprite(src, len, width, height, style);
            int margin = 70, px = margin + rnd(std::max(1, 640 - width - 2 * margin)),
                py = height + 5 + rnd(480 - height - 10);
            uint32_t dst = PIC + py * 640 + px;
            int x0 = 0, x1 = rnd(2) ? 1023 : width, y0 = 0, y1 = height;
            if (rnd(3) == 0) {
                x0 = rnd(width + 1);
                x1 = x0 + rnd(width + 2 - x0);
            }
            if (rnd(3) == 0) {
                y0 = rnd(height);
                y1 = y0 + rnd(height - y0 + 1);
            }
            c.w[0] = blit_tag(n + i);
            c.w[1] = ((MAPS + 256 * (pix ? rnd(20) : rnd(200))) & 0x03FFFF00) | (rnd(4) ? 1 : 0) |
                     (rnd(3) == 0 ? 2 : 0) | (i == 0 && tables ? 4 : 0) | (rnd(40) == 0 ? 4 : 0) |
                     (rnd(4) == 0 ? 8 : 0);
            c.w[2] = dst;
            c.w[3] = width | x0 << 10 | (uint32_t)x1 << 20;
            c.w[4] = y0 | y1 << 10 | 640u << 20;
            c.w[5] = len;
            c.w[6] = src;
            c.w[7] = rng();
            cs.push_back(c);
        }
        auto put = [&](int i) {
            uint32_t a = RING + ((n + i) & 2047) * 32;
            for (int j = 0; j < 8; j++)
                put32(mem, a + 4 * j, cs[i].w[j]);
        };
        for (auto &c : cs)
            golden(c, st);
        c0 = cyc;
        if (late) {
            wreg(2, (n + k) & 0xFFFF);
            for (int i = 0; i < k; i++) {
                int w = rnd(300);
                while (w--)
                    tick();
                put(i);
            }
        } else {
            for (int i = 0; i < k; i++)
                put(i);
            if (rnd(2))
                wreg(2, (n + k) & 0xFFFF);
            else
                for (int i = 0; i < k; i++) {
                    wreg(2, (n + i + 1) & 0xFFFF);
                    int w = rnd(200);
                    while (w--)
                        tick();
                }
        }
        n += k;
        if (rnd(12) == 0) { /* a reset in the middle, by software or of the CPU */
            int w = rnd(3000);
            while (w--)
                tick();
            resets++;
            if (rnd(2)) {
                d->cpu_reset_n = 0;
                for (int i = 0; i < 3; i++)
                    tick();
                d->cpu_reset_n = 1;
            } else
                wreg(0, 1);
            w = 0;
            while (d->reg_done >> 31) {
                tick();
                if (++w > 20000)
                    FAIL("busy for ever after a reset");
            }
            for (int i = 0; i < 50; i++)
                tick();
            if (!port.idle())
                FAIL("memory accesses after the reset");
            if (d->reg_done & 0xFFFF)
                FAIL("DONE after a reset");
            memcpy(&gold[port.lo], &mem[port.lo], PICLEN);
            fresh = true;
            continue;
        }
        uint64_t t0 = cyc;
        while ((d->reg_done & 0xFFFF) != (n & 0xFFFF)) {
            tick();
            if (cyc - t0 > 3000000)
                FAIL("no end: done %04x of %04x, state %d", d->reg_done & 0xFFFF, n & 0xFFFF,
                     d->rootp->blit2d__DOT__cs);
        }
        compare("random round");
        if (rnd(2))
            for (int i = 0; i < 30; i++)
                tick();
        if (rnd(4) == 0) {
            int w = 0;
            while (d->reg_done >> 31) {
                tick();
                if (++w > 500)
                    FAIL("still busy after the last command");
            }
            if (!port.idle())
                FAIL("not idle");
        }
    }
    printf("ok seed %u: %d rounds, %llu commands, %llu pixels, %llu blended, %llu hidden, %d resets, %llu "
           "cycles\n",
           seed, rounds, (unsigned long long)st.cmds, (unsigned long long)st.px,
           (unsigned long long)st.blended, (unsigned long long)st.hidden, resets, (unsigned long long)cyc);
    return 0;
}

int main(int ac, char **av)
{
    if (ac < 3) {
        fprintf(stderr, "usage: Vblit2d SEED ROUNDS [late]\n");
        return 2;
    }
    Verilated::randReset(2);
    Verilated::randSeed(atoi(av[1]) + 1);
    d = new Vblit2d;
    return run_rand(atoi(av[1]), atoi(av[2]), ac > 3);
}
