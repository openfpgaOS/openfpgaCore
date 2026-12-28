//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
//
// Random traffic through the SDRAM path of the os30 core (tb_sdram_path.v).
// The masters write to 16 rows in each bank, each master to its own rows, and
// read everywhere.  Checked:
//   - a GPU write is answered once, in order, and only when its bytes are in the chip;
//   - a read returns every byte as of its request or newer, with RLAST on the last word
//     (the picture output, which overtakes waiting writes: as the chip had it, or newer);
//   - the chip only takes bytes that somebody wrote, in their order, and holds the last ones at the end;
//   - a refused group (a word lost before the slave) is answered and changes nothing;
//   - no request waits longer than LIMIT clocks (the CPU: CPU_LIMIT), and everything is quiet at the end;
//   - the chip's timing limits.
//
//   Vtb_sdram_path [first_seed] [last_seed] [clocks per seed]
//
#include "Vtb_sdram_path.h"
#include "verilated.h"
#ifndef RN
#define RN 3
#define RM 2
#endif
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <vector>

static const uint32_t ROW0 = 0x340, BYTES = 1u << 17;      // index of a byte: bank 2, row 4, column 11 bits
static const uint64_t LIMIT = 20000, CPU_LIMIT = 5000;     // longest wait of a request; the CPU stands still while it waits
static uint32_t addr_of(uint32_t i) { return (i >> 15) << 24 | (ROW0 + ((i >> 11) & 15)) << 11 | (i & 2047); }
static int32_t index_of(uint32_t a) {
    uint32_t r = ((a >> 11) & 0x1fff) - ROW0;
    return (a >> 26) || r > 15 ? -1 : (int32_t)((a >> 24 & 3) << 15 | r << 11 | (a & 2047));
}

struct Rng {
    uint64_t s;
    uint32_t next() { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return (uint32_t)(s >> 16); }
    uint32_t below(uint32_t n) { return (uint32_t)(((uint64_t)next() * n) >> 32); }
    bool permille(uint32_t p) { return below(1000) < p; }
    template <class T, size_t N> T pick(const T (&a)[N]) { return a[below(N)]; }
};

struct History { uint32_t seq[16]; uint16_t val[16]; uint32_t n; };   // the last 16 writes of a byte; value 0x100 = never written
struct Write { uint32_t idx; int n, sent; uint32_t d[16]; uint8_t st[16]; uint32_t seq; bool aw_done, early_w, left, refused; uint64_t t; };
struct Read { uint32_t idx; int n, got; bool wrap, open; std::vector<uint32_t> min; uint64_t t; };
struct Profile {
    uint32_t w0, w0_kind, w0_stall, w0_out, r0, r1, w1, r2, w2, w2_stall, r3, rstall, scan, scan_len, behind, lines, withdraw, drop;
};

struct Bench {
    Vtb_sdram_path *tb; Rng rng; uint32_t seed;
    std::vector<History> hist; std::vector<uint32_t> done, held; std::vector<uint8_t> chip;   // done: newest answered write of a byte, held: the write the chip has (or one before it with the same value)
    std::deque<Write> w0; Write w1{}, w2{}; bool w1_on = false, w2_on = false;
    Read r[5]{}; bool r_ar[5] = {};                       // 0..3 the masters, 4 the picture output
    uint32_t seq = 0; uint64_t clk = 0, ram = 0; Profile p{}; bool traffic = false, verbose = getenv("VERBOSE") != nullptr; int errors = 0;
    std::vector<uint32_t> hot[3]; uint64_t scan_next = 0, words_w0 = 0, words_all = 0, n_b0 = 0, n_refused = 0, n_reads = 0, n_withdrawn = 0, overflow = 0, longest[8] = {}, total[8] = {}, number[8] = {};
    uint64_t n_scan = 0;

    void waited(int m, uint64_t since) { uint64_t d = clk - since; if (d > longest[m]) longest[m] = d; total[m] += d; number[m]++; }
    double mean(int m) const { return number[m] ? (double)total[m] / number[m] : 0; }
    void fail(const char *what, long a = 0, long b = 0) {
        if (errors++ < 8) printf("  seed %u clock %llu: %s (%lx, %lx)\n", seed, (unsigned long long)clk, what, a, b);
    }
    uint32_t newest(uint32_t b) const { const History &h = hist[b]; for (uint32_t k = 1; k <= 16 && k <= h.n; k++) if (h.val[(h.n - k) & 15] < 0x100) return h.val[(h.n - k) & 15]; return 0x100; }
    bool allowed(uint32_t b, uint8_t v, uint32_t min) {
        const History &h = hist[b];
        for (uint32_t k = 1; k <= 16 && k <= h.n; k++) { uint32_t e = (h.n - k) & 15; if (h.seq[e] < min) return false; if (h.val[e] == v) return true; }
        if (h.n > 16) { overflow++; return true; }
        return false;
    }
    uint32_t written_by(uint32_t b, uint8_t v) {           // the first write of this value after the one the chip has
        const History &h = hist[b]; uint32_t n = h.n < 16 ? h.n : 16;
        for (uint32_t k = n; k >= 1; k--) { uint32_t e = (h.n - k) & 15; if (h.val[e] == v && h.seq[e] >= held[b]) return h.seq[e]; }
        if (h.n > 16) { overflow++; return held[b]; }
        return ~0u;
    }
    void note(uint32_t b, uint8_t v, uint32_t s) { History &h = hist[b]; h.seq[h.n & 15] = s; h.val[h.n & 15] = v; h.n++; }

    // a place for n words in the rows of a master (0..2) or anywhere (3)
    uint32_t place(int m, int n, bool line) {
        static const int first[4] = {0, 6, 12, 0}, rows[4] = {6, 6, 4, 16};
        if (m == 3) m = rng.below(3);
        if (hot[m].size() < p.lines || rng.permille(20)) {
            uint32_t l = rng.below(4) << 15 | (first[m] + rng.below(rows[m])) << 11 | rng.below(32) << 6;
            if (hot[m].size() < p.lines) hot[m].push_back(l); else hot[m][rng.below(hot[m].size())] = l;
        }
        uint32_t i = hot[m][rng.below(hot[m].size())]; if (!line) i += rng.below(16) * 4;
        uint32_t end = (i & ~0x7fffu) | (first[m] + rows[m]) << 11;           // stay in the master's rows; rows may be crossed
        if (i + 4 * n > end) i = end - 4 * n;
        return i;
    }
    void make_write(Write &w, int m, int n, bool line, int strobes) {        // strobes: 0 all bytes, 1 holes, 2 random
        w = Write(); w.n = n; w.idx = place(m, n, line); w.seq = ++seq; w.t = clk;
        for (int k = 0; k < n; k++) {
            w.d[k] = rng.next(); w.st[k] = strobes == 0 ? 15 : strobes == 1 ? (rng.permille(300) ? 0 : 15) : rng.below(16);
            for (int b = 0; b < 4; b++) if (w.st[k] >> b & 1) note(w.idx + 4 * k + b, w.d[k] >> 8 * b, w.seq);
        }
        words_all += n;
    }
    void complete(const Write &w, bool committed) {
        for (int k = 0; k < w.n; k++) for (int b = 0; b < 4; b++) if (w.st[k] >> b & 1) {
            uint32_t i = w.idx + 4 * k + b;
            if (committed && !allowed(i, chip[i], w.seq)) fail("answered before the byte was in the chip", addr_of(i), chip[i]);
            if (done[i] < w.seq) done[i] = w.seq;
        }
    }
    void refuse(Write &w) {
        w.refused = true; n_refused++;
        for (int k = 0; k < w.n; k++) for (int b = 0; b < 4; b++) if (w.st[k] >> b & 1) {
            History &h = hist[w.idx + 4 * k + b];
            for (uint32_t e = 0; e < 16; e++) if (h.seq[e] == w.seq) h.val[e] = 0x100;
        }
    }
    uint32_t word_index(const Read &x, int k) const { return x.wrap ? (x.idx & ~63u) | ((x.idx + 4 * k) & 63) : x.idx + 4 * k; }
    void make_read(int m, int n, bool line, bool wrap) {
        Read &x = r[m]; x.n = n; x.got = 0; x.wrap = wrap; x.open = true; x.t = clk; x.idx = place(3, wrap ? 1 : n, line && !wrap);
        x.min.resize(4 * n); for (int k = 0; k < n; k++) for (int b = 0; b < 4; b++) x.min[4 * k + b] = done[word_index(x, k) + b];
        n_reads++; words_all += n;
    }
    void beat(int m, uint32_t d, bool last) {
        Read &x = r[m];
        if (!x.open || (m < 4 && r_ar[m])) { fail("data nobody asked for", m, d); return; }
        for (int b = 0; b < 4; b++) if (!allowed(word_index(x, x.got) + b, d >> 8 * b, x.min[4 * x.got + b])) { fail("wrong data", m << 8 | x.got, addr_of(word_index(x, x.got) + b)); break; }
        x.got++;
        if (last != (x.got == x.n)) fail("RLAST", m, x.got);
        if (x.got == x.n) { x.open = false; waited(m, x.t); }
    }

    void new_profile() {
        static const uint32_t rate[] = {0, 3, 20, 100, 400, 1000}, stall[] = {0, 0, 0, 100, 500}, spots[] = {2, 6, 24, 96};
        p.w0 = rng.pick(rate); p.w0_kind = rng.below(6); p.w0_stall = rng.pick(stall); p.w0_out = 1 + rng.below(8);
        p.r0 = rng.pick(rate); p.r1 = rng.pick(rate); p.w1 = rng.pick(rate); p.r2 = rng.pick(rate) / 4; p.w2 = rng.pick(rate) / 4; p.w2_stall = rng.pick(stall);
        p.r3 = rng.pick(rate) / 20; p.rstall = rng.pick(stall); p.scan = rng.below(4); p.scan_len = 8 << rng.below(4); p.behind = rng.below(3); p.lines = rng.pick(spots);
        p.withdraw = rng.permille(300) ? 20 : 0; p.drop = rng.permille(250) ? 30 : 0;
        for (auto &h : hot) h.clear();
    }

    // ---- the masters' side, 95 MHz ----
    void sample() {                                        // just before the edge
        if (tb->drop_now) for (auto &w : w0) if (!w.left) { if (!w.refused) refuse(w); break; }
        if (tb->tap_group) { bool any = false; for (auto &w : w0) if (!w.left) { w.left = any = true; break; } if (!any) fail("a group nobody wrote"); }
        if (tb->m0_arvalid && tb->m0_arready) r_ar[0] = false;
        if (tb->m1_arvalid && tb->m1_arready) r_ar[1] = false;
        if (tb->m2_arvalid && tb->m2_arready) r_ar[2] = false;
        if (tb->m3_arvalid && tb->m3_arready) r_ar[3] = false;
        if (tb->m0_rvalid) beat(0, tb->m0_rdata, tb->m0_rlast);
        if (tb->m1_rvalid && tb->m1_rready) beat(1, tb->m1_rdata, tb->m1_rlast);
        if (tb->m2_rvalid && tb->m2_rready) beat(2, tb->m2_rdata, tb->m2_rlast);
        if (tb->m3_rvalid && tb->m3_rready) beat(3, tb->m3_rdata, tb->m3_rlast);
        if (tb->m0_awvalid && tb->m0_awready) for (auto &w : w0) if (!w.aw_done) { w.aw_done = true; break; }
        if (tb->m0_wvalid && tb->m0_wready) for (auto &w : w0) if (w.sent < w.n) { w.sent++; words_w0++; break; }
        if (tb->m0_bvalid) {
            if (w0.empty() || !w0.front().left) fail("an answer without a write", w0.size());
            else { Write &w = w0.front(); if (!w.refused) complete(w, true); waited(5, w.t); w0.pop_front(); n_b0++; }
        }
        if (w1_on && tb->m1_awvalid && tb->m1_awready) w1.aw_done = true;
        if (w1_on && tb->m1_wvalid && tb->m1_wready) w1.sent++;
        if (tb->m1_bvalid) { if (!w1_on || !w1.aw_done || w1.sent != w1.n) fail("CPU answer without a write"); else { if (tb->m1_bresp) fail("CPU write refused"); complete(w1, false); w1_on = false; if (verbose && clk - w1.t > 4000) printf("  CPU write of %d words waited %llu clocks until %llu (bench clock): rates w0 %u kind %u stall %u out %u, r0 %u r1 %u w1 %u r2 %u w2 %u r3 %u rstall %u scan %u/%u behind %u lines %u withdraw %u\n", w1.n, (unsigned long long)(clk - w1.t), (unsigned long long)clk, p.w0, p.w0_kind, p.w0_stall, p.w0_out, p.r0, p.r1, p.w1, p.r2, p.w2, p.r3, p.rstall, p.scan, p.scan_len, p.behind, p.lines, p.withdraw); waited(6, w1.t); } }
        if (w2_on && tb->m2_awvalid && tb->m2_awready) w2.aw_done = true;
        if (w2_on && tb->m2_wvalid && tb->m2_wready) w2.sent++;
        if (tb->m2_bvalid) { if (!w2_on || !w2.aw_done || w2.sent != w2.n) fail("bridge answer without a write"); else { if (tb->m2_bresp) fail("bridge write refused"); complete(w2, true); w2_on = false; waited(7, w2.t); } }
    }
    void drive() {                                         // just after the edge
        // GPU writes: whole lines (all bytes or with holes), short bursts at any word, single words, pairs
        if (traffic && w0.size() < p.w0_out && rng.permille(p.w0)) {
            int kind = p.w0_kind == 5 ? rng.below(5) : p.w0_kind; Write w;
#ifdef SHORT_BURSTS
            const int most = 8;
#else
            const int most = 16;
#endif
            if (kind == 0) make_write(w, 0, most, true, 0); else if (kind == 1) make_write(w, 0, most, true, 1); else if (kind == 2) make_write(w, 0, 1 + rng.below(most), false, 2);
            else if (kind == 3) make_write(w, 0, 1, false, 2); else make_write(w, 0, 2, false, rng.below(3));
            w.early_w = rng.permille(300); w0.push_back(w);
        }
        tb->m0_awvalid = 0; tb->m0_wvalid = 0;
        for (auto &w : w0) if (!w.aw_done) { tb->m0_awvalid = 1; tb->m0_awaddr = addr_of(w.idx); tb->m0_awlen = w.n - 1; break; }
        for (auto &w : w0) if (w.sent < w.n) {
            if ((w.aw_done || w.early_w) && !(w.sent && rng.permille(p.w0_stall))) { tb->m0_wvalid = 1; tb->m0_wdata = w.d[w.sent]; tb->m0_wstrb = w.st[w.sent]; tb->m0_wlast = w.sent == w.n - 1; }
            break;
        }
        // reads of the four masters: lines from the wanted word on, single words, other lengths
        const uint32_t rate[4] = {p.r0, p.r1, p.r2, p.r3};
        for (int m = 0; m < 4; m++) if (traffic && !r[m].open && !(m == 2 && w2_on) && rng.permille(rate[m])) {   // master 2 has one request at a time
            uint32_t k = rng.below(10);
            if (m == 3) make_read(m, 1 + rng.below(8), false, false); else if (k < 5) make_read(m, 16, true, true); else if (k < 7) make_read(m, 1, false, false);
            else if (k < 9 || m == 1 || p.rstall) make_read(m, 1 + rng.below(16), false, false);   // the bridge holds two reads of 16 words, longer ones need masters that never pause
            else make_read(m, 1 + rng.below(64), false, false);
            r_ar[m] = true;
        }
        for (int m = 0; m < 2; m++) if (r_ar[m] && r[m].open && clk > r[m].t && rng.permille(p.withdraw)) { r_ar[m] = false; r[m].open = false; n_withdrawn++; }   // the master was reset
        auto ar = [&](int m) { return addr_of(r[m].idx) | (r[m].wrap ? 1u : 0u); };
        tb->m0_arvalid = r_ar[0]; tb->m1_arvalid = r_ar[1]; tb->m2_arvalid = r_ar[2]; tb->m3_arvalid = r_ar[3];
        if (r_ar[0]) { tb->m0_araddr = ar(0); tb->m0_arlen = r[0].n - 1; } if (r_ar[1]) { tb->m1_araddr = ar(1); tb->m1_arlen = r[1].n - 1; }
        if (r_ar[2]) { tb->m2_araddr = ar(2); tb->m2_arlen = r[2].n - 1; } if (r_ar[3]) { tb->m3_araddr = ar(3); tb->m3_arlen = r[3].n - 1; }
        tb->m1_rready = !rng.permille(p.rstall); tb->m2_rready = !rng.permille(p.rstall); tb->m3_rready = !rng.permille(p.rstall);
        // CPU writes: a line or a word, offered with all its data
        if (traffic && !w1_on && rng.permille(p.w1)) { if (rng.permille(600)) make_write(w1, 1, 16, true, 0); else make_write(w1, 1, 1, false, 2); w1_on = true; }
        tb->m1_awvalid = w1_on && !w1.aw_done; tb->m1_wvalid = w1_on && w1.sent < w1.n;
        if (w1_on) { tb->m1_awaddr = addr_of(w1.idx); tb->m1_awlen = w1.n - 1; if (w1.sent < w1.n) { tb->m1_wdata = w1.d[w1.sent]; tb->m1_wstrb = w1.st[w1.sent]; tb->m1_wlast = w1.sent == w1.n - 1; } }
        // writes that may pause between two words
        if (traffic && !w2_on && !r[2].open && rng.permille(p.w2)) { if (rng.permille(500)) make_write(w2, 2, 1 + rng.below(16), false, 2); else make_write(w2, 2, 1, false, 0); w2_on = true; }
        tb->m2_awvalid = w2_on && !w2.aw_done; tb->m2_wvalid = w2_on && w2.sent < w2.n && !rng.permille(p.w2_stall);
        if (w2_on) { tb->m2_awaddr = addr_of(w2.idx); tb->m2_awlen = w2.n - 1; if (w2.sent < w2.n) { tb->m2_wdata = w2.d[w2.sent]; tb->m2_wstrb = w2.st[w2.sent]; tb->m2_wlast = w2.sent == w2.n - 1; } }
        tb->gpu_behind = p.behind == 2 ? rng.permille(500) : p.behind; tb->drop_en = traffic && rng.permille(p.drop);
        for (int m = 0; m < 5; m++) if (r[m].open && clk - r[m].t > (m == 1 ? CPU_LIMIT : LIMIT)) { fail("a read waits too long", m, r[m].got); r[m].t = clk; }
        if (!w0.empty() && clk - w0.front().t > LIMIT) { fail("a GPU write waits too long", w0.size(), w0.front().sent); w0.front().t = clk; }
        if ((w1_on && clk - w1.t > CPU_LIMIT) || (w2_on && clk - w2.t > LIMIT)) { fail("a write waits too long", w1_on, w2_on); w1.t = w2.t = clk; }
    }

    // ---- memory side, 142.5 MHz ----
    void sample_ram() {
        if (tb->wr_evt && (tb->wr_evt_dqm & 3) != 3) {
            int32_t i = index_of((uint32_t)tb->wr_evt_addr << 1);
            if (i < 0) fail("a write outside of all rows", (uint32_t)tb->wr_evt_addr << 1, tb->wr_evt_data);
            else for (int b = 0; b < 2; b++) if (!(tb->wr_evt_dqm >> b & 1)) {
                uint32_t s = written_by(i + b, tb->wr_evt_data >> 8 * b); if (s == ~0u) fail("a byte nobody wrote, or an old one again", addr_of(i + b), tb->wr_evt_data >> 8 * b & 255); else held[i + b] = s; chip[i + b] = tb->wr_evt_data >> 8 * b;
            }
        }
        if (tb->scan_valid) { if (r[4].got < r[4].n) beat(4, tb->scan_data, r[4].got == r[4].n - 1); else fail("too much picture data"); }
        if (tb->scan_done) { if (r[4].open) fail("picture burst ended early", r[4].got, r[4].n); static const uint32_t gap[4] = {4000, 700, 120, 0}; scan_next = ram + 2 + rng.below(1 + gap[p.scan]); r_ar[4] = false; }
    }
    void drive_ram() {
        tb->scan_rd = 0;
        if (traffic && !r_ar[4] && ram >= scan_next) {     // address first, the request a clock later
            if (!r[4].open) { make_read(4, p.scan_len, false, false); r[4].open = true; tb->scan_addr = addr_of(r[4].idx) >> 1; tb->scan_len = p.scan_len; scan_next = ram + 1; r[4].got = -1; }
            else { r[4].got = 0; tb->scan_rd = 1; r_ar[4] = true; n_scan++; for (int k = 0; k < r[4].n; k++) for (int b = 0; b < 4; b++) r[4].min[4 * k + b] = held[word_index(r[4], k) + b]; }   // it overtakes what still waits for the chip
        }
    }

    unsigned t = 0;
    void step() {                                          // clk: period 6 steps, clk_ram: period 4 steps
        bool sr = t % (2*RN) == 0, sf = t % (2*RN) == RN, rr = t % (2*RM) == 0, rf = t % (2*RM) == RM;
#ifdef FRAME
        if (t == 0) tb->clk_frame = 1; if (t == RN) tb->clk_frame = 0;
#endif
        t = (t + 1) % (2*RN*RM);
        if (sr) sample(); if (rr) sample_ram();
        if (sr) tb->clk = 1; if (sf) tb->clk = 0; if (rr) tb->clk_ram = 1; if (rf) tb->clk_ram = 0;
        if (sr || sf || rr || rf) tb->eval();
        if (sr) { clk++; drive(); } if (rr) { ram++; drive_ram(); }
        if (sr || rr) tb->eval();
    }
    bool settle(uint64_t most) {
        traffic = false; uint64_t quiet = 0, end = clk + most;
        while (quiet < 300 && clk < end) { uint64_t c = clk; step(); if (clk != c) quiet = tb->tap_quiet && w0.empty() && !w1_on && !w2_on && !r[0].open && !r[1].open && !r[2].open && !r[3].open && (!r[4].open || r[4].got < 0) ? quiet + 1 : 0; }
        if (r[4].open && r[4].got < 0) r[4].open = false;  // a picture burst that was prepared, not started
        if (quiet < 300) { fail("does not come to rest", w0.size(), tb->tap_quiet); return false; }
        for (uint32_t i = 0; i < BYTES; i++) if (chip[i] != newest(i)) { fail("last write missing", addr_of(i), chip[i]); if (errors > 8) break; }
        return true;
    }
    int run(uint32_t s, uint64_t clocks) {
        seed = s; rng.s = 0x9e3779b97f4a7c15ull * (s + 1); hist.assign(BYTES, History()); done.assign(BYTES, 0); held.assign(BYTES, 0); chip.assign(BYTES, 0);
        tb = new Vtb_sdram_path; tb->reset_n = 0;
        // preload while the path is in reset; the chip takes one word per clock
        for (uint32_t i = 0; i < BYTES; i += 4) {
            uint32_t v = rng.next(); for (int b = 0; b < 4; b++) { note(i + b, v >> 8 * b, 0); chip[i + b] = v >> 8 * b; }
            tb->bd_we = 1; tb->bd_addr = addr_of(i) >> 2; tb->bd_data = v; tb->clk_ram = 0; tb->eval(); tb->clk_ram = 1; tb->eval();
        }
        tb->bd_we = 0; tb->clk_ram = 0; tb->clk = 0; tb->eval();
        for (int k = 0; k < 120; k++) step();
        tb->reset_n = 1; for (uint64_t e = clk + 40000; clk < e;) step();              // the chip's start-up
        uint64_t t0 = clk;
        while (clk - t0 < clocks && errors < 8) {
            new_profile(); traffic = true; for (uint64_t e = clk + 4000 + rng.below(8000); clk < e && errors < 8;) step();
            if (rng.permille(300) && !settle(4 * LIMIT)) break;
        }
        if (errors < 8) settle(4 * LIMIT);
        tb->final();
        printf("seed %3u: %8llu clocks, %7llu GPU writes, %7llu reads, %6llu picture bursts, %4llu refused, %4llu withdrawn, longest wait GPU %llu/%llu CPU %llu/%llu bridge %llu/%llu audio %llu picture %llu; chip limits %u, model %u%s%s\n", s,
               (unsigned long long)(clk - t0), (unsigned long long)n_b0, (unsigned long long)n_reads, (unsigned long long)n_scan, (unsigned long long)n_refused, (unsigned long long)n_withdrawn, (unsigned long long)longest[0], (unsigned long long)longest[5],
               (unsigned long long)longest[1], (unsigned long long)longest[6], (unsigned long long)longest[2], (unsigned long long)longest[7], (unsigned long long)longest[3], (unsigned long long)longest[4], tb->limit_errors, tb->chip_errors,
               overflow ? ", history too short" : "", errors ? "  FAILED" : "");
        if (tb->bridge_errors) printf("  seed %u: a queue of the bridge overflowed %u times\n", s, tb->bridge_errors);
        printf("  mean waits: GPU read %.1f write %.1f, CPU read %.1f write %.1f, bridge read %.1f write %.1f, audio %.1f, picture %.1f; words per clock %.4f\n", mean(0), mean(5), mean(1), mean(6), mean(2), mean(7), mean(3), mean(4), (double)words_all / (clk - t0));
        int bad = errors || tb->limit_errors || tb->chip_errors || tb->bridge_errors; delete tb; return bad;
    }
};

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    int a[3] = {1, 8, 400000}, n = 0; for (int i = 1; i < argc && n < 3; i++) if (argv[i][0] != '+') a[n++] = atoi(argv[i]);
    int bad = 0; for (int s = a[0]; s <= a[1]; s++) { Bench b; bad += b.run(s, a[2]); fflush(stdout); }
    printf("=== Results: %d passed, %d failed ===\n", a[1] - a[0] + 1 - bad, bad);
    return bad ? 1 : 0;
}
