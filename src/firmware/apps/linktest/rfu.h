//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* The GBA wireless adapter ("RFU"), as documented by the gba-link-connection project. Blocking. */
#ifndef RFU_H
#define RFU_H
#include <stdint.h>

enum {
    RFU_HELLO = 0x10, RFU_SIGNAL, RFU_VERSION, RFU_STATUS, RFU_SLOTS, RFU_CONFIG, RFU_BROADCAST, RFU_SETUP,
    RFU_HOST = 0x19, RFU_POLL, RFU_END_HOST, RFU_READ_START, RFU_READ_POLL, RFU_READ_END, RFU_CONNECT,
    RFU_IS_CONNECTED, RFU_FINISH,
    RFU_SEND = 0x24, RFU_RECV = 0x26, RFU_BYE = 0x3d,
};
enum { RFU_E_CLOCK = -1, RFU_E_ACK_HIGH = -2, RFU_E_ACK_LOW = -3, RFU_E_ANSWER = -4, RFU_E_REFUSED = -5 };

typedef struct {
    uint8_t  no_ack;            /* wait 1 ms after each word in place of the ready signals */
    uint8_t  login_step;        /* 0 to 10 */
    uint32_t login_got[10];
    uint32_t last_got;          /* the word that was no answer */
    uint32_t words, ack_us_max;
} rfu_t;

/* how: 0 = reset line high, then let go; 1 = high, then low; 2 = no reset. 0 or -1. */
int rfu_login(rfu_t *r, int how);
/* Words in the answer, or RFU_E_*. */
int rfu_cmd(rfu_t *r, int cmd, const uint32_t *data, int n, uint32_t *out, int max);
#endif
