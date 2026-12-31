//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

#include "rfu.h"
#include "port.h"

#define IDLE (C_ENABLE | C_MASTER)      /* the clock is ours and rests high; SO high */

static void to_idle(uint32_t mode)
{
    link_wr(CTRL, C_RESET);
    link_wr(CTRL, mode);
}

static int word(uint32_t out, uint32_t *in)
{
    uint32_t t0 = time_us();

    link_wr(TX, out);
    while (!(link_rd(CTRL) & S_RX))
        if (time_us() - t0 > 2000)
            return -1;
    *in = link_rd(RX);
    return 0;
}

static int wait_si(uint32_t level, uint32_t us)
{
    uint32_t t0 = time_us();

    while ((link_rd(CTRL) & S_SI) != level)
        if (time_us() - t0 > us)
            return -1;
    return 0;
}

/* After every word: SO low, the adapter raises SI, SO high, the adapter lowers
 * SI once it is ready. The core lowers SO only for an armed word, and as master
 * it would start the clock then. So this arms a word that waits for a clock
 * from outside. The clock line is not driven for these few microseconds. */
static int ready(rfu_t *r)
{
    uint32_t t0 = time_us(), t;
    int e = 0;

    if (r->no_ack) {
        wait_us(1100);
        return 0;
    }
    link_wr(CTRL, C_ENABLE);
    link_wr(TX, 0);
    if (wait_si(S_SI, 5000))
        e = RFU_E_ACK_HIGH;
    to_idle(IDLE);
    if (!e && wait_si(0, 20000))
        e = RFU_E_ACK_LOW;
    t = time_us() - t0;
    if (t > r->ack_us_max)
        r->ack_us_max = t;
    return e;
}

int rfu_login(rfu_t *r, int how)
{
    static const uint16_t part[10] = { 0x494E, 0x494E, 0x494E, 0x544E, 0x544E, 0x4E45, 0x4E45, 0x4F44, 0x4F44, 0x8001 };
    uint32_t in, t0, own = 0xFFFF, its = 0x8000;

    r->login_step = 0;
    if (how < 2) {
        /* The core drives SD only while it sends a word there: words of ones. */
        to_idle(IDLE | C_SD | C_SPEAK);
        t0 = time_us();
        while (time_us() - t0 < 60000)
            if (word(0xFFFFFFFFu, &in))
                return RFU_E_CLOCK;
        if (how == 1)
            word(0, &in);
    }
    to_idle(IDLE);
    for (int i = 0; i < 10; i++) {
        wait_us(1100);
        if (word((~its & 0xFFFF) << 16 | part[i], &in))
            return RFU_E_CLOCK;
        r->login_got[i] = in;
        if (i >= 2 && in != ((uint32_t)part[i] << 16 | (~own & 0xFFFF)))
            return RFU_E_ANSWER;
        own = part[i];
        its = in >> 16;
        r->login_step = (uint8_t)(i + 1);
    }
    wait_us(1100);
    return 0;
}

int rfu_cmd(rfu_t *r, int cmd, const uint32_t *data, int n, uint32_t *out, int max)
{
    uint32_t in = 0;
    int e, count;

    for (int i = -1; i < n; i++) {
        if (word(i < 0 ? 0x99660000u | (uint32_t)n << 8 | (uint32_t)cmd : data[i], &in))
            return RFU_E_CLOCK;
        r->words++;
        if ((e = ready(r)))
            return e;
    }
    if (word(0x80000000u, &in))
        return RFU_E_CLOCK;
    if ((e = ready(r)))
        return e;
    r->last_got = in;
    if (in >> 16 != 0x9966 || ((in & 0xFF) != (uint32_t)(cmd | 0x80) && (in & 0xFF) != 0xEE))
        return RFU_E_ANSWER;
    count = (int)(in >> 8 & 0xFF);
    e = (in & 0xFF) == 0xEE ? RFU_E_REFUSED : 0;
    for (int i = 0; i < count; i++) {
        int bad;

        if (word(0x80000000u, &in))
            return RFU_E_CLOCK;
        if (i < max && !e)
            out[i] = in;
        if (e)
            r->last_got = in;
        if ((bad = ready(r)))
            return bad;
    }
    return e ? e : count;
}
