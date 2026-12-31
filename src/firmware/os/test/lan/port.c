//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
/* hal/netport.c: who gets the port, and what an app sees meanwhile. */
#include <stdio.h>
#include <string.h>
#include "netport.h"
#include "chislink.h"
#include "cable.h"
#include "lan.h"
#include "of_udp.h"

static uint32_t now = 0xFFF00000u;
static int adapter, can = 1, cab, owner = 1, ok, failed;      /* owner: 1 ChisLink driver, 2 cable */

uint32_t of_timer_get_us(void) { return now; }
void chislink_tick(void) { }
void chislink_start(void) { owner = 1; }
int  chislink_stop(void) { owner = 0; return 0; }
int  chislink_wifi(int want, struct of_wifi_info *out) { (void)want; if (out) { memset(out, 0, sizeof(*out)); out->state = adapter; } return adapter; }
int  chislink_udp_open(uint16_t p) { (void)p; return 1; }
void chislink_udp_close(int s) { (void)s; }
int  chislink_udp_send(int s, uint32_t i, uint16_t p, const void *d, uint32_t n) { (void)s; (void)i; (void)p; (void)d; return (int)n; }
int  chislink_udp_recv(int s, uint32_t *i, uint16_t *p, void *d, uint32_t n) { (void)s; (void)i; (void)p; (void)d; (void)n; return 0; }
int  chislink_resolve(const char *n, uint32_t *ip) { (void)n; (void)ip; return -1; }
int  cable_possible(void) { return can; }
void cable_start(void) { owner = 2; }
void cable_stop(void) { if (owner == 2) owner = 0; }
void cable_tick(void) { }
int  cable_state(void) { return cab; }
uint32_t lan_ip(void) { return 0xA9FE0102u; }
int  lan_is_empty(void) { return 1; }
int  lan_open(uint16_t p) { (void)p; return 2; }
void lan_close(int s) { (void)s; }
int  lan_send(int s, uint32_t i, uint16_t p, const void *d, uint32_t n) { (void)s; (void)i; (void)p; (void)d; return (int)n; }
int  lan_recv(int s, uint32_t *i, uint16_t *p, void *d, uint32_t n) { (void)s; (void)i; (void)p; (void)d; (void)n; return 0; }

static void check(int good, const char *what) { if (good) ok++; else { failed++; printf("FAIL: %s\n", what); } }
/* Ask as a game does; ms until this state, or -1. */
static int until(int state, int ms, struct of_wifi_info *w)
{
    net_wifi(1, w);                     /* as a host does: once, then only looks */
    for (int t = 0; t <= ms; t += 5, now += 5000) {
        net_tick();
        if (net_wifi(0, w) == state) return t;
    }
    return -1;
}

/* Once the driver saw a ChisLink it does not forget it, so this is a run of its own. */
static int with_chislink(void)
{
    struct of_wifi_info w;

    adapter = OF_WIFI_JOINING;
    check(until(OF_WIFI_ON, 20000, &w) < 0 && owner == 1, "a ChisLink that joins keeps the port");
    adapter = OF_WIFI_NO_ADAPTER;
    check(until(OF_WIFI_ON, 30000, &w) < 0 && owner == 1, "a ChisLink that was there keeps the port");
    return 0;
}

static int without(void)
{
    struct of_wifi_info w;
    int t;

    for (int i = 0; i < 1000; i++, now += 20000) { net_wifi(0, &w); net_tick(); }
    check(owner == 1, "a question alone does not take the port");
    can = 0;
    check(until(OF_WIFI_ON, 20000, &w) < 0 && owner == 1, "a core without the cable");
    can = 1;
    net_release(); chislink_start(); now += 5000000;
    t = until(OF_WIFI_ON, 19000, &w);
    check(t > 10000 && t < 12000 && owner == 2 && w.ip == 0xA9FE0102u, "alone: a network before a game gives up after 20 s");
    check(net_udp_open(26000) == 2, "a socket while alone");
    cab = CABLE_SEEN; check(net_wifi(1, &w) == OF_WIFI_ON, "somebody comes");
    cab = CABLE_ON;   check(net_wifi(0, &w) == OF_WIFI_ON, "connected");
    cab = CABLE_NOTHING; now += 60000000; check(net_wifi(0, &w) == OF_WIFI_ON && owner == 2, "the other one is gone, the network stays");
    cab = CABLE_FOREIGN; adapter = OF_WIFI_OFF;
    check(net_wifi(1, &w) == OF_WIFI_OFF && owner == 1, "a ChisLink that woke up gets the port");
    net_release(); check(owner == 0, "nobody has the port after the game");
    return 0;
}

int main(int argc, char **argv)
{
    (void)argv;
    if (argc > 1) with_chislink(); else without();
    printf("=== Results: %d passed, %d failed ===\n", ok, failed);
    return failed != 0;
}
