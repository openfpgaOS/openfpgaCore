//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * openfpgaOS: what of_udp.h calls.  A ChisLink on the link port comes first.  If
 * none answers, the port looks for other Pockets on a link cable (cable.h).
 */

#ifndef OFOS_NETPORT_H
#define OFOS_NETPORT_H

#include <stdint.h>

struct of_wifi_info;
void net_tick(void);            /* every millisecond, or as often as there is a tick */
void net_boot(void);            /* the ChisLink driver starts; then, before the app runs: */
int  net_boot_look(void);       /* what is on the port?  Every millisecond until it returns 1 */
int  net_found(int *sure);      /* OF_NET_CHISLINK, _CABLE, _WIRELESS, or 0; -1: no port */
void net_release(void);         /* an app wants the link port for itself */
int  net_wifi(int want, struct of_wifi_info *out);
int  net_udp_open(uint16_t port);
void net_udp_close(int sock);
int  net_udp_send(int sock, uint32_t ip, uint16_t port, const void *data, uint32_t len);
int  net_udp_recv(int sock, uint32_t *ip, uint16_t *port, void *data, uint32_t size);
int  net_resolve(const char *name, uint32_t *ip);

#endif /* OFOS_NETPORT_H */
