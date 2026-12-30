//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
// Takes the VGA pins at every rising edge of the DAC clock, as the DAC does, and checks sync and every pixel of a frame.
#include <cstdio>
#include <cstdlib>
#include "Vtb_vga_pins.h"
#include "verilated.h"
static int passed, failed;
static void check(bool ok, const char *w, long a = 0, long b = 0) { ok ? passed++ : failed++; if (!ok) printf("FAIL %s (%ld, %ld)\n", w, a, b); }
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    const int sizes[][2] = {{320, 240}, {512, 480}, {640, 480}, {400, 240}};
    for (auto &s : sizes) {
        auto *tb = new Vtb_vga_pins; tb->fb_w = s[0]; tb->fb_h = s[1]; tb->ena = 1; tb->reset_n = 0;
        long n = 0, hs = 0, vs = 0, hs_len = 0, last_hs = 0, last_vs = 0, bad_h = 0, bad_v = 0, bad_w = 0, wrong = 0, leak = 0;
        int x = 0, y = -1, ph = 1, pv = 1, lines = 0, frames = 0, px0 = -1; bool pb = false, clk_ok = true;
        // Eight steps a pixel: the DAC clock is high in the first four.
        for (long i = 0; frames < 3 && i < 8l * 780 * 525 * 5; i++) {
            int q = i & 7;
            uint8_t b1 = tb->bank1, b2 = tb->bank2, b3 = tb->bank3;               // what is there just before this step
            if (i == 800) tb->reset_n = 1;
            tb->clk_vid = q < 4; tb->clk_core = (q & 3) < 2; tb->clk_vid_90 = ((q + 6) & 7) < 4; tb->eval();
            if (i < 1600) continue;
            clk_ok = clk_ok && ((tb->bank1 >> 5) & 1) == (q < 4) && (tb->bank1 >> 6) == 2;
            if (q) continue;
            n++;
            int h = (b3 >> 1) & 1, v = b3 & 1, blankn = (b2 >> 6) & 1, r = b3 >> 2, g = b2 & 63, b = (b1 & 31) << 1 | b2 >> 7;
            if (h && !ph) { if (hs++ && n - last_hs != 780) bad_h++; last_hs = n; }
            if (!h && ph) { hs_len = n - last_hs; }
            if (v && !pv) { if (vs++ && n - last_vs != 780l * 525) bad_v++; last_vs = n;
                if (vs > 1) { if (lines != 480) bad_v++; frames++; } lines = 0; y = -1; }
            if (blankn && !pb) { x = 0; y++; lines++; if (n - last_hs != 120) bad_w++; }
            if (blankn && vs) {
                int sx = x * s[0] / 640, sy = y * s[1] / 480, r5 = sx & 31, g6 = (sy & 1) << 5 | ((sx >> 5) & 31), b5 = (sy >> 1) & 31;
                if (r != r5 << 1 || g != g6 || b != b5 << 1) { if (px0 < 0) px0 = y * 1000 + x; wrong++; }
                x++;
            }
            if (!blankn && pb && vs && x != 640) bad_w++;
            if (!blankn && (r | g | b)) leak++;
            ph = h; pv = v; pb = blankn;
        }
        printf("%dx%d: hsync %.2f kHz, vsync %.2f Hz, wrong pixels %ld (first at y*1000+x = %d)\n", s[0], s[1], 24576. / 780, 24576000. / 780 / 525, wrong, px0);
        check(frames == 3, "three frames", frames); check(clk_ok, "DAC clock and pad pins"); check(!bad_h && hs_len == 58, "hsync", bad_h, hs_len);
        check(!bad_v, "vsync, 480 lines"); check(!bad_w, "640 pixels, 120 after hsync", bad_w); check(!wrong, "pixels", wrong, px0); check(!leak, "black in blanking", leak);
        check(tb->dir1 && tb->dir2 && tb->dir3, "pins driven"); tb->ena = 0; tb->eval();
        check(!tb->dir2 && !tb->dir3 && tb->dir1 && !(tb->bank1 & 63), "off: only the pad pins"); delete tb;
    }
    printf("=== Results: %d passed, %d failed ===\n", passed, failed);
    return failed != 0;
}
