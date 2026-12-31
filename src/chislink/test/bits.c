/* The word exchange against the console's side of the link, as link_gba.v does it (CABLE=0). */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static uint32_t shift;
static int bits, so = 1, si, sck = 1, waited, early;

static void clock_to(int level)
{
    if (!waited) early++;
    waited = 0;
    if (sck && !level) so = shift >> 31;
    if (!sck && level) {
        shift = shift << 1 | (uint32_t)si;
        if (!--bits) so = 1;            /* "not ready", right after the last bit */
    }
    sck = level;
}

#define CLOCK(level) clock_to(level)
#define OUT(level)   (si = (int)(level))
#define IN()         so
#define HALF()       (waited = 1)
#include "../main/bits.h"

int main(void)
{
    int bad = 0, n = 100000;

    waited = 1;
    for (int i = 0; i < n; i++) {
        uint32_t a = i < 4 ? (uint32_t[]){ 0, 12, 1, 0xffffffffu }[i] : (uint32_t)rand() << 16 ^ (uint32_t)rand(), b = (uint32_t)rand() * 2u;
        shift = a; bits = 32; so = 0;
        if (exchange(b) != a || shift != b || bits || so != 1 || sck != 1) bad++;
    }
    printf("=== Bits: %d words, %d wrong, %d edges too early ===\n", n, bad, early);
    return bad || early;
}
