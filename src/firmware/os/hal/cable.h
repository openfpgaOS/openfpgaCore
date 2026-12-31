//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * openfpgaOS link cable: the carrier of lan.h between two to four Pockets.
 *
 * Needs link_gba.v with CABLE=1.  See cable.c for the protocol.
 */

#ifndef OFOS_CABLE_H
#define OFOS_CABLE_H

#include <stdint.h>

/* The core can do it. */
int  cable_possible(void);

/* Takes the port, which nobody may use, and looks for other Pockets. */
void cable_start(void);
void cable_stop(void);

/* Every millisecond, and after lan_send(). */
void cable_tick(void);

enum {
    CABLE_NOTHING,              /* no other Pocket */
    CABLE_SEEN,                 /* there is one */
    CABLE_ON,                   /* connected, lan.c can reach it */
    CABLE_FOREIGN,              /* something else is on the port, a ChisLink that woke up */
};
int  cable_state(void);

/* SI at this moment.  A GBA cable ties it to ground in its first plug, and a Pocket at
 * the other end mostly holds it low. */
int  cable_line_low(void);

typedef struct {
    uint32_t frames_out, frames_in, repeats, bad, stalls, seeks;
    uint8_t  role, me, members, crossed, level;
} cable_info_t;
void cable_info(cable_info_t *out);

#endif /* OFOS_CABLE_H */
