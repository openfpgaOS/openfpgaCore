//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* openfpgaOS network port, see netport.h. */

#include "netport.h"
#include "chislink.h"
#include "cable.h"
#include "lan.h"
#include "timer.h"
#include "of_udp.h"

#define LOOK_US  3000000u       /* so long an app asks for a ChisLink before the cable gets its turn */
#define AGAIN_US 15000000u      /* a ChisLink woke up: leave it the port at least so long */

static uint8_t cable;           /* the port is cable.c's */
static uint8_t chislink;        /* there was one */
static uint8_t was_on;          /* the cable worked: the network stays, even with nobody there */
static uint8_t asking;
static uint32_t asked_at, since, wait_us = LOOK_US;

void net_tick(void)
{
    chislink_tick();
    cable_tick();
}

void net_release(void)
{
    cable_stop();
    cable = 0;
    chislink_stop();
}

static void look_for_cable(int state)
{
    uint32_t now = of_timer_get_us();

    if (state != OF_WIFI_NO_ADAPTER) {
        chislink |= state != OF_WIFI_UNSUPPORTED;
        asking = 0;
        return;
    }
    if (chislink || !cable_possible())
        return;
    if (!asking || now - asked_at > 1000000u) {
        asking = 1;
        since = now;
    }
    asked_at = now;
    if (now - since < wait_us)
        return;
    chislink_stop();
    cable_start();
    cable = 1;
    was_on = 0;
}

int net_wifi(int want, struct of_wifi_info *out)
{
    struct of_wifi_info i;
    int state;

    if (!cable) {
        state = chislink_wifi(want, out);
        if (want)
            look_for_cable(state);
        return state;
    }
    __builtin_memset(&i, 0, sizeof(i));
    cable_tick();
    switch (cable_state()) {
    case CABLE_FOREIGN:
        cable_stop();
        cable = 0;
        asking = 0;
        wait_us = AGAIN_US;
        chislink_start();
        return chislink_wifi(want, out);
    case CABLE_ON:
        was_on = 1;
        break;
    case CABLE_SEEN:
        i.state = OF_WIFI_JOINING;
        break;
    default:
        i.state = OF_WIFI_NO_ADAPTER;
        break;
    }
    if (was_on) {
        i.state = OF_WIFI_ON;
        i.ip = lan_ip();
    }
    if (out)
        *out = i;
    return i.state;
}

int net_udp_open(uint16_t port)
{
    if (!cable)
        return chislink_udp_open(port);
    return was_on ? lan_open(port) : -1;
}

void net_udp_close(int sock)
{
    uint32_t t0 = of_timer_get_us();

    if (!cable) {
        chislink_udp_close(sock);
        return;
    }
    /* The last packets say goodbye. */
    while (!lan_is_empty() && of_timer_get_us() - t0 < 500000u)
        cable_tick();
    lan_close(sock);
}

int net_udp_send(int sock, uint32_t ip, uint16_t port, const void *data, uint32_t len)
{
    int r;

    if (!cable)
        return chislink_udp_send(sock, ip, port, data, len);
    r = lan_send(sock, ip, port, data, len);
    cable_tick();
    return r;
}

int net_udp_recv(int sock, uint32_t *ip, uint16_t *port, void *data, uint32_t size)
{
    int r;

    if (!cable)
        return chislink_udp_recv(sock, ip, port, data, size);
    r = lan_recv(sock, ip, port, data, size);
    if (!r)
        cable_tick();
    return r;
}

/* On a cable there are no names, only "169.254.1.2". */
int net_resolve(const char *name, uint32_t *ip)
{
    uint32_t v = 0;

    if (!cable)
        return chislink_resolve(name, ip);
    if (!was_on || !name)
        return -1;
    for (int part = 0; part < 4; part++) {
        uint32_t n = 0;

        if (*name < '0' || *name > '9')
            return -1;
        while (*name >= '0' && *name <= '9' && n < 256)
            n = n * 10 + (uint32_t)(*name++ - '0');
        if (n > 255 || *name != (part < 3 ? '.' : 0))
            return -1;
        name++;
        v = v << 8 | n;
    }
    *ip = v;
    return 0;
}
