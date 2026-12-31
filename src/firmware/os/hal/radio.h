//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * openfpgaOS wireless: the carrier of lan.h between two to four Pockets with a
 * Game Boy Advance Wireless Adapter each.
 *
 * Needs link_gba.v with CABLE=2.  See radio.c for the protocol.
 */

#ifndef OFOS_RADIO_H
#define OFOS_RADIO_H

#include <stdint.h>

/* The core can do it. */
int  radio_possible(void);

/* Takes the port, which nobody may use, and looks for an adapter.  That makes a
 * clock on the port, so only with nothing else there. */
void radio_start(void);
void radio_stop(void);

/* Every millisecond, and after lan_send(). */
void radio_tick(void);

enum {
    RADIO_NOTHING,              /* no adapter answers */
    RADIO_LOOKING,              /* not known yet */
    RADIO_ALONE,                /* an adapter, but no other Pocket */
    RADIO_ON,                   /* connected, lan.c can reach it */
};
int  radio_state(void);

typedef struct {
    uint32_t frames_out, frames_in, repeats, bad, restarts, refused;
    uint8_t  phase, me, members;
} radio_info_t;
void radio_info(radio_info_t *out);

#endif /* OFOS_RADIO_H */
