//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * Horizontal alignment of the Pocket LCD output, see tb_scanout_halign.v.
 *
 * For every DE line of the second and third frame, slot i must carry source
 * column i * 320 / out_width: the first slot column 0, the last slot column
 * 319, nothing black.  Checked at out_width 320 and 640.
 *
 * Usage: Vtb_scanout_halign [--expect-shift N]
 *   Without the flag the line must be exact.  With it the run passes only
 *   if every line is shifted right by N output slots (N black slots on the
 *   left, the last N columns lost): the negative control built with
 *   LCD_H_READ_LEAD = 0, proving the bench sees the bug the lead fixes.
 */
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include "Vtb_scanout_halign.h"
#include "verilated.h"

static Vtb_scanout_halign *tb;
static unsigned phase = 0;

// One 98.304 MHz tick: clk_core /2, clk_vid /4, clk_vid_90 one tick later.
static void tick() {
    tb->clk_core   = (phase & 1) == 0;
    tb->clk_vid    = phase == 0 || phase == 1;
    tb->clk_vid_90 = phase == 1 || phase == 2;
    tb->eval();
    phase = (phase + 1) & 3;
}

// 0x8000 | column in RGB565, or -1 for anything else (black included).
static int decode_col(uint32_t c) {
    unsigned hw = (((c >> 19) & 0x1F) << 11) | (((c >> 10) & 0x3F) << 5) |
                  ((c >> 3) & 0x1F);
    if ((hw & 0xFC00) != 0x8000) return -1;
    return (int)(hw & 0x3FF);
}

static bool run(unsigned out_width, int expect_shift) {
    const unsigned FB_W = 320;
    const unsigned TICKS_PER_FRAME = 525u * 780u * 4u;

    tb->out_width = out_width;
    tb->reset_n = 0;
    for (int i = 0; i < 64; i++) tick();
    tb->reset_n = 1;

    // Settle one frame (the module latches geometry at frame start and
    // fetches one line ahead), then check two.
    for (unsigned i = 0; i < TICKS_PER_FRAME; i++) tick();

    std::vector<int> line;
    unsigned lines = 0, bad = 0;
    bool prev_de = false;
    unsigned prev_x = 0xFFFF;
    for (unsigned i = 0; i < 2 * TICKS_PER_FRAME; i++) {
        tick();
        // Sample once per clk_vid cycle, after its rising edge.
        if (phase != 1) continue;
        unsigned x = tb->x_count_o;
        if (x == prev_x) continue;
        prev_x = x;
        bool de = tb->vidout_de;
        if (de) line.push_back(decode_col(tb->vidout_rgb));
        if (prev_de && !de) {
            lines++;
            bool ok = line.size() == out_width;
            for (unsigned s = 0; ok && s < line.size(); s++) {
                int src = (int)s - expect_shift;
                int want = src < 0 ? -1 : (int)((unsigned)src * FB_W / out_width);
                if (line[s] != want) ok = false;
            }
            if (!ok) {
                if (bad < 3) {
                    printf("  line %u (y=%u): %zu DE slots, first",
                           lines, (unsigned)tb->y_count_o, line.size());
                    for (unsigned s = 0; s < 4 && s < line.size(); s++)
                        printf(" %d", line[s]);
                    printf(" ... last");
                    for (size_t s = line.size() >= 4 ? line.size() - 4 : 0;
                         s < line.size(); s++)
                        printf(" %d", line[s]);
                    printf("  (-1 = black)\n");
                }
                bad++;
            }
            line.clear();
        }
        prev_de = de;
    }

    bool pass = lines == 480 && bad == 0;
    printf("out_width %u: %u DE lines, %u wrong -> %s\n",
           out_width, lines, bad, pass ? "PASS" : "FAIL");
    return pass;
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    int expect_shift = 0;
    for (int i = 1; i + 1 < argc; i++)
        if (!strcmp(argv[i], "--expect-shift")) expect_shift = atoi(argv[i + 1]);

    tb = new Vtb_scanout_halign;
    printf("Pocket LCD horizontal alignment (expected shift %d)\n", expect_shift);
    bool pass = run(320, expect_shift);
    pass = run(640, expect_shift) && pass;
    tb->final();
    delete tb;
    printf("RESULT: %s\n", pass ? "PASS" : "FAIL");
    return pass ? 0 : 1;
}
