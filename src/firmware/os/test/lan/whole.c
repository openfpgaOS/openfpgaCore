//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
/* A Pocket with all of it, netport.c, cable.c and radio.c, but no ChisLink. */
#include <string.h>
#include "netport.h"
#include "chislink.h"
#include "cable.h"
#include "radio.h"
#include "of_udp.h"
#include "host_test.h"
/* The ChisLink driver is on the port first.  Like the real one it offers a word all the time. */
static int waits;
static void idle(uint32_t word) { (void)word; if (waits) link_give(0x10101u); }
void chislink_tick(void) { }
void chislink_start(void) { link_ctrl(2); link_ctrl(1); chislink_vector_lend(idle); waits = 1; link_give(0x10101u); }
int  chislink_stop(void) { if (waits) { waits = 0; chislink_vector_lend(0); link_ctrl(2); } return 0; }
int  whole_choice = 1;
int  chislink_wifi(int want, struct of_wifi_info *out) { (void)want; if (out) memset(out, 0, sizeof(*out)); return OF_WIFI_NO_ADAPTER; }
int  chislink_udp_open(uint16_t p) { (void)p; return -1; }
void chislink_udp_close(int s) { (void)s; }
int  chislink_udp_send(int s, uint32_t i, uint16_t p, const void *d, uint32_t n) { (void)s; (void)i; (void)p; (void)d; (void)n; return -1; }
int  chislink_udp_recv(int s, uint32_t *i, uint16_t *p, void *d, uint32_t n) { (void)s; (void)i; (void)p; (void)d; (void)n; return -1; }
int  chislink_resolve(const char *n, uint32_t *ip) { (void)n; (void)ip; return -1; }
int  chislink_there(void) { return 0; }
int  chislink_heard(void) { return 0; }
int  whole_boot, whole_found = -2, whole_sure;      /* boot first, then the choice, if there is one */
static int booting;
void whole_start(void) { struct of_wifi_info w; if (whole_boot) { booting = 1; whole_found = -2; net_boot(); return; } chislink_start(); net_wifi(whole_choice, &w); }
int  whole_wifi(void)  { if (booting || !whole_choice) return 0; return net_wifi(1, 0); }
void whole_stop(void)  { net_release(); }
void whole_tick(void)
{
    net_tick();
    if (!booting || !net_boot_look()) return;
    booting = 0;
    whole_found = net_found(&whole_sure);
    if (whole_choice) net_wifi(whole_choice, 0);
}
#ifdef ON_AIR
int  whole_state(void) { return radio_state(); }
void whole_info(radio_info_t *i) { radio_info(i); }
#else
int  whole_state(void) { return cable_state(); }
void whole_info(cable_info_t *i) { cable_info(i); }
#endif
