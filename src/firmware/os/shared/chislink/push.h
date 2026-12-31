//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * The push protocol between the OS (hal/chislink.c) and our own ChisLink
 * firmware (src/chislink).  The maker's protocol (proto.h) is question and
 * answer: news waits in the ChisLink until the console asks.  Here each side
 * sends when it has something, both ways at once, one frame after the other.
 *
 * Start: a firmware that can do it sets PUSH_CAP in its answer to HELLO.  The
 * console sends the command PUSH_OPCODE on the control channel with two words,
 * PUSH_MAGIC and 1 if it knows of no open sockets (else 0), and gets PUSH_MAGIC
 * back.  From the next word on both push.  A command word of proto.h between
 * two frames ends it.  So the console starts over with HELLO after any error,
 * and programs that know nothing of this work as before.
 *
 * Frame: a header word, then the data in whole words, no pauses needed.
 *   31:28 PUSH_HEAD   27:25 type   24:22 socket   21:11 bytes   10:0 check
 * The check covers type, socket, bytes and data.  A side with nothing to send
 * gives an idle word.  Its last bit is 0, see below.
 *
 * Quiet: after an exchange of two idle words the ChisLink stops the clock.  The
 * console leaves one more idle word in the port, so the ChisLink can send at any
 * time.  The console calls by taking that word back: its "ready" line goes high,
 * PUSH_KICK_US later it gives the first word of its frame.  Did the ChisLink
 * just begin a word?  It ends before that, without anybody at the other side, so
 * its rest reads as ones, which is no idle word: the ChisLink says its own again.
 * Now and then the ChisLink exchanges an idle word to show that it is there.
 *
 * Packets for the console wait in the ChisLink until there is room: at most
 * PUSH_WINDOW per socket are on their way or not yet taken by the app.  The
 * console's idle words carry how many were taken, modulo 256.
 */

#ifndef CHISLINK_PUSH_H
#define CHISLINK_PUSH_H

#include <stdint.h>

#define PUSH_CAP        0x40000000u     /* in the capabilities */
#define PUSH_OPCODE     0x70u
#define PUSH_MAGIC      0x31485350u     /* "PSH1": another number for another version */

#define PUSH_HEAD       0xAu
#define PUSH_IDLE       0x50000000u     /* the ChisLink's */
#define PUSH_SOCKETS    2               /* handles 1 and 2 */
#define PUSH_WINDOW     8
#define PUSH_PART       256             /* bytes: a report never waits for more of a packet than this */
#define PUSH_KICK_US    25              /* more than a word takes */
#define PUSH_ALIVE_MS   100
#define PUSH_COMMAND_MAX 320            /* bytes */

enum {
    /* to the console */
    PUSH_PAD     = 0,   /* a notification of the value named in CLP_BLE_GATT_NOTIFY */
    PUSH_GONE    = 1,   /* the controller hung up. No data */
    PUSH_ANSWER  = 2,   /* 2 bytes number, opcode, CLP_STATUS_*, data */
    PUSH_BAD     = 3,   /* a frame was damaged: start over. No data */
    PUSH_PIECE   = 4,   /* the first bytes of a packet, more follow */
    /* both ways */
    PUSH_PACKET  = 5,   /* or the end of one after PUSH_PIECE. 4 bytes IP, 4 port, data */
    /* to the ChisLink: one at a time */
    PUSH_COMMAND = 6    /* 2 bytes number, opcode, channel, then as in proto.h */
};

static inline uint32_t push_sum(uint32_t sum, uint32_t word)
{
    return ((sum << 5 | sum >> 27) ^ word) * 0x9E3779B1u;
}
static inline uint32_t push_header(uint32_t type, uint32_t sock, uint32_t bytes, uint32_t sum)
{
    uint32_t h = PUSH_HEAD << 28 | type << 25 | sock << 22 | bytes << 11;

    return h | push_sum(sum, h) >> 21;
}
#define PUSH_IS_HEADER(w) ((w) >> 28 == PUSH_HEAD)
#define PUSH_TYPE(w)      ((w) >> 25 & 7u)
#define PUSH_SOCK(w)      ((w) >> 22 & 7u)
#define PUSH_BYTES(w)     ((w) >> 11 & 0x7FFu)
#define PUSH_WORDS(w)     ((PUSH_BYTES(w) + 3) / 4)
/* sum: over the data, from 0 on */
static inline int push_good(uint32_t header, uint32_t sum)
{
    return !((push_sum(sum, header & ~0x7FFu) >> 21 ^ header) & 0x7FFu);
}

/* The console's idle word: how many packets of each socket were taken. */
static inline uint32_t push_idle(uint8_t taken1, uint8_t taken2)
{
    uint32_t t = (uint32_t)taken2 << 8 | taken1;

    return 5u << 28 | t << 12 | ((t ^ t >> 8 ^ 0xA5u) & 0xFFu) << 4;
}
#define PUSH_TAKEN(w, sock) ((uint8_t)((w) >> (4 + 8 * (sock))))        /* sock 1 or 2 */
static inline int push_is_idle(uint32_t w)
{
    return w == push_idle(PUSH_TAKEN(w, 1), PUSH_TAKEN(w, 2));
}

#endif /* CHISLINK_PUSH_H */
