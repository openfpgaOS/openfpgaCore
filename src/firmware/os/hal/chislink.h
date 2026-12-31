//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * openfpgaOS ChisLink driver
 *
 * A ChisLink on the GBA-style link port (link_gba.v) brings two things: an
 * Xbox Wireless Controller over Bluetooth LE, which counts as player 1's
 * controller in every app, and UDP over Wi-Fi (api/of_udp.h).
 *
 * Everything runs in interrupts, word by word.  Without the port in the core
 * the driver never starts; with nothing plugged in it sends one word per
 * second.
 */

#ifndef OFOS_CHISLINK_H
#define OFOS_CHISLINK_H

#include <stdint.h>
#include "of_udp.h"

/* Before the app starts.  Does nothing on a core without the port. */
void chislink_start(void);

/* Leaves the port to somebody else until the next chislink_start().  Returns
 * whether the driver had it. */
int chislink_stop(void);

/* The fast way of the link's interrupt for another driver, while this one is
 * stopped.  0 gives it back.  With interrupts off. */
void chislink_vector_lend(void (*cb)(uint32_t word));

/* Starts what is due.  Any context, the more often the better: from the timer
 * once per millisecond while a ChisLink answers, else from vsync and input. */
void chislink_tick(void);

/* The controller in the units of of_input_state_t.  pressed and released
 * collect what happened since the last call, so that a short tap between two
 * polls counts.  Returns 0 if there is none; then it is all zero. */
typedef struct {
    uint32_t buttons, pressed, released;    /* OF_BTN_* */
    int16_t  lx, ly, rx, ry;
    uint16_t lt, rt;                        /* 0 to 32736 */
} chislink_pad_t;
int chislink_pad_read(chislink_pad_t *out);

/* It answers. */
int chislink_there(void);
/* A word came since chislink_start(), whatever it was: something makes the clock, perhaps a slow ChisLink. */
int chislink_heard(void);

/* api/of_udp.h */
int  chislink_wifi(int want, struct of_wifi_info *out);
int  chislink_udp_open(uint16_t port);
void chislink_udp_close(int sock);
int  chislink_udp_send(int sock, uint32_t ip, uint16_t port, const void *data, uint32_t len);
int  chislink_udp_recv(int sock, uint32_t *ip, uint16_t *port, void *data, uint32_t size);
int  chislink_resolve(const char *name, uint32_t *ip);

#endif /* OFOS_CHISLINK_H */
