/* SPDX-License-Identifier: Apache-2.0 */
/* Host test of ps2.c against a mouse that answers like a real one.
 *   cc -DPS2_TEST -Wall -Wextra -I.. -o /tmp/ps2_test ps2_test.c ../ps2.c && /tmp/ps2_test */
#include <stdio.h>
#include "ps2.h"

static uint32_t q[4096]; static int qw, qr;
static uint32_t now, ctrl, frame, reset_at;
static int plugged = 1, ok_count, bad_count, rate_known = 1, streaming, cmds;
static uint8_t arg;

static void check(int c, const char *what) { if (c) ok_count++; else { bad_count++; printf("FAIL %s\n", what); } }
static uint32_t raw(int mouse, uint8_t c) {
    uint32_t par = !(__builtin_popcount(c) & 1);
    return 0x8000u | (mouse ? 0x4000u : 0) | 0x400u | par << 9 | (uint32_t)c << 1;
}
static void put(uint32_t w) { q[qw++ & 4095] = w; }
static void key(uint8_t c) { put(raw(0, c)); }
static void mou(uint8_t c) { put(raw(1, c)); }
uint32_t ps2_test_read(void) { return qr == qw ? 0 : q[qr++ & 4095]; }
void ps2_test_frame(uint32_t v) { check(ctrl == 0x18, "frame is written while the clocks are held"); frame = v; }
void ps2_test_ctrl(uint32_t v) {
    ctrl = v;
    if (v != 0x28 || !plugged) return;
    uint8_t c = (uint8_t)frame;
    cmds++;
    check((__builtin_popcount(frame & 0x1FF) & 1) && (frame & 0x600) == 0x600, "parity and stop of a command");
    put((raw(1, c) & ~0x400u) | 0);                                     /* taken: stop bit 0 */
    if (arg) { arg = 0; mou(0xFA); return; }
    if (c == 0xFF) { mou(0xFA); reset_at = now; streaming = 0; }
    else if (c == 0xF4) { mou(0xFA); streaming = 1; }
    else if (!rate_known) mou(0xFE);
    else { mou(0xFA); arg = c; }
}
static int reports; static long sx, sy;
static uint32_t K, J, T;
static void run(int ms) {
    for (; ms > 0; ms--) {
        now++;
        if (reset_at && now - reset_at > 400) { reset_at = 0; mou(0xAA); mou(0x00); }
        while (ps2_service(now)) {
            ps2_slot(3, &K, &J, &T); reports++;
            sx += (int8_t)(J >> 8) + (int8_t)J; sy += (int8_t)(T >> 8) + (int8_t)T;
        }
        if (now % 16 == 0) ps2_tick(now);
    }
}
static int kb(void) { return ps2_slot(2, &K, &J, &T); }
static void move(int b, int dx, int up) {
    mou((uint8_t)(8 | b | (dx < 0 ? 0x10 : 0) | (up < 0 ? 0x20 : 0))); mou((uint8_t)dx); mou((uint8_t)up);
}

int main(void) {
    now = 0xFFFFFF00u;                                                  /* the clock wraps on the way */
    check(!kb() && !ps2_slot(3, &K, &J, &T), "off: use the dock");
    ps2_enable(1, now); run(50);
    check(!kb(), "no keyboard before its first byte");
    run(3000);
    check(streaming && ps2_slot(3, &K, &J, &T) && (K >> 28) == 5 && cmds == 6, "mouse is up");
    for (int d = -255; d <= 255; d++) { sx = sy = 0; move(0, d, -d); run(2); check(sx == (d > 254 ? 254 : d) && sy == (d > 254 ? 254 : d), "movement"); }
    move(5, 1, 0); run(2); check((J >> 16) == 5, "buttons"); move(0, 0, 0); run(2); check((J >> 16) == 0, "buttons up");
    uint32_t c0 = K & 0xFFFF; reports = 0; move(0, 1, 1); move(0, 1, 1); move(0, 1, 1); run(1);
    check(reports == 3 && (K & 0xFFFF) == c0 + 3, "three reports at once");
    mou(8); mou(3); put(raw(1, 4) ^ 0x200); sx = 0; move(0, 7, 0); run(2); check(sx == 7, "a bad byte drops one report");
    mou(8); run(400); sx = 0; move(0, 9, 0); run(2); check(sx == 9, "a lost byte: in step again after a pause");
    cmds = 0; mou(0xAA); mou(0x00); streaming = 0; run(3000); check(streaming && cmds == 6, "plugged in again");
    rate_known = 0; mou(0xAA); mou(0x00); streaming = 0; run(3000); check(streaming, "a mouse without rates"); rate_known = 1;

    key(0xAA); key(0x1D); run(1); check(kb() && K == 0x40000000u && J == 0x1A000000u && T == 0, "W");
    key(0x1D); key(0x1C); key(0x12); key(0xE0); key(0x14); run(1); check(kb() && K == 0x40000012u && J == 0x1A040000u, "W repeats, A, shift, right ctrl");
    key(0xF0); key(0x1D); key(0xF0); key(0x12); run(1); check(kb() && K == 0x40000010u && J == 0x04000000u, "W and shift up");
    key(0xE0); key(0xF0); key(0x14); key(0xF0); key(0x1C); run(1); check(kb() && K == 0x40000000u && !J, "all up");
    key(0xE0); key(0x75); key(0x75); run(1); check(kb() && J == 0x52600000u, "arrow and keypad 8 differ");
    key(0xE0); key(0xF0); key(0x75); run(1); check(kb() && J == 0x60000000u, "arrow up"); key(0xF0); key(0x75);
    key(0x83); run(1); check(kb() && J == 0x40000000u, "F7"); key(0xF0); key(0x83);
    const uint8_t pause[] = { 0xE1, 0x14, 0x77, 0xE1, 0xF0, 0x14, 0xF0, 0x77 };
    for (int i = 0; i < 8; i++) key(pause[i]);
    run(1); check(kb() && K == 0x40000000u && !J, "Pause leaves nothing");
    key(0xE0); key(0x12); key(0xE0); key(0x7C); run(1); check(kb() && K == 0x40000000u && J == 0x46000000u, "Print");
    key(0xE0); key(0xF0); key(0x7C); key(0xE0); key(0xF0); key(0x12); run(1); check(kb() && !J, "Print up");
    const uint8_t seven[] = { 0x1C, 0x32, 0x21, 0x23, 0x24, 0x2B, 0x34 };
    for (int i = 0; i < 7; i++) key(seven[i]);
    run(1); check(kb() && J == 0x04050607u && T == 0x0809u, "six keys at most");
    put(raw(0, 0x1D) ^ 0x200); run(1); check(kb() && !J && !T, "a bad byte lets all keys go");
    int codes = 0; uint8_t seen[256] = {0};
    for (int e = 0; e < 2; e++) for (int c = 1; c < 0x84; c++) {
        if (e) key(0xE0);
        key((uint8_t)c); run(1); kb(); uint8_t u = (uint8_t)(J >> 24); if (u) { codes++; check(!seen[u], "usage is there once"); seen[u] = 1; }
        if (e) key(0xE0);
        key(0xF0); key((uint8_t)c); run(1); kb(); check(!J && !T && K == 0x40000000u, "nothing hangs");
    }
    for (int u = 0x04; u <= 0x63; u++) if (u != 0x32 && u != 0x48) check(seen[u], "every key of the board");   /* 32: same key as 31, 48: Pause */

    ps2_enable(0, now); check(ctrl == 0 && !kb() && !ps2_slot(3, &K, &J, &T), "off again");
    plugged = 0; cmds = 0; ps2_enable(1, now); run(10000); check(ctrl == 8 && !ps2_slot(3, &K, &J, &T), "no mouse: the lines are free");
    key(0x1D); run(1); check(kb() && J == 0x1A000000u, "keyboard alone");
    plugged = 1; mou(0xAA); mou(0x00); run(3000); check(ps2_slot(3, &K, &J, &T), "plugged in later");
    printf("=== Results: %d passed, %d failed ===  (%d keys)\n", ok_count, bad_count, codes);
    return bad_count != 0;
}
