//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* PS/2 keyboard and mouse on the Analogizer's controller port (common/ps2_port.v, ANALOGIZER_PS2=1). They are handed on in
 * the words of the dock's keyboard and mouse, so the rest of the input code and the games see no difference. */

#ifndef OFOS_PS2_H
#define OFOS_PS2_H

#include <stdint.h>

#define SNAC_PS2 0x14       /* "SNAC Adapter" in the menu */

/* All calls but ps2_slot() with interrupts off. now: milliseconds, may wrap. */
void ps2_enable(int on, uint32_t now);
int  ps2_service(uint32_t now);     /* takes frames; 1 = one mouse report is in the slot words, call again */
void ps2_tick(uint32_t now);        /* once per frame or more often: talks to the mouse */

/* player 2 keyboard, 3 mouse. 0 = nothing there, use the dock. */
int  ps2_slot(int player, uint32_t *key, uint32_t *joy, uint32_t *trig);

/* 1 while the menu's SNAC Adapter is PS/2.  Callers on hot paths (every interrupt, every input poll) ask this first,
 * so that a core without PS/2 pays neither the clock read nor an interrupt lock for it. */
int  ps2_active(void);

#endif /* OFOS_PS2_H */
