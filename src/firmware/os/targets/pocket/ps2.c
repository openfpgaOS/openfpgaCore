//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* The core only moves bits. This side checks the frames, starts the mouse and turns scan code set 2 into USB HID usages.
 * How often to try and when a mouse counts as plugged in again follow RndMnkIII's PS/2 port for the Analogizer. */

#include "ps2.h"

#ifdef PS2_TEST
extern uint32_t ps2_test_read(void);
extern void ps2_test_ctrl(uint32_t v), ps2_test_frame(uint32_t v);
#define RAW_READ()      ps2_test_read()
#define CTRL_WRITE(v)   ps2_test_ctrl(v)
#define FRAME_WRITE(v)  ps2_test_frame(v)
#else
#include "regs.h"
#define RAW_READ()      SNAC_HW_RAW_BUTTONS                     /* read takes the frame */
#define CTRL_WRITE(v)   (SNAC_HW_CTRL = (v))
#define FRAME_WRITE(v)  (REG32(SYSREG_BASE + 0x184) = (v))
#endif

#define CTRL_ON     (1u << 3)
#define CTRL_HOLD   (1u << 4)       /* both clocks low */
#define CTRL_SEND   (1u << 5)       /* the core clears it when the mouse has taken the frame */
#define RAW_VALID   (1u << 15)
#define RAW_MOUSE   (1u << 14)

/* Set 2 code -> HID usage. Bit 7 of the index: code after E0. 0x83 (F7) is handled apart. */
static const uint8_t usage_of[256] = {
    [0x01] = 0x42, [0x03] = 0x3E, [0x04] = 0x3C, [0x05] = 0x3A, [0x06] = 0x3B, [0x07] = 0x45, [0x09] = 0x43, [0x0A] = 0x41,
    [0x0B] = 0x3F, [0x0C] = 0x3D, [0x0D] = 0x2B, [0x0E] = 0x35, [0x15] = 0x14, [0x16] = 0x1E, [0x1A] = 0x1D, [0x1B] = 0x16,
    [0x1C] = 0x04, [0x1D] = 0x1A, [0x1E] = 0x1F, [0x21] = 0x06, [0x22] = 0x1B, [0x23] = 0x07, [0x24] = 0x08, [0x25] = 0x21,
    [0x26] = 0x20, [0x29] = 0x2C, [0x2A] = 0x19, [0x2B] = 0x09, [0x2C] = 0x17, [0x2D] = 0x15, [0x2E] = 0x22, [0x31] = 0x11,
    [0x32] = 0x05, [0x33] = 0x0B, [0x34] = 0x0A, [0x35] = 0x1C, [0x36] = 0x23, [0x3A] = 0x10, [0x3B] = 0x0D, [0x3C] = 0x18,
    [0x3D] = 0x24, [0x3E] = 0x25, [0x41] = 0x36, [0x42] = 0x0E, [0x43] = 0x0C, [0x44] = 0x12, [0x45] = 0x27, [0x46] = 0x26,
    [0x49] = 0x37, [0x4A] = 0x38, [0x4B] = 0x0F, [0x4C] = 0x33, [0x4D] = 0x13, [0x4E] = 0x2D, [0x52] = 0x34, [0x54] = 0x2F,
    [0x55] = 0x2E, [0x58] = 0x39, [0x5A] = 0x28, [0x5B] = 0x30, [0x5D] = 0x31, [0x61] = 0x64, [0x66] = 0x2A, [0x69] = 0x59,
    [0x6B] = 0x5C, [0x6C] = 0x5F, [0x70] = 0x62, [0x71] = 0x63, [0x72] = 0x5A, [0x73] = 0x5D, [0x74] = 0x5E, [0x75] = 0x60,
    [0x76] = 0x29, [0x77] = 0x53, [0x78] = 0x44, [0x79] = 0x57, [0x7A] = 0x5B, [0x7B] = 0x56, [0x7C] = 0x55, [0x7D] = 0x61,
    [0x7E] = 0x47,
    /* modifiers: 0xE0 + bit */
    [0x14] = 0xE0, [0x12] = 0xE1, [0x11] = 0xE2, [0x59] = 0xE5,
    [0x80 + 0x1F] = 0xE3, [0x80 + 0x14] = 0xE4, [0x80 + 0x11] = 0xE6, [0x80 + 0x27] = 0xE7,
    /* after E0 */
    [0x80 + 0x4A] = 0x54, [0x80 + 0x5A] = 0x58, [0x80 + 0x69] = 0x4D, [0x80 + 0x6B] = 0x50, [0x80 + 0x6C] = 0x4A,
    [0x80 + 0x70] = 0x49, [0x80 + 0x71] = 0x4C, [0x80 + 0x72] = 0x51, [0x80 + 0x74] = 0x4F, [0x80 + 0x75] = 0x52,
    [0x80 + 0x7A] = 0x4E, [0x80 + 0x7C] = 0x46, [0x80 + 0x7D] = 0x4B, [0x80 + 0x2F] = 0x65,
};

/* Reset, 8 counts per mm, 200 reports per second, send movements. */
static const uint8_t setup[] = { 0xFF, 0xE8, 0x03, 0xF3, 0xC8, 0xF4 };

enum { M_ABSENT, M_NEXT, M_HOLD, M_SEND, M_REPLY, M_TEST, M_ID, M_ABORT, M_STREAM };

static struct {
    uint8_t  on;
    /* keyboard */
    uint8_t  present, e0, f0, skip, mods, nkeys, keys[6];
    /* mouse */
    uint8_t  state, step, tries, idx, b[2], last, buttons;
    uint32_t since;
    uint16_t count;
    int8_t   xa, xb, ya, yb;
} p;

static void release_all(void) {
    p.e0 = p.f0 = p.skip = p.mods = p.nkeys = 0;
}

static void keyboard_byte(uint8_t c) {
    p.present = 1;
    if (p.skip) { p.skip--; return; }
    if (c == 0xE1) { p.skip = 7; return; }                      /* Pause has no release: left out */
    if (c == 0xE0) { p.e0 = 1; return; }
    if (c == 0xF0) { p.f0 = 1; return; }
    if (!p.f0 && (c == 0xAA || c == 0x00 || c == 0xFF)) {       /* plugged in, or it lost track */
        release_all();
        return;
    }
    uint8_t up = p.f0;
    uint8_t u = c < 0x80 ? usage_of[(p.e0 ? 0x80 : 0) + c] : (c == 0x83 && !p.e0) ? 0x40 : 0;
    p.e0 = p.f0 = 0;
    if (u >= 0xE0) {
        uint8_t m = (uint8_t)(1u << (u - 0xE0));
        p.mods = up ? p.mods & (uint8_t)~m : p.mods | m;
    } else if (u) {
        int i = 0;
        while (i < p.nkeys && p.keys[i] != u) i++;
        if (!up) {
            if (i == p.nkeys && i < 6) p.keys[p.nkeys++] = u;
        } else if (i < p.nkeys) {
            for (p.nkeys--; i < p.nkeys; i++) p.keys[i] = p.keys[i + 1];
        }
    }
}

static void go(uint8_t state, uint32_t now) {
    p.state = state;
    p.since = now;
}

static void restart(uint32_t now) {
    p.step = 0;
    go(M_NEXT, now);
}

static void split(int d, int8_t *a, int8_t *b) {                /* the dock sends two halves */
    if (d > 254) d = 254;
    *a = (int8_t)(d >> 1);
    *b = (int8_t)(d - (d >> 1));
}

static int mouse_byte(uint8_t c, uint32_t now) {
    uint8_t before = p.last;
    p.last = c;
    switch (p.state) {
    case M_ABSENT:
        if (before == 0xAA && c == 0x00) restart(now);          /* plugged in */
        break;
    case M_REPLY:
        if (p.step == 0) {
            if (c == 0xFA) go(M_TEST, now);
        } else if (c == 0xFA || (c == 0xFE && setup[p.step] != 0xF4)) {     /* it need not know rate and resolution */
            p.idx = 0;
            go(++p.step == sizeof setup ? M_STREAM : M_NEXT, now);
        }
        break;
    case M_TEST:
        if (c == 0xAA) go(M_ID, now);
        break;
    case M_ID:
        p.step = 1;
        go(M_NEXT, now);
        break;
    case M_STREAM:
        p.since = now;
        if (p.idx == 0 && !(c & 0x08)) break;                   /* not the first byte of a report */
        if (p.idx < 2) { p.b[p.idx++] = c; break; }
        p.idx = 0;
        split((int)p.b[1] - ((p.b[0] & 0x10) ? 256 : 0), &p.xa, &p.xb);
        split(((p.b[0] & 0x20) ? 256 : 0) - (int)c, &p.ya, &p.yb);          /* PS/2 counts up, HID down */
        p.buttons = p.b[0] & 7;
        p.count++;
        return 1;
    }
    return 0;
}

void ps2_enable(int on, uint32_t now) {
    if (on == p.on) return;
    p.on = (uint8_t)on;
    p.present = 0;
    release_all();
    p.buttons = 0;
    p.xa = p.xb = p.ya = p.yb = 0;
    p.last = 0;
    p.tries = 2;
    restart(now);
    CTRL_WRITE(on ? CTRL_ON : 0);
}

int ps2_active(void) { return p.on; }

int ps2_service(uint32_t now) {
    if (!p.on) return 0;
    for (int i = 0; i < 32; i++) {
        uint32_t w = RAW_READ();
        if (!(w & RAW_VALID)) return 0;
        uint8_t c = (uint8_t)(w >> 1);
        int good = !(w & 1) && (__builtin_popcount(w & 0x3FE) & 1);         /* start bit, odd parity */
        int stop = (w >> 10) & 1;
        if (!(w & RAW_MOUSE)) {
            if (good && stop) keyboard_byte(c);
            else release_all();                                 /* a key could hang otherwise */
        } else if (p.state == M_SEND) {
            if (!stop) go(M_REPLY, now);                        /* our own command, taken */
        } else if (!good || !stop) {
            p.idx = 0;
        } else if (mouse_byte(c, now)) {
            return 1;
        }
    }
    return 0;
}

void ps2_tick(uint32_t now) {
    if (!p.on) return;
    uint32_t t = now - p.since;
    switch (p.state) {
    case M_NEXT:
        if (t < 2) break;
        CTRL_WRITE(CTRL_ON | CTRL_HOLD);
        go(M_HOLD, now);
        break;
    case M_HOLD: {
        if (t < 2) break;
        uint32_t c = setup[p.step];
        FRAME_WRITE(c | ((__builtin_popcount(c) & 1) ? 0 : 0x100) | 0x600);
        CTRL_WRITE(CTRL_ON | CTRL_HOLD | CTRL_SEND);            /* data low first, then let the clock go */
        CTRL_WRITE(CTRL_ON | CTRL_SEND);
        go(M_SEND, now);
        break;
    }
    case M_SEND:
        if (t < 40) break;
        CTRL_WRITE(CTRL_ON | CTRL_HOLD);                        /* nobody there: data first here too */
        go(M_ABORT, now);
        break;
    case M_ABORT:
        if (t < 2) break;
        CTRL_WRITE(CTRL_ON);
        go(M_ABSENT, now);
        break;
    case M_REPLY:
    case M_TEST:
    case M_ID:
        if (t >= 1500) go(M_ABSENT, now);
        break;
    case M_ABSENT:
        if (p.tries && t >= 1000) { p.tries--; restart(now); }
        break;
    case M_STREAM:
        if (p.idx && t >= 300) {
            int again = p.idx == 2 && p.b[0] == 0xAA && p.b[1] == 0x00;     /* another mouse, or the same plugged in again */
            p.idx = 0;
            if (again) restart(now);
        }
        break;
    }
}

int ps2_slot(int player, uint32_t *key, uint32_t *joy, uint32_t *trig) {
    if (!p.on) return 0;
    if (player == 2 && p.present) {
        uint8_t k[6];
        for (int i = 0; i < 6; i++) k[i] = i < p.nkeys ? p.keys[i] : 0;
        *key = 0x40000000u | p.mods;
        *joy = (uint32_t)k[0] << 24 | (uint32_t)k[1] << 16 | (uint32_t)k[2] << 8 | k[3];
        *trig = (uint32_t)k[4] << 8 | k[5];
        return 1;
    }
    if (player == 3 && p.state == M_STREAM) {
        *key = 0x50000000u | p.count;
        *joy = (uint32_t)p.buttons << 16 | (uint32_t)(uint8_t)p.xa << 8 | (uint8_t)p.xb;
        *trig = (uint32_t)(uint8_t)p.ya << 8 | (uint8_t)p.yb;
        return 1;
    }
    return 0;
}
