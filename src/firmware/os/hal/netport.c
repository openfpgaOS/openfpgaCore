//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* openfpgaOS network port, see netport.h. */

#include "netport.h"
#include "chislink.h"
#include "cable.h"
#include "radio.h"
#include "lan.h"
#include "timer.h"
#include "of_udp.h"

extern void of_os_timer_hold(void);     /* kernel/syscall.c */

#define LOOK_US  3000000u       /* so long a ChisLink is looked for before the others get their turn */
#define TURN_US  2500000u       /* and up to a quarter more: a cable, before an adapter is looked for */
#define ALONE_US 8000000u       /* nobody there either: the first one may already host */
#define SOON_US  3000000u       /* the same if the player chose the cable or the adapter */
#define WAKE_US  1500000u       /* at boot: so long a ChisLink has to answer */
#define SLOW_US  3000000u       /* if there is a clock on the port: the maker's firmware takes long */
#define HEAR_US  150000u        /* then another Pocket on a cable to be heard */
#define LOGIN_US 400000u        /* and an adapter to answer, which takes 0.1 s */
#define AGAIN_US 15000000u      /* a ChisLink woke up: leave it the port at least so long */

enum { NONE, CABLE, RADIO };
static uint8_t carrier;         /* cable.c or radio.c has the port */
static uint8_t chislink;        /* there was one */
static uint8_t was_on;          /* the network is there and stays, even with nobody else */
static uint8_t wanted;          /* an app asked for the network */
static uint8_t choice;          /* OF_NET_CHISLINK, _CABLE or _WIRELESS: nothing else is looked for */
static uint8_t found, unsure;   /* what was on the port */
static uint8_t look_step, look_low, look_clock;
static uint32_t looked_at, since, turn_at, turn_us, wait_us = LOOK_US;

static void carrier_tick(void)
{
    cable_tick();               /* the one that does not have the port does nothing */
    radio_tick();
}

/* The app keeps its address and its sockets. */
static void carrier_set(uint32_t which, uint32_t now)
{
    lan_hold(which && was_on);
    cable_stop();
    radio_stop();
    carrier = (uint8_t)which;
    if (which)
        of_os_timer_hold();
    if (which == CABLE)
        cable_start();
    else if (which == RADIO)
        radio_start();
    turn_at = now;
    turn_us = TURN_US + (now >> 3) % (TURN_US / 4);     /* not in step with the other Pocket */
}

/* OF_WIFI_ON: connected.  JOINING: there is something. */
static int carrier_state(void)
{
    if (carrier == RADIO) {
        int s = radio_state();

        return s == RADIO_ON ? OF_WIFI_ON : s == RADIO_ALONE ? OF_WIFI_JOINING : OF_WIFI_NO_ADAPTER;
    } else {
        int s = cable_state();

        return s == CABLE_ON ? OF_WIFI_ON : s == CABLE_SEEN ? OF_WIFI_JOINING : OF_WIFI_NO_ADAPTER;
    }
}

/* An app asks for the network once, and later only whether it is there. So the
 * search for a cable or an adapter goes on here. */
static void search(uint32_t now)
{
    if (choice) {
        if (carrier == CABLE)
            was_on |= cable_state() == CABLE_ON ||
                      (now - since > SOON_US && cable_state() != CABLE_FOREIGN);
        else if (carrier == RADIO && radio_state() == RADIO_NOTHING && now - turn_at > 500000u)
            carrier_set(RADIO, now);            /* it may be plugged in later */
        else if (carrier == RADIO)
            was_on |= radio_state() == RADIO_ON ||
                      (now - since > SOON_US && radio_state() == RADIO_ALONE);
        return;
    }
    if (carrier) {
        int s = carrier_state();

        was_on |= s == OF_WIFI_ON ||
                  (now - since > ALONE_US && (s == OF_WIFI_NO_ADAPTER || carrier == RADIO));
        if (carrier == RADIO) {
            if (radio_state() == RADIO_NOTHING)
                carrier_set(CABLE, now);
        } else if (cable_state() != CABLE_NOTHING) {
            turn_at = now;
        } else if (now - turn_at > turn_us && radio_possible()) {
            carrier_set(RADIO, now);
        }
        return;
    }
    if (chislink || !cable_possible())
        return;
    if (chislink_wifi(0, 0) != OF_WIFI_NO_ADAPTER) {
        chislink = 1;
        return;
    }
    if (now - since < wait_us)
        return;
    chislink_stop();
    was_on = 0;
    since = now;
    carrier_set(CABLE, now);
}

void net_tick(void)
{
    chislink_tick();
    carrier_tick();
    if (wanted && of_timer_get_us() - looked_at > 10000u) {
        looked_at = of_timer_get_us();
        search(looked_at);
    }
}

void net_release(void)
{
    carrier_set(NONE, 0);
    was_on = 0;
    wanted = 0;
    choice = 0;
    chislink_stop();
}

/* The player says what is on the port.  0: this core cannot do it. */
static int choose(int want)
{
    uint32_t now = of_timer_get_us();

    if (want == OF_NET_CABLE ? !cable_possible() : want == OF_NET_WIRELESS && !radio_possible())
        return 0;
    was_on = 0;                         /* another network: another address, no sockets */
    if (carrier)
        carrier_set(NONE, now);
    else if (want != OF_NET_CHISLINK)
        chislink_stop();
    if (want == OF_NET_CABLE)
        carrier_set(CABLE, now);
    else if (want == OF_NET_WIRELESS)
        carrier_set(RADIO, now);
    else if (choice || chislink_wifi(0, 0) == OF_WIFI_UNSUPPORTED)
        chislink_start();
    choice = (uint8_t)want;
    since = looked_at = now;
    wanted = 1;
    return 1;
}

/* AT BOOT.  A ChisLink answers by itself.  A wireless adapter does when it is asked,
 * with a clock on the port, so that comes last.  A cable cannot be asked: another
 * Pocket is heard only if it looks for others or plays right now.  Else there is
 * only the level of SI, see cable_line_low(). */
void net_boot(void)
{
    chislink_start();
    since = of_timer_get_us();
    look_step = NONE;
}

static int boot_done(int what, int guess)
{
    cable_stop();
    radio_stop();
    found = (uint8_t)what;
    unsure = (uint8_t)guess;
    if (what != OF_NET_CHISLINK)
        chislink_start();
    return 1;
}

int net_boot_look(void)
{
    uint32_t now = of_timer_get_us();
    int s;

    switch (look_step) {
    case NONE:
        chislink_tick();
        if (chislink_there())
            return boot_done(OF_NET_CHISLINK, 0);
        if (chislink_wifi(0, 0) == OF_WIFI_UNSUPPORTED)
            return 1;
        look_clock = (uint8_t)chislink_heard();
        if (now - since < (look_clock ? SLOW_US : WAKE_US))
            return 0;
        if (!cable_possible())
            return boot_done(0, 0);
        chislink_stop();
        cable_start();
        look_step = CABLE;
        look_low = 0;
        since = now;
        return 0;
    case CABLE:
        if (cable_line_low())
            look_low = 1;
        cable_tick();
        s = cable_state();
        if (s != CABLE_NOTHING)
            return boot_done(s == CABLE_FOREIGN ? 0 : OF_NET_CABLE, 0);
        if (now - since < HEAR_US)
            return 0;
        if (look_clock)                 /* two must not make the clock at once */
            return boot_done(look_low ? OF_NET_CABLE : 0, look_low);
        cable_stop();
        radio_start();
        look_step = RADIO;
        since = now;
        return 0;
    default:
        radio_tick();
        s = radio_state();
        if (s == RADIO_LOOKING && now - since < LOGIN_US)
            return 0;
        if (s == RADIO_ALONE || s == RADIO_ON)
            return boot_done(OF_NET_WIRELESS, 0);
        return boot_done(look_low ? OF_NET_CABLE : 0, look_low);
    }
}

int net_found(int *sure)
{
    int s = carrier ? carrier_state() : OF_WIFI_NO_ADAPTER;

    if (!carrier && chislink_there())
        found = OF_NET_CHISLINK;        /* it may have woken up later */
    else if (s > OF_WIFI_NO_ADAPTER)
        found = carrier == CABLE ? OF_NET_CABLE : OF_NET_WIRELESS;
    if (s > OF_WIFI_NO_ADAPTER || found == OF_NET_CHISLINK)
        unsure = 0;
    if (sure)
        *sure = !unsure;
    return found || carrier || chislink_wifi(0, 0) != OF_WIFI_UNSUPPORTED ? found : -1;
}

int net_wifi(int want, struct of_wifi_info *out)
{
    struct of_wifi_info i;
    int state;

    if (want == OF_NET_FOUND) {
        __builtin_memset(&i, 0, sizeof(i));
        i.state = net_found(0);
        if (out)
            *out = i;
        return i.state;
    }

    if (want > OF_NET_ANY && want != choice &&
        (want > OF_NET_WIRELESS || !choose(want))) {
        __builtin_memset(&i, 0, sizeof(i));
        i.state = OF_WIFI_UNSUPPORTED;
        if (out)
            *out = i;
        return OF_WIFI_UNSUPPORTED;
    }
    if (!carrier) {
        state = chislink_wifi(want, out);
        if (want && !wanted) {
            since = looked_at = of_timer_get_us();
            wanted = 1;
            if (!choice && cable_possible())
                of_os_timer_hold();     /* net_tick() searches, and nothing else may run the timer */
        }
        return state;
    }
    __builtin_memset(&i, 0, sizeof(i));
    carrier_tick();
    if (!choice && carrier == CABLE && cable_state() == CABLE_FOREIGN) {
        carrier_set(NONE, 0);
        since = of_timer_get_us();
        wait_us = AGAIN_US;
        chislink_start();
        return chislink_wifi(want, out);
    }
    i.state = (uint8_t)carrier_state();
    was_on |= i.state == OF_WIFI_ON;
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
    if (!carrier)
        return chislink_udp_open(port);
    return was_on ? lan_open(port) : -1;
}

void net_udp_close(int sock)
{
    uint32_t t0 = of_timer_get_us();

    if (!carrier) {
        chislink_udp_close(sock);
        return;
    }
    /* The last packets say goodbye. */
    while (!lan_is_empty() && of_timer_get_us() - t0 < 500000u)
        carrier_tick();
    lan_close(sock);
}

int net_udp_send(int sock, uint32_t ip, uint16_t port, const void *data, uint32_t len)
{
    int r;

    if (!carrier)
        return chislink_udp_send(sock, ip, port, data, len);
    r = lan_send(sock, ip, port, data, len);
    carrier_tick();
    return r;
}

int net_udp_recv(int sock, uint32_t *ip, uint16_t *port, void *data, uint32_t size)
{
    int r;

    if (!carrier)
        return chislink_udp_recv(sock, ip, port, data, size);
    r = lan_recv(sock, ip, port, data, size);
    if (!r)
        carrier_tick();
    return r;
}

/* There are no names, only "169.254.1.2". */
int net_resolve(const char *name, uint32_t *ip)
{
    uint32_t v = 0;

    if (!carrier)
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
