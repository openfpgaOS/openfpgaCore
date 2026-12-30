/* SPDX-License-Identifier: Apache-2.0 */
/* Byte and halfword stores into CRAM0 from the CPU, on the simulated core.
 *
 * targets/pocket/save.c writes CRAM0 only in whole words because "a short
 * header patch can leak the final halfword into the next halfword".  This
 * test looks for that fault in the logic: every store width at every byte
 * offset over a known background, read back and compared with a model, then
 * memcpy and memset with every length 0..12 at every offset.  Prints PASS. */
#include <stdint.h>
#include <stddef.h>

#define REG32(a) (*(volatile uint32_t *)(a))
#define UART_STATUS REG32(0x4F000000u)
#define UART_TX     REG32(0x4F000004u)
#define CRAM0_MODE  REG32(0x4E000000u)
#define AREA        0x30400000u          /* CRAM0 scratch */

void *memcpy(void *, const void *, size_t);
void *memset(void *, int, size_t);

static void putc_(char c) { while (!(UART_STATUS & 2u)) {} UART_TX = (uint8_t)c; }
static void puts_(const char *s) { while (*s) putc_(*s++); }
static void hex(uint32_t v) { for (int i = 28; i >= 0; i -= 4) putc_("0123456789abcdef"[(v >> i) & 15]); }

#define WORDS 8
static uint8_t model[WORDS * 4];
static int fails;

static void background(uint32_t seed) {
    volatile uint32_t *p = (volatile uint32_t *)AREA;
    for (int i = 0; i < WORDS; i++) {
        uint32_t w = seed + 0x01010101u * (uint32_t)i;
        p[i] = w;
        for (int b = 0; b < 4; b++) model[i * 4 + b] = (uint8_t)(w >> (8 * b));
    }
}

static void check(const char *what, uint32_t a, uint32_t b) {
    volatile uint32_t *p = (volatile uint32_t *)AREA;
    for (int i = 0; i < WORDS; i++) {
        uint32_t want = (uint32_t)model[i * 4] | (uint32_t)model[i * 4 + 1] << 8 |
                        (uint32_t)model[i * 4 + 2] << 16 | (uint32_t)model[i * 4 + 3] << 24;
        uint32_t got = p[i];
        if (got != want) {
            if (fails < 20) {
                puts_("FAIL "); puts_(what); putc_(' '); hex(a); putc_(' '); hex(b);
                puts_(" word "); hex((uint32_t)i); puts_(" want "); hex(want); puts_(" got "); hex(got); putc_('\n');
            }
            fails++;
        }
    }
}

int main(void) {
    fails = 0;
    CRAM0_MODE = CRAM0_MODE_CPU_VALUE;
    for (volatile int s = 0; s < 64; s++) {}

    for (uint32_t off = 0; off < 12; off++) {             /* single bytes */
        background(0xA0B0C0D0u + off);
        *(volatile uint8_t *)(AREA + 8 + off) = (uint8_t)(0x11 + off);
        model[8 + off] = (uint8_t)(0x11 + off);
        check("sb", off, 0);
    }
    puts_("sb done\n");
    for (uint32_t off = 0; off < 12; off += 2) {          /* halfwords */
        background(0x10203040u + off);
        *(volatile uint16_t *)(AREA + 8 + off) = (uint16_t)(0xBEE0 + off);
        model[8 + off] = (uint8_t)(0xE0 + off); model[9 + off] = 0xBE;
        check("sh", off, 0);
    }
    puts_("sh done\n");
    for (uint32_t off = 0; off < 8; off++) {              /* runs of bytes, back to back */
        for (uint32_t n = 1; n <= 9; n++) {
            background(0x55AA33CCu + off * 16 + n);
            for (uint32_t i = 0; i < n; i++) {
                *(volatile uint8_t *)(AREA + 8 + off + i) = (uint8_t)(0x80 + i);
                model[8 + off + i] = (uint8_t)(0x80 + i);
            }
            check("run", off, n);
        }
    }
    puts_("runs done\n");
    {                                                      /* the save header case: sh, then sw behind it */
        background(0xDEADBEEFu);
        *(volatile uint16_t *)(AREA + 8) = 0x1234;  model[8] = 0x34; model[9] = 0x12;
        *(volatile uint16_t *)(AREA + 14) = 0x5678; model[14] = 0x78; model[15] = 0x56;
        *(volatile uint32_t *)(AREA + 16) = 0x0BADF00Du;
        model[16] = 0x0D; model[17] = 0xF0; model[18] = 0xAD; model[19] = 0x0B;
        check("hdr", 0, 0);
    }
    static uint8_t src[16];
    for (int i = 0; i < 16; i++) src[i] = (uint8_t)(0xC1 + i);
    for (uint32_t off = 0; off < 8; off++) {
        for (uint32_t n = 0; n <= 12; n++) {
            background(0x0F1E2D3Cu + off * 16 + n);
            memcpy((void *)(AREA + 8 + off), src + (off & 3), n);
            for (uint32_t i = 0; i < n; i++) model[8 + off + i] = src[(off & 3) + i];
            check("memcpy", off, n);
            background(0x76543210u + off * 16 + n);
            memset((void *)(AREA + 8 + off), (int)(0x40 + n), n);
            for (uint32_t i = 0; i < n; i++) model[8 + off + i] = (uint8_t)(0x40 + n);
            check("memset", off, n);
        }
    }
    puts_("mem done\n");
    if (fails) { puts_("FAILED "); hex((uint32_t)fails); putc_('\n'); }
    else puts_("PASS\n");
    for (;;) {}
}
