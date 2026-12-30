//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * Test of hal/fast_mem.S and hal/fast_copy.c: memset, memcpy and memmove at
 * every alignment and many lengths, each compared byte for byte with a plain
 * loop, including the bytes just outside the range.
 *
 * Two builds (see Makefile):
 *   host   - fast_copy.c alone on the build machine (memcpy is the C library's)
 *   bare   - the real routines on the simulated CPU, as a program that the
 *            full-system simulator starts at 0x10320000; prints PASS or FAIL
 */

#include <stdint.h>
#include <stddef.h>

void *memcpy(void *dst, const void *src, size_t n);
void *memset(void *s, int c, size_t n);
void *memmove(void *dst, const void *src, size_t n);
void *memcpy_unaligned(void *dst, const void *src, size_t n);

#ifdef HOST
#include <stdio.h>
static void out(const char *s) { fputs(s, stdout); }
static uint8_t arena[3][8192 + 256];
#define BUF(i) (arena[i] + 64)
#else
#define REG32(a) (*(volatile uint32_t *)(a))
static void putc_(char c) {
    for (int i = 0; i < 100000; i++)
        if (REG32(0x4F000000u) & 2u) { REG32(0x4F000004u) = (uint8_t)c; return; }
}
static void out(const char *s) { while (*s) putc_(*s++); }
/* Cached SDRAM well above the program; BUF(2) is 64-byte aligned so that the
 * line path of memcpy (cbo.inval) is reached. */
#define BUF(i) ((uint8_t *)(0x10800000u + (uint32_t)(i) * 0x10000u + 64u))
#endif

static void hex(uint32_t v) {
    char b[10];
    for (int i = 0; i < 8; i++) {
        unsigned d = (v >> (28 - 4 * i)) & 15u;
        b[i] = (char)(d < 10 ? '0' + d : 'a' + d - 10);
    }
    b[8] = ' '; b[9] = 0;
    out(b);
}

static int fails;
static void fail(const char *what, uint32_t a, uint32_t b, uint32_t c) {
    if (fails++ < 8) { out("FAIL "); out(what); out(" "); hex(a); hex(b); hex(c); out("\n"); }
}

static uint32_t rng = 12345;
static uint8_t rnd(void) { rng = rng * 1664525u + 1013904223u; return (uint8_t)(rng >> 24); }

static const uint16_t lens[] = {
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20,
    21, 22, 23, 24, 27, 31, 32, 33, 35, 47, 60, 61, 62, 63, 64, 65, 66, 67, 68,
    69, 70, 71, 95, 96, 97, 127, 128, 129, 130, 131, 191, 192, 193, 255, 256,
    257, 258, 259, 300, 511, 512, 513, 1000, 2047, 2048, 2051, 4099
};
#define NLEN (sizeof(lens) / sizeof(lens[0]))
#define SPAN 4400u

int main(void) {
    uint8_t *src = BUF(0), *dst = BUF(1), *ref = BUF(2);
    uint32_t cases = 0;

    fails = 0;   /* the bare program has nobody to clear .bss */

    /* memcpy and memcpy_unaligned */
    for (unsigned li = 0; li < NLEN; li++) {
        unsigned n = lens[li];
        for (unsigned so = 0; so < 8; so++) {
            for (unsigned dofs = 0; dofs < 8; dofs++) {
                /* The big lengths only at some alignments, to save time. */
                if (n > 300 && ((so * 8 + dofs) % 5) != (li % 5)) continue;
                unsigned span = n + 32;
                for (unsigned i = 0; i < span; i++) { src[i] = rnd(); dst[i] = ref[i] = (uint8_t)(i * 7 + 1); }
                for (unsigned i = 0; i < n; i++) ref[8 + dofs + i] = src[8 + so + i];
                void *r = memcpy(dst + 8 + dofs, src + 8 + so, n);
                if (r != dst + 8 + dofs) fail("memcpy return", n, so, dofs);
                for (unsigned i = 0; i < span; i++)
                    if (dst[i] != ref[i]) { fail("memcpy", n, so * 16 + dofs, i); break; }
                cases++;
                if (n >= 16) {
                    for (unsigned i = 0; i < span; i++) dst[i] = (uint8_t)(i * 7 + 1);
                    r = memcpy_unaligned(dst + 8 + dofs, src + 8 + so, n);
                    if (r != dst + 8 + dofs) fail("unaligned return", n, so, dofs);
                    for (unsigned i = 0; i < span; i++)
                        if (dst[i] != ref[i]) { fail("unaligned", n, so * 16 + dofs, i); break; }
                    cases++;
                }
            }
        }
    }
    out("memcpy done\n");

    /* memset */
    for (unsigned li = 0; li < NLEN; li++) {
        unsigned n = lens[li];
        for (unsigned dofs = 0; dofs < 8; dofs++) {
            unsigned span = n + 32;
            uint8_t v = rnd();
            for (unsigned i = 0; i < span; i++) dst[i] = ref[i] = (uint8_t)(i * 5 + 3);
            for (unsigned i = 0; i < n; i++) ref[8 + dofs + i] = v;
            void *r = memset(dst + 8 + dofs, v | 0x5500, n);
            if (r != dst + 8 + dofs) fail("memset return", n, dofs, 0);
            for (unsigned i = 0; i < span; i++)
                if (dst[i] != ref[i]) { fail("memset", n, dofs, i); break; }
            cases++;
        }
    }
    out("memset done\n");

    /* memmove: overlap in both directions, distances 0 to 70 and some more */
    for (unsigned li = 0; li < NLEN; li++) {
        unsigned n = lens[li];
        if (n > 600) continue;
        for (unsigned dist = 0; dist < 140; dist += (dist < 70 ? 1 : 23)) {
            for (unsigned al = 0; al < 4; al++) {
                for (int dir = 0; dir < 2; dir++) {
                    unsigned a = 8 + al + (dir ? dist : 0);      /* dest  */
                    unsigned b = 8 + al + (dir ? 0 : dist);      /* source */
                    unsigned span = n + dist + 32;
                    if ((li + dist + al) % 3 && n > 64) continue;
                    for (unsigned i = 0; i < span; i++) dst[i] = ref[i] = rnd();
                    if (a <= b) for (unsigned i = 0; i < n; i++) ref[a + i] = ref[b + i];
                    else for (unsigned i = n; i-- > 0;) ref[a + i] = ref[b + i];
                    void *r = memmove(dst + a, dst + b, n);
                    if (r != dst + a) fail("memmove return", n, dist, al);
                    for (unsigned i = 0; i < span; i++)
                        if (dst[i] != ref[i]) { fail("memmove", n, dist * 16 + al * 2 + (unsigned)dir, i); break; }
                    cases++;
                }
            }
        }
    }
    out("memmove done\n");

    hex(cases); out("cases\n");
    if (fails) { hex((uint32_t)fails); out("FAILED\n"); out("FAIL END\n"); }
    else out("PASS\n");
#ifdef HOST
    return fails != 0;
#else
    for (;;) { }
#endif
}
