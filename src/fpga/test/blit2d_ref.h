//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* blit2d_ref.h -- reference for blit2d.v: one command on a memory image. rd/wr see every byte that a command
 * needs or changes. */
#pragma once
#include <cstdint>
#include <cstring>
struct Cmd {
    uint32_t w[8];
}; /* as in memory: tag, table|flags, dst, columns, rows, length, src, 0 */
static inline uint32_t blit_tag(uint32_t n) { return 0xB2D50000u | (n & 0xFFFF); }
struct Stat {
    uint64_t cmds, src, px, blended, hidden, rows;
};
template <class RD, class WR> static void blit_ref(const Cmd &c, uint32_t blend_base, RD rd, WR wr, Stat &st)
{
    uint32_t map = c.w[1] & 0x03FFFF00, flags = c.w[1] & 15, dst = c.w[2] & 0x03FFFFFF, width = c.w[3] & 1023,
             x0 = c.w[3] >> 10 & 1023, x1 = c.w[3] >> 20 & 1023;
    uint32_t y0 = c.w[4] & 1023, y1 = c.w[4] >> 10 & 1023, pitch = c.w[4] >> 20, len = c.w[5] & 0xFFFF,
             src = c.w[6] & 0x03FFFFFF, x = 0, y = 0, p = 0;
    st.cmds++;
    while (p < len && y < y1) {
        uint8_t b = rd(src + p++);
        st.src++;
        if (b < 0x80) {
            x += b;
            while (x >= width) {
                x -= width;
                y++;
                st.rows++;
            }
            continue;
        }
        bool fill = b < 0xBF;
        uint32_t n = fill ? 0xBFu - b : 256u - b;
        uint8_t v = 0;
        if (fill) {
            if (p >= len)
                break;
            v = rd(src + p++);
            st.src++;
        }
        for (uint32_t i = 0; i < n; i++, x++) {
            if (!fill) {
                if (p >= len)
                    return;
                v = rd(src + p++);
                st.src++;
            }
            if (x < x0 || x >= x1 || y < y0 || (flags & 8 && !v)) {
                st.hidden++;
                continue;
            }
            uint32_t a = dst + x - y * pitch;
            uint8_t o = flags & 1 ? rd(map + v) : v;
            if (flags & 2) {
                o = rd(blend_base + ((uint32_t)o << 8) + rd(a));
                st.blended++;
            }
            wr(a, o);
            st.px++;
        }
        while (x >= width) {
            x -= width;
            y++;
            st.rows++;
        }
    }
}
