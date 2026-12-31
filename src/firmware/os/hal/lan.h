//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * openfpgaOS small network: UDP between up to four Pockets
 *
 * Apps see the calls of of_udp.h and cannot tell it from a Wi-Fi.  Every Pocket
 * has a random address, 169.254.x.y, and 255.255.255.255 is everybody.
 *
 * lan.c has the sockets and queues.  What brings the bytes to the others is a
 * carrier (cable.c, radio.c).  A carrier knows its members by slot, 0 to 3, one of them
 * is this Pocket.  For every other slot there is one stream of words in each
 * direction.  The carrier takes words with lan_pull(), in pieces of any size,
 * and hands what it receives to lan_push(), all of it and in the same order.
 * It loses nothing: it repeats what did not arrive, or resets the slot.
 */

#ifndef OFOS_LAN_H
#define OFOS_LAN_H

#include <stdint.h>

#define LAN_SLOTS 4
#define LAN_NET   0xA9FE0000u           /* 169.254.0.0 */

/* ---------------------------------------------------------- for the carrier.
 * From its interrupt, or with interrupts off. */
void     lan_reset(uint32_t random);            /* new address, nobody there */
uint32_t lan_ip(void);
void     lan_hold(int on);                      /* an app uses the network: lan_reset only empties the slots */
void     lan_new_ip(uint32_t random);           /* somebody has the same.  Not while a socket is open: */
int      lan_ip_in_use(void);
void     lan_slot(int slot, uint32_t ip);       /* who is there, 0 for nobody.  Empties both streams */
int      lan_waiting(int slot);                 /* something to pull? */
uint32_t lan_pull(int slot, uint32_t *words, uint32_t max);
void     lan_push(int slot, const uint32_t *words, uint32_t n);

/* ------------------------------------------------- for the apps (netport.c).
 * As in of_udp.h, but lan_send never touches the carrier. */
int  lan_open(uint16_t port);
void lan_close(int sock);
int  lan_is_empty(void);                        /* everything was pulled */
int  lan_send(int sock, uint32_t ip, uint16_t port, const void *data, uint32_t len);
int  lan_recv(int sock, uint32_t *ip, uint16_t *port, void *data, uint32_t size);

#endif /* OFOS_LAN_H */
