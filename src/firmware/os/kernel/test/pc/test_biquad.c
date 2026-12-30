/*
 * test_biquad.c -- the boot-time sample filter (kernel/bank_preload.c,
 * bank_lpf_biquad) against the 64-bit reference it replaced.  The filter is
 * lifted from the source by pattern, like the allocator in extract.sh.
 *
 *   make biquad
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "biquad.inc"

static void reference(int16_t *samples, uint32_t count)
{
    int32_t x1 = 0, x2 = 0, y1 = 0, y2 = 0;
    for (uint32_t i = 0; i < count; i++) {
        int32_t x0 = samples[i];
        int64_t y0 = (int64_t)BQ_B0 * x0 + (int64_t)BQ_B1 * x1 + (int64_t)BQ_B2 * x2
                   - (int64_t)BQ_A1 * y1 - (int64_t)BQ_A2 * y2;
        y0 >>= 15;
        if (y0 >  32767) y0 =  32767;
        if (y0 < -32768) y0 = -32768;
        samples[i] = (int16_t)y0;
        x2 = x1; x1 = x0;
        y2 = y1; y1 = (int32_t)y0;
    }
}

#define N (1u << 20)
static int16_t a[N], b[N];

static int run(const char *what)
{
    memcpy(b, a, sizeof a);
    reference(a, N);
    bank_lpf_biquad(b, N);
    int bad = memcmp(a, b, sizeof a) != 0;
    printf("  %-28s %s\n", what, bad ? "DIFFERENT" : "same");
    return bad;
}

int main(void)
{
    int bad = 0;
    uint32_t s = 1;
    printf("bank_lpf_biquad against the 64-bit reference, %u samples each\n", N);
    for (uint32_t i = 0; i < N; i++) { s = s * 1664525u + 1013904223u; a[i] = (int16_t)(s >> 16); }
    bad += run("random");
    for (uint32_t i = 0; i < N; i++) { s = s * 1664525u + 1013904223u; a[i] = (s >> 20) & 1 ? 32767 : -32768; }
    bad += run("random full scale");
    for (uint32_t i = 0; i < N; i++) a[i] = 32767;
    bad += run("constant +32767");
    for (uint32_t i = 0; i < N; i++) a[i] = -32768;
    bad += run("constant -32768");
    for (uint32_t i = 0; i < N; i++) a[i] = (i / 3) & 1 ? 32767 : -32768;
    bad += run("square, period 6");
    for (uint32_t i = 0; i < N; i++) a[i] = (i & 2) ? 32767 : -32768;
    bad += run("square, period 4");
    for (uint32_t i = 0; i < N; i++) { s = s * 1664525u + 1013904223u; a[i] = (int16_t)((int32_t)(s >> 24) - 128); }
    bad += run("quiet noise");
    printf(bad ? "FAIL\n" : "PASS\n");
    return bad != 0;
}
