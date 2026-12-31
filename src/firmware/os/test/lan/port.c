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
#include "radio.h"
#include "lan.h"
#include "of_udp.h"

static uint32_t now = 0xFFF00000u;
static int adapter, can = 1, cab, rad, rad_can = 1, resets, held, owner = 1, ok, failed;      /* owner: 1 ChisLink driver, 2 cable, 3 radio */

static void check(int good, const char *what) { if (good) ok++; else { failed++; printf("FAIL: %s\n", what); } }
uint32_t of_timer_get_us(void) { return now; }
void chislink_tick(void) { }
static int starts, there;
int  chislink_there(void) { return owner == 1 && there; }
static int clocked, adapters;
int  chislink_heard(void) { return clocked; }
static int low;
int  cable_line_low(void) { return low; }
void chislink_start(void) { owner = 1; starts++; }
int  chislink_stop(void) { owner = 0; return 0; }
int  chislink_wifi(int want, struct of_wifi_info *out) { (void)want; if (out) { memset(out, 0, sizeof(*out)); out->state = adapter; } return adapter; }
int  chislink_udp_open(uint16_t p) { (void)p; return 1; }
void chislink_udp_close(int s) { (void)s; }
int  chislink_udp_send(int s, uint32_t i, uint16_t p, const void *d, uint32_t n) { (void)s; (void)i; (void)p; (void)d; return (int)n; }
int  chislink_udp_recv(int s, uint32_t *i, uint16_t *p, void *d, uint32_t n) { (void)s; (void)i; (void)p; (void)d; (void)n; return 0; }
int  chislink_resolve(const char *n, uint32_t *ip) { (void)n; (void)ip; return -1; }
int  cable_possible(void) { return can; }
void cable_start(void) { owner = 2; }
void cable_stop(void) { if (owner == 2) { owner = 0; resets += !held; } }
void cable_tick(void) { }
int  cable_state(void) { return cab; }
int  radio_possible(void) { return rad_can; }
void radio_start(void) { adapters++; check(owner == 0, "the port is free for the adapter"); owner = 3; }
void radio_stop(void) { if (owner == 3) { owner = 0; resets += !held; } }
void radio_tick(void) { }
int  radio_state(void) { return rad; }
void lan_hold(int on) { held = on; }
uint32_t lan_ip(void) { return 0xA9FE0102u; }
int  lan_is_empty(void) { return 1; }
int  lan_open(uint16_t p) { (void)p; return 2; }
void lan_close(int s) { (void)s; }
int  lan_send(int s, uint32_t i, uint16_t p, const void *d, uint32_t n) { (void)s; (void)i; (void)p; (void)d; return (int)n; }
int  lan_recv(int s, uint32_t *i, uint16_t *p, void *d, uint32_t n) { (void)s; (void)i; (void)p; (void)d; (void)n; return 0; }

/* Ask as a game does; ms until this state, or -1. */
/* The timer runs only once somebody has asked for it. */
static int ticking;
void of_os_timer_hold(void) { ticking = 1; }
static void tick(void) { if (ticking) net_tick(); }

static int until(int state, int ms, struct of_wifi_info *w)
{
    net_wifi(1, w);                     /* as a host does: once, then only looks */
    for (int t = 0; t <= ms; t += 5, now += 5000) {
        tick();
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

    for (int i = 0; i < 1000; i++, now += 20000) { net_wifi(0, &w); tick(); }
    check(owner == 1, "a question alone does not take the port");
    can = 0;
    check(until(OF_WIFI_ON, 20000, &w) < 0 && owner == 1, "a core without the cable");
    can = 1;
    net_release(); chislink_start(); now += 5000000;
    t = until(OF_WIFI_ON, 19000, &w);
    check(t > 10000 && t < 12000 && owner >= 2 && w.ip == 0xA9FE0102u, "alone: a network before a game gives up after 20 s");
    check(net_udp_open(26000) == 2, "a socket while alone");
    { int c = 0, r = 0; resets = 0;
      for (int i = 0; i < 4000; i++, now += 5000) { rad = owner == 3 && r % 40 != 39 ? RADIO_LOOKING : RADIO_NOTHING; tick(); c += owner == 2; r += owner == 3; }
      check(c > 3000 && r > 100 && c + r == 4000, "cable and adapter take turns, the cable has it most of the time"); check(!resets, "the app keeps its sockets then"); }
    for (int i = 0; i < 4000 && owner != 3; i++, now += 5000) tick();
    rad = RADIO_ALONE; for (int i = 0; i < 4000; i++, now += 5000) tick();
    check(owner == 3, "an adapter keeps the port"); rad = RADIO_ON; check(net_wifi(0, &w) == OF_WIFI_ON, "connected by radio");
    rad = RADIO_NOTHING; now += 20000; tick(); check(owner == 2, "the adapter is gone: the cable again");
    rad_can = 0;
    cab = CABLE_SEEN; check(net_wifi(1, &w) == OF_WIFI_ON, "somebody comes");
    cab = CABLE_ON;   check(net_wifi(0, &w) == OF_WIFI_ON, "connected");
    cab = CABLE_NOTHING; now += 60000000; check(net_wifi(0, &w) == OF_WIFI_ON && owner == 2, "the other one is gone, the network stays");
    cab = CABLE_FOREIGN; adapter = OF_WIFI_OFF;
    check(net_wifi(1, &w) == OF_WIFI_OFF && owner == 1, "a ChisLink that woke up gets the port");
    net_release(); adapter = OF_WIFI_NO_ADAPTER; cab = CABLE_NOTHING; rad_can = 1; rad = RADIO_ALONE; owner = 1; now += 5000000;
    check(until(OF_WIFI_JOINING, 30000, &w) > 0 && owner == 3, "an adapter shows as connecting");
    check(until(OF_WIFI_ON, 8000, &w) >= 0, "and then the network is there");
    net_release(); check(!held, "nothing is kept after the game"); check(owner == 0, "nobody has the port after the game");
    return 0;
}

/* The player chooses. */
static int pick(int want, int state, int ms)
{
    struct of_wifi_info w;

    for (int t = 0; t <= ms; t += 5, now += 5000) {
        if (net_wifi(t ? 1 : want, &w) == state && w.state == state) return t;
        ticking = 1; tick();
    }
    return -1;
}

/* At boot.  Returns the ms it took, or -1. */
static int boot(int awake_after)
{
    net_boot();
    for (int t = 0; t < 5000; t++, now += 1000) {
        there = awake_after >= 0 && t >= awake_after;
        if (net_boot_look()) return t;
    }
    return -1;
}

static int at_boot(void)
{
    struct of_wifi_info w;
    int t, sure;

    adapter = OF_WIFI_NO_ADAPTER; cab = CABLE_NOTHING; rad = RADIO_NOTHING; low = 0;
    t = boot(300); check(t == 300 && net_found(&sure) == OF_NET_CHISLINK && sure && owner == 1, "boot: a ChisLink, and it keeps the port");
    there = 0; low = 1;
    t = boot(-1); check(t > 1600 && t < 2100 && net_found(&sure) == OF_NET_CABLE && !sure && owner == 1, "boot: a line is low, perhaps a cable");
    check(net_wifi(OF_NET_FOUND, &w) == OF_NET_CABLE && w.state == OF_NET_CABLE && owner == 1, "a game sees that, and it changes nothing");
    there = 1; check(net_wifi(OF_NET_FOUND, 0) == OF_NET_CHISLINK, "a ChisLink that wakes up later"); there = 0;
    low = 0;
    t = boot(-1); check(t > 1600 && t < 2100 && net_found(&sure) == 0 && owner == 1, "boot: nothing");
    rad = RADIO_LOOKING; t = boot(-1); check(t > 2000 && t < 2100 && net_found(&sure) == 0 && owner == 1, "boot: an adapter that never answers");
    rad = RADIO_ALONE; t = boot(-1); check(t < 1700 && net_found(&sure) == OF_NET_WIRELESS && sure && owner == 1, "boot: a wireless adapter");
    cab = CABLE_SEEN; t = boot(-1); check(t < 1510 && net_found(&sure) == OF_NET_CABLE && sure && owner == 1, "boot: another Pocket on a cable");
    cab = CABLE_NOTHING; clocked = 1; adapters = 0;
    t = boot(2700); check(t == 2700 && net_found(&sure) == OF_NET_CHISLINK, "boot: a slow ChisLink"); there = 0;
    t = boot(-1); check(t > 3100 && t < 3200 && net_found(&sure) == 0 && owner == 1 && !adapters, "boot: a clock on the port, so no clock from here");
    clocked = 0; boot(-1); check(adapters == 1, "boot: without one the adapter is asked");
    can = 0; adapter = OF_WIFI_UNSUPPORTED; t = boot(-1); check(t == 0 && owner == 1, "boot: a core without the port waits for nothing");
    check(!ticking, "no timer for all that");
    return 0;
}

static int chosen(void)
{
    struct of_wifi_info w;
    int t;

    adapter = OF_WIFI_NO_ADAPTER; can = 0; rad_can = 0;
    check(net_wifi(OF_NET_CABLE, &w) == OF_WIFI_UNSUPPORTED && w.state == OF_WIFI_UNSUPPORTED && owner == 1, "a core without the cable says so");
    check(net_wifi(OF_NET_WIRELESS, 0) == OF_WIFI_UNSUPPORTED && owner == 1, "a core without wireless says so");
    can = rad_can = 1; rad = RADIO_NOTHING; cab = CABLE_NOTHING;
    check(net_wifi(OF_NET_CABLE, &w) == OF_WIFI_NO_ADAPTER && owner == 2, "the cable at once");
    t = pick(OF_NET_CABLE, OF_WIFI_ON, 10000); check(t >= 2900 && t < 3200, "alone on the cable: a network after 3 s");
    for (int i = 0; i < 10000; i++, now += 5000) { tick(); if (owner != 2) break; }
    check(owner == 2, "nothing but the cable is tried");
    check(net_wifi(OF_NET_WIRELESS, &w) == OF_WIFI_NO_ADAPTER && owner == 3, "then wireless instead");
    check(pick(OF_NET_WIRELESS, OF_WIFI_ON, 60000) < 0 && owner == 3, "no adapter: no network, and it goes on looking");
    rad = RADIO_ALONE; check(pick(OF_NET_WIRELESS, OF_WIFI_ON, 4000) >= 0, "the adapter is plugged in later");
    resets = 0; net_wifi(OF_NET_WIRELESS, 0); net_wifi(1, 0); check(!resets, "the same choice again changes nothing");
    starts = 0; check(net_wifi(OF_NET_CHISLINK, &w) == OF_WIFI_NO_ADAPTER && owner == 1 && starts == 1, "back to the ChisLink");
    check(pick(OF_NET_CHISLINK, OF_WIFI_ON, 40000) < 0 && owner == 1 && starts == 1, "and only that");
    adapter = OF_WIFI_ON; check(net_wifi(1, &w) == OF_WIFI_ON && net_udp_open(5) == 1, "it answers");
    cab = CABLE_FOREIGN; check(pick(OF_NET_CABLE, OF_WIFI_ON, 20000) < 0 && owner == 2, "something else on the port is not a cable");
    cab = CABLE_ON; check(pick(OF_NET_CABLE, OF_WIFI_ON, 100) >= 0, "connected at once");
    net_release(); check(owner == 0, "nobody has the port after the game");
    return 0;
}

int main(int argc, char **argv)
{
    (void)argv;
    if (argc > 3) ; else if (argc > 2) chosen(); else if (argc > 1) with_chislink(); else without();
    if (argc > 3) at_boot();
    printf("=== Results: %d passed, %d failed ===\n", ok, failed);
    return failed != 0;
}
