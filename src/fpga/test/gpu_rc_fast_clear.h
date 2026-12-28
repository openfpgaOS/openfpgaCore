// SPDX-License-Identifier: Apache-2.0

// Marked depth clears (CLEAR_RECT word 2 bit 8, INCLUDE_RC_FAST_CLEAR): the render cache keeps one bit per line of the
// rectangle instead of writing the clear to the SDRAM. Every round runs the same random commands twice, once with normal
// and once with marked clears. The pictures must be the same, and so must every depth line that was drawn to. A line of
// a marked clear that nothing was drawn to may keep its old data. Rectangles that the fast path cannot take (gaps, part
// lines, too large) must give the same memory as before.
#ifdef GPU_TEST_LARGE_CLEAR                                           // INCLUDE_RC_LARGE_CLEAR: 640x480 fits
static const uint32_t RCF_ROW_LINES = 20, RCF_ROWS = 511;
#else
static const uint32_t RCF_ROW_LINES = 15, RCF_ROWS = 255;
#endif

struct RcfRandom {
    uint64_t s;
    uint32_t operator()() { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return (uint32_t)(s >> 16); }
    int in(int lo, int hi) { return lo + (int)((*this)() % (uint32_t)(hi - lo + 1)); }
};

static void rcf_clear(uint32_t addr, uint32_t w, uint32_t h, uint32_t stride, uint8_t value, bool marked) {
    ring_cmd(0x11, 3);
    ring_write(addr);
    ring_write((w << 16) | h);
    ring_write((stride << 16) | (marked ? 0x100u : 0u) | value);
}

static void test_rc_fast_clear(int rounds, uint32_t seed) {
    printf("TEST rc_fast_clear rounds=%d seed=%u\n", rounds, seed);
    const uint32_t Z_MEM = 0x00200000u, GUARD = 256;
    long fast = 0, normal = 0, kept = 0, drawn = 0, painted = 0;
    for (int round = 0; round < rounds; ++round) {
        std::vector<uint32_t> fb[2], zm[2];
        uint32_t fb_bytes = 0, z_bytes = 0, z_base = 0, first = 0, lines = 0;
        bool eligible = false, last_marked = false, quiet = false;
        uint8_t last_value = 0;
        for (int run = 0; run < 2; ++run) {
            RcfRandom r{(uint64_t)seed * 0x9E3779B97F4A7C15ull + (uint64_t)round * 0xD1B54A32D192ED03ull + 1};
            for (int i = 0; i < 8; ++i) r();
            // The surface: kind 0, 5, 7 can be fast, the others break one condition each.
            const int kind = r.in(0, 99) < 55 ? 0 : r.in(1, 7);
            uint32_t row = 64u * r.in(1, RCF_ROW_LINES), rows = r.in(2, 64), w, at = 0, h;
            if (kind == 6) { row = 64; rows = RCF_ROWS + 1 + r.in(0, 20); }
            if (kind == 7) { row = 64u * r.in(1, 2); rows = RCF_ROWS; }
            if (kind == 4) row = 64u * (RCF_ROW_LINES + 1);
            if (kind == 3) row = 64u * r.in(1, 14) + 4u * r.in(1, 15);
            if (round % 50 == 49) { row = 960; rows = RCF_ROWS + 25; }// too many rows
            if (RCF_ROW_LINES == 20 && round % 25 == 12) { row = 1280; rows = round % 50 == 12 ? 480 : RCF_ROWS; }   // up to 10,220 lines
            if (r.in(0, 3) == 0 && row >= 640 && rows <= 64) row = 640;
            z_base = Z_MEM + GUARD + 64u * r.in(0, 300);
            if (kind == 2) z_base += 4u * r.in(1, 15);
            w = row; h = rows;
            if (kind == 1) { if (row == 64) row = 128; w = 64u * r.in(1, row / 64 - 1); }
            if (kind == 5) { at = r.in(0, rows - 1); h = r.in(1, rows - at); }
            const bool can = (z_base & 63) == 0 && (w & 63) == 0 && w <= 64 * RCF_ROW_LINES && h <= RCF_ROWS && w == row;
            const bool by_fb_stride = r.in(0, 2) == 0;                // stride 0: the frame buffer's stride
            first = z_base + at * row; lines = w * h / 64; eligible = can;
            const int width = std::min<int>(row / 2, RCF_ROW_LINES == 20 ? 640 : 320), fbw = 2 * width + 2 * r.in(0, 3);
            fb_bytes = (fbw * rows + 3) & ~3u; z_bytes = (z_base - Z_MEM + row * rows + GUARD + 3) & ~3u;

            gpu_init();
            for (uint32_t a = 0; a < fb_bytes; a += 4) sdram_write((FB_BASE_BYTE + a) >> 2, r());
            for (uint32_t a = 0; a < z_bytes; a += 4) sdram_write((Z_MEM + a) >> 2, r() | 0x00010001u);
            sdram_write_u16_le(TEX_BASE_BYTE, 0xFFFF);

            auto draw = [&](int n) {
                for (int i = 0; i < n; ++i) {
                    ParamSpanListWire p = make_vert_tri_surface();
                    p.fb_base = FB_BASE_BYTE; p.fb_major_step = fbw; p.fb_minor_step = 2;
                    p.tex_addr = TEX_BASE_BYTE; p.tex_width = 1; p.tex_w_mask = p.tex_h_mask = 0;
                    p.flags = SPAN_PERSP | (1u << 7); p.attr_mode = 1;
                    if (r.in(0, 3) == 0) { p.flags |= 1u << 1; p.const_alpha = r.in(1, 254); }
                    const int m = r.in(0, 9);
                    p.z_mode = m == 0 ? 0 : m == 1 ? 1 : m == 2 ? 2 : 3;
                    p.z_base = z_base; p.z_major_step = row; p.z_minor_step = 2;
                    p.subpix_y = 1;
                    int16_t vx[3], vy[3]; int32_t st[3] = {}, zi[3] = {65536, 65536, 65536}, depth[3]; uint16_t rgb[3];
                    const int cx = r.in(0, width * 16 - 1), cy = r.in(0, rows * 16 - 1), sx = r.in(16, 1200), sy = r.in(16, 600);
                    for (int k = 0; k < 3; ++k) {
                        vx[k] = (int16_t)std::max(0, std::min(width * 16 - 1, cx + r.in(-sx, sx)));
                        vy[k] = (int16_t)std::max(0, std::min((int)rows * 16 - 1, cy + r.in(-sy, sy)));
                        rgb[k] = (uint16_t)r(); depth[k] = r.in(1, 0x7fffff) << r.in(0, 7);
                    }
                    emit_set_tri_state_raw(p, 0, width, 0, rows);
                    emit_draw_vert_tri_rgb_raw(vx, vy, st, st, zi, rgb, depth);
                }
            };
            auto wait = [&]() {
                if (submit_and_wait(5000000)) return true;
                char why[160];
                snprintf(why, sizeof why, "timeout, round %d, %s clears, rectangle %06x width %u stride %u rows %u (%s)", round,
                         run ? "marked" : "normal", first, w, by_fb_stride ? 0 : row, h, eligible ? "fast" : "normal");
                check_fail("rc_fast_clear", why); return false;
            };
            draw(r.in(0, 5));
            quiet = r.in(0, 4) == 0;                                  // one clear and no drawing after it
            const int clears = quiet ? 1 : r.in(1, 3);
            for (int c = 0; c < clears; ++c) {
                const uint8_t v = r.in(0, 2) ? 0 : (uint8_t)r();
                const bool mark = r.in(0, 4) != 0;                    // some clears stay normal in both runs
                if (by_fb_stride) cmd_set_fb(FB_BASE_BYTE, row);
                rcf_clear(first, w, h, by_fb_stride ? 0 : row, v, run == 1 && mark);
                last_marked = mark; last_value = v;
                if (r.in(0, 3) == 0 && !wait()) return;               // the GPU goes idle and flushes the cache
                if (quiet) break;
                draw(r.in(0, 9));
                if (r.in(0, 3) == 0) { if (!wait()) return; draw(r.in(1, 5)); }
                if (r.in(0, 2) == 0) {                                // a normal clear of any part of the surface
                    const uint32_t x = 2u * r.in(0, row / 2 - 1), y = r.in(0, rows - 1);
                    rcf_clear(z_base + y * row + x, 2u * r.in(1, (row - x) / 2), r.in(1, rows - y), row, r.in(0, 1) ? v : (uint8_t)r(), false);
                    draw(r.in(0, 5));
                }
            }
            if (!wait()) return;
            for (uint32_t a = 0; a < fb_bytes; a += 4) fb[run].push_back(sdram_read((FB_BASE_BYTE + a) >> 2));
            for (uint32_t a = 0; a < z_bytes; a += 4) zm[run].push_back(sdram_read((Z_MEM + a) >> 2));
        }
        char why[200];
        for (uint32_t i = 0; i < fb[0].size(); ++i) if (fb[0][i] != fb[1][i]) {
            snprintf(why, sizeof why, "round %d: colour word %u is %08x, with a marked clear %08x", round, i, fb[0][i], fb[1][i]);
            check_fail("rc_fast_clear", why); return;
        }
        const uint32_t value = last_value * 0x01010101u, begin = (first - Z_MEM) >> 2, end = begin + lines * 16;
        long here = 0;
        for (uint32_t i = 0; i < zm[0].size(); ) {
            const bool inside = eligible && last_marked && i >= begin && i < end;
            const uint32_t n = inside ? 16 : 1;
            bool same = true, clean = true;
            for (uint32_t k = 0; k < n; ++k) { same &= zm[0][i + k] == zm[1][i + k]; clean &= zm[0][i + k] == value; }
            if (inside) { drawn += !clean; here += clean && !same; }
            if (!same && !(inside && clean)) {
                snprintf(why, sizeof why, "round %d: depth word at %06x is %08x, with a marked clear %08x (rectangle %06x, %u lines, %s)",
                         round, Z_MEM + i * 4, zm[0][i], zm[1][i], first, lines, eligible ? "fast" : "normal");
                check_fail("rc_fast_clear", why); return;
            }
            i += n;
        }
        if (eligible && last_marked && quiet && here != lines) {
            snprintf(why, sizeof why, "round %d: a clear of %u whole lines was not fast", round, lines);
            check_fail("rc_fast_clear", why); return;
        }
        (eligible ? fast : normal)++; kept += here;
        for (uint32_t x : fb[0]) painted += x != 0;
    }
    printf("  rounds with a fast rectangle=%ld normal=%ld, depth lines drawn to=%ld, kept old data=%ld\n", fast, normal, drawn, kept);
    if (fast && kept && drawn) check_pass("rc_fast_clear"); else check_fail("rc_fast_clear", "nothing tested");
}
