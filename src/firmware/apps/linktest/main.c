//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * linktest -- what works on the link port of a Pocket: which lines of a link
 * cable, a GBA wireless adapter, and the network of the OS between Pockets.
 *
 * Needs a core with LINK_CABLE=1.  With the argument "net" it uses the OS's
 * network; without, it drives the port itself and the OS must leave it alone
 * ([os] CHISLINK=0).
 */
#include <stdio.h>
#include <string.h>
#include "port.h"
#include "rfu.h"

enum { A = 1, B = 2, X = 4, Y = 8 };
#ifdef HOST_TEST
int  pad(void);                         /* newly pressed */
void say(const char *fmt, ...);
#else
#include <unistd.h>
#include "of_udp.h"
static int pad(void)
{
    static uint32_t last;
    uint32_t t = time_us();

    if (t - last < 8000)                /* the OS reads the buttons once a frame */
        return 0;
    last = t;
    of_input_poll();
    return (of_btn_pressed(OF_BTN_A) ? A : 0) | (of_btn_pressed(OF_BTN_B) ? B : 0) |
           (of_btn_pressed(OF_BTN_X) ? X : 0) | (of_btn_pressed(OF_BTN_Y) ? Y : 0);
}
#define say(...) (printf(__VA_ARGS__), fflush(stdout))
#endif

/* ---- Cable: one Pocket speaks, the other one hears what arrives on which line ---- */

#define PULSES 40
#define WORDS  80
#define MARK   0xC35A0000u

static struct {
    uint32_t edges, words, si_good, sd_good, si_bad, sd_bad, last_us;
    uint32_t line, use_sd, si_low, si_high;
} ear;

static void ear_arm(void)
{
    link_wr(CTRL, C_RESET);
    link_wr(CTRL, C_ENABLE | (ear.use_sd ? C_SD : 0));
    link_wr(TX, 0xFFFFFFFFu);
}

static void ear_clear(void)
{
    memset(&ear, 0, sizeof(ear));
    ear.line = link_rd(CTRL) & S_SI;
}

/* The other one sends every word on SO and on SD. This one takes them from SI
 * and from SD in turn. */
static void listen(void)
{
    static uint32_t part_at;
    uint32_t s = link_rd(CTRL), now = time_us();

    if (s & S_SI) ear.si_high++; else ear.si_low++;
    if ((s & S_SI) != ear.line) {
        ear.line = s & S_SI;
        ear.edges++;
        ear.last_us = now;
    }
    if (s & S_RX) {
        uint32_t w = link_rd(RX);
        int good = (w & 0xFFFFFF00u) == MARK;

        ear.words++;
        ear.last_us = now;
        if (ear.use_sd) { if (good) ear.sd_good++; else ear.sd_bad++; }
        else            { if (good) ear.si_good++; else ear.si_bad++; }
        ear.use_sd ^= 1;
        ear_arm();
        part_at = now;
    } else if (S_LEFT(s) == 32)
        part_at = now;
    else if (now - part_at > 2000)      /* a word without its end */
        ear_arm();
}

static void speak(void)
{
    uint32_t own = 0, s, t0;

    /* The ready line alone, slowly. */
    for (int i = 0; i < PULSES; i++) {
        link_wr(CTRL, C_RESET);
        link_wr(CTRL, C_ENABLE);
        link_wr(TX, 0);
        wait_us(2500);
        s = link_rd(CTRL) & S_SI;
        link_wr(CTRL, C_RESET);
        link_wr(CTRL, C_ENABLE);
        wait_us(2500);
        own += s != (link_rd(CTRL) & S_SI);
    }
    link_wr(CTRL, C_RESET);
    link_wr(CTRL, C_ENABLE | C_MASTER | C_SD | C_SPEAK);
    wait_us(20000);
    for (int i = 0; i < WORDS; i++) {
        t0 = time_us();
        link_wr(TX, MARK | (uint32_t)i);
        while (!(link_rd(CTRL) & S_RX) && time_us() - t0 < 2000) { }
        link_rd(RX);
        wait_us(3000);
    }
    if (own > PULSES / 2)
        say("My own signal comes back to me!\n");
}

static void ear_report(void)
{
    int half = WORDS / 4;               /* half of what can arrive on each line */

    say("\nHeard from the other Pocket:\n");
    say(" SO-SI line   %s (%lu changes)\n", ear.edges > PULSES ? "yes" : "NO", (unsigned long)ear.edges);
    say(" clock line   %s (%lu of %d)\n", ear.words >= WORDS / 2 ? "yes" : "NO", (unsigned long)ear.words, WORDS);
    say(" data, SO-SI  %s (%lu good, %lu bad)\n", ear.si_good >= (uint32_t)half ? "yes" : "NO",
        (unsigned long)ear.si_good, (unsigned long)ear.si_bad);
    say(" data, SD     %s (%lu good, %lu bad)\n", ear.sd_good >= (uint32_t)half ? "yes" : "NO",
        (unsigned long)ear.sd_good, (unsigned long)ear.sd_bad);
    if (ear.words < WORDS / 2)
        say(" No clock: this will not work.\n");
    else if (ear.si_good >= (uint32_t)half && ear.sd_good >= (uint32_t)half)
        say(" = GBA cable, this is plug 2\n");
    else if (ear.sd_good >= (uint32_t)half)
        say(" = GBA cable, this is plug 1\n");
    else if (ear.si_good >= (uint32_t)half)
        say(" = GB cable, crossed\n");
    else
        say(" = no data line works\n");
}

/* ---- GBA wireless adapter ---- */

#define GAME_ID 0x5A01u
static rfu_t rfu;

static const char *why(int e)
{
    switch (e) {
    case RFU_E_CLOCK:    return "the port did not finish a word";
    case RFU_E_ACK_HIGH: return "no ready signal (SI stays low)";
    case RFU_E_ACK_LOW:  return "no ready signal (SI stays high)";
    case RFU_E_ANSWER:   return "a wrong answer";
    case RFU_E_REFUSED:  return "refused";
    }
    return "?";
}

static int ask(const char *name, int cmd, const uint32_t *data, int n, uint32_t *out, int max)
{
    int e = rfu_cmd(&rfu, cmd, data, n, out, max);

    if (e < 0)
        say("%s: %s, %08lx\n", name, why(e), (unsigned long)rfu.last_got);
    return e;
}

static int find_adapter(void)
{
    static const char *const how_name[] = { "reset", "reset, then low", "no reset" };
    uint32_t v[2] = { 0, 0 };
    int how, e = 0;

    link_wr(CTRL, C_RESET);
    link_wr(CTRL, C_ENABLE | C_MASTER);
    wait_us(1000);
    say("Lines at rest: SI %d, SD %d\n", !!(link_rd(CTRL) & S_SI), !!(link_rd(CTRL) & S_SD));
    memset(&rfu, 0, sizeof(rfu));
    for (int turn = 0; turn < 6; turn++) {
        how = turn % 3;
        rfu.no_ack = turn >= 3;
        e = rfu_login(&rfu, how);
        if (e) {
            say("%s: step %d of 10, got %08lx\n", how_name[how], rfu.login_step,
                (unsigned long)rfu.login_got[rfu.login_step < 10 ? rfu.login_step : 9]);
            /* It repeats our 494E inverted: 494F means that the core let go of SO too early. */
            if ((rfu.login_got[rfu.login_step] & 0xFFFF) == 0xB6B0)
                say(" It hears us, but not the last bit of\n a word. The core has to change.\n");
            continue;
        }
        say("%s: IT ANSWERS\n", how_name[how]);
        e = ask("Hello", RFU_HELLO, 0, 0, v, 2);
        if (e >= 0)
            break;
    }
    if (e < 0) {
        say("No wireless adapter that works.\n");
        return -1;
    }
    if (rfu.no_ack)
        say("Works only without ready signals.\n");
    if (ask("Version", RFU_VERSION, 0, 0, v, 2) >= 1)
        say("Adapter version %08lx\n", (unsigned long)v[0]);
    return 0;
}

typedef struct { uint32_t got, sum, max; } trip_t;

static void wireless(int host)
{
    static const uint32_t setup = 0x003C0000u;
    uint32_t v[32], t0, second, sent = 0, n = 0, me = 0, bad = 0;
    uint32_t game[6] = { GAME_ID | (uint32_t)('O' | 'F' << 8) << 16, 0, 0, 0, 'P' | 'O' << 8 | 'C' << 16, 0 };
    trip_t trip[4];
    int e, players = 0;

    say("\n%s\n", host ? "Wireless, first Pocket (host)" : "Wireless, joining");
    if (find_adapter())
        return;
    if (ask("Setup", RFU_SETUP, &setup, 1, v, 1) < 0)
        return;
    if (host) {
        if (ask("Game", RFU_BROADCAST, game, 6, v, 1) < 0 || ask("Host", RFU_HOST, 0, 0, v, 1) < 0)
            return;
        say("Waiting for others. B: stop\n");
        wait_us(20000);
    } else {
        uint32_t id = 0;

        say("Looking for the host. B: stop\n");
        while (!id) {
            if (ask("Search", RFU_READ_START, 0, 0, v, 1) < 0)
                return;
            for (int i = 0; i < 20 && !id; i++) {
                for (int k = 0; k < 10; k++) {
                    wait_us(10000);
                    if (pad() & B)
                        return;
                }
                if ((e = ask("Search", RFU_READ_POLL, 0, 0, v, 32)) < 0)
                    return;
                for (int k = 0; k + 7 <= e; k += 7)
                    if ((v[k + 1] & 0x7FFF) == GAME_ID && (v[k] >> 16 & 0xFF) < 4)
                        id = v[k] & 0xFFFF;
            }
            if (ask("Search", RFU_READ_END, 0, 0, v, 32) < 0)
                return;
        }
        say("Found host %04lx\n", (unsigned long)id);
        if (ask("Connect", RFU_CONNECT, &id, 1, v, 1) < 0)
            return;
        t0 = time_us();
        do {
            wait_us(50000);
            if (ask("Connect", RFU_IS_CONNECTED, 0, 0, v, 1) < 0)
                return;
        } while (v[0] == 0x01000000u && time_us() - t0 < 10000000u);
        if (v[0] >> 16 > 3 || ask("Connect", RFU_FINISH, 0, 0, v, 1) < 1 || v[0] >> 16 > 3) {
            say("Not connected, %08lx\n", (unsigned long)v[0]);
            return;
        }
        me = v[0] >> 16;
        say("CONNECTED as player %lu\n", (unsigned long)me + 2);
    }

    memset(trip, 0, sizeof(trip));
    second = t0 = time_us();
    while (!(pad() & B)) {
        uint32_t now = time_us();

        if (host && now - t0 >= 10000) {
            uint32_t d[3] = { 8, n + 1, now };

            t0 = now;
            if (players) {
                n++;
                if (ask("Send", RFU_SEND, d, 3, v, 1) < 0)
                    return;
                sent++;
            }
        }
        if (players || !host) {
            if ((e = ask("Receive", RFU_RECV, 0, 0, v, 32)) < 0)
                return;
            now = time_us();
            if (host && e > 0) {
                int at = 1;

                for (int c = 0; c < 4; c++) {
                    int bytes = (int)(v[0] >> (8 + 5 * c) & 31);

                    if (bytes == 8 && at + 2 <= e) {
                        uint32_t t = now - v[at + 1];

                        if (t < 1000000u && v[at] <= n) {
                            trip[c].got++;
                            trip[c].sum += t;
                            if (t > trip[c].max) trip[c].max = t;
                        } else
                            bad++;
                        at += 2;
                    } else if (bytes)
                        bad++;
                }
            } else if (e >= 3) {        /* a client says it back */
                uint32_t d[3] = { 8u << (8 + 5 * me), v[1], v[2] };

                if ((v[0] & 127) != 8)
                    bad++;
                trip[0].got++;
                if (ask("Send", RFU_SEND, d, 3, v, 1) < 0)
                    return;
            }
        }
        if (now - second < 1000000u)
            continue;
        second = now;
        if (host) {
            if ((e = ask("Poll", RFU_POLL, 0, 0, v, 32)) < 0)
                return;
            if (e > players)
                say("CONNECTED: %d other%s\n", e, e > 1 ? "s" : "");
            players = e;
            if (!sent)
                continue;
            for (int c = 0; c < 4; c++)
                if (trip[c].got)
                    say("Pl. %d: %lu of %lu back, %lu.%lu ms, max %lu\n", c + 2, (unsigned long)trip[c].got,
                        (unsigned long)sent, (unsigned long)(trip[c].sum / trip[c].got / 1000),
                        (unsigned long)(trip[c].sum / trip[c].got / 100 % 10), (unsigned long)trip[c].max / 1000);
        } else
            say("%lu packets/s from the host\n", (unsigned long)trip[0].got);
        if (bad)
            say(" %lu bad\n", (unsigned long)bad);
        memset(trip, 0, sizeof(trip));
        sent = 0;
    }
    ask("Bye", RFU_BYE, 0, 0, v, 1);
}

/* ---- The OS's network ---- */

#ifndef HOST_TEST
#define PORT 5029
static void network(void)
{
    static const char *const st[] = { "nobody there", "off", "joining", "on" };
    struct { uint32_t ip, seen, got, sum, max; } peer[8];
    struct { uint32_t kind, n, time; } m;
    of_wifi_info_t w;
    int s = -1, was = -9, len;
    uint32_t t0 = 0, second = time_us(), sent = 0, ip;
    uint16_t port;

    memset(peer, 0, sizeof(peer));
    say("Network test. Plug in the cable and\nstart this on every Pocket.\n\n");
    for (;;) {
        uint32_t now = time_us();

        if (s < 0) {
            int state = of_wifi(1, &w);
            if (state != was) {
                say("Network: %s\n", state < 0 ? "this OS has none" : st[state]);
                was = state;
            }
            if (state == OF_WIFI_ON && (s = of_udp_open(PORT)) >= 0)
                say("I am %lu.%lu.%lu.%lu\n", (unsigned long)(w.ip >> 24), (unsigned long)(w.ip >> 16 & 255),
                    (unsigned long)(w.ip >> 8 & 255), (unsigned long)(w.ip & 255));
            usleep(20000);
            continue;
        }
        if (now - t0 >= 28000) {        /* as Quake does, 36 a second */
            t0 = now;
            m.kind = 1; m.n = ++sent; m.time = now;
            of_udp_send(s, 0xFFFFFFFFu, PORT, &m, sizeof(m));
        }
        while ((len = of_udp_recv(s, &ip, &port, &m, sizeof(m))) > 0) {
            if (len != sizeof(m) || ip == w.ip)
                continue;
            if (m.kind == 1) {
                m.kind = 2;
                of_udp_send(s, ip, port, &m, sizeof(m));
            } else if (m.kind == 2) {
                uint32_t t = time_us() - m.time;
                int i = 0;

                while (i < 7 && peer[i].ip && peer[i].ip != ip) i++;
                if (!peer[i].ip) {
                    peer[i].ip = ip;
                    say("FOUND %lu.%lu.%lu.%lu\n", (unsigned long)(ip >> 24), (unsigned long)(ip >> 16 & 255),
                        (unsigned long)(ip >> 8 & 255), (unsigned long)(ip & 255));
                }
                peer[i].got++;
                peer[i].sum += t;
                if (t > peer[i].max) peer[i].max = t;
            }
        }
        if (now - second >= 2000000u) {
            second = now;
            for (int i = 0; i < 8 && peer[i].ip; i++) {
                uint32_t g = peer[i].got;
                say("..%lu.%lu: %lu of %lu back, %lu.%lu ms, max %lu\n", (unsigned long)(peer[i].ip >> 8 & 255),
                    (unsigned long)(peer[i].ip & 255), (unsigned long)g, (unsigned long)sent,
                    (unsigned long)(g ? peer[i].sum / g / 1000 : 0), (unsigned long)(g ? peer[i].sum / g / 100 % 10 : 0),
                    (unsigned long)peer[i].max / 1000);
                peer[i].got = peer[i].sum = peer[i].max = 0;
            }
            sent = 0;
        }
    }
}
#endif

/* ---- */

static void menu(void)
{
    say("\nA: check the cable (press it on one\n   Pocket, the other one just waits)\n");
    say("X: wireless adapter, first Pocket\nY: wireless adapter, the others\n\n");
    ear_clear();
    ear_arm();
}

int main(int argc, char **argv)
{
    uint32_t answered = 0, spoke = 0;
    int key;

#ifndef HOST_TEST
    if (argc > 1 && !strcmp(argv[1], "net"))
        network();
#else
    (void)argc; (void)argv;
#endif
    say("Link port test\n");
    if (!(link_rd(CTRL) & S_CABLE)) {
        say("This core cannot use a cable (%08lx).\n", (unsigned long)link_rd(CTRL));
        for (;;) wait_us(100000);
    }
    menu();
    for (;;) {
        key = pad();
        listen();
        if (key & A) {
            say("Speaking...\n");
            speak();
            spoke = 1;
            ear_clear();
            ear_arm();
            answered = time_us();
            say("Done. The other one answers now.\n");
        }
        if (key & (X | Y)) {
            wireless(key & X);
            spoke = 0;
            menu();
        }
        /* Something came and it is over. */
        if ((ear.edges > 4 || ear.words) && time_us() - ear.last_us > 300000u) {
            ear_report();
            if (!spoke) {
                say("Answering...\n");
                speak();
            }
            say("Done. Take a photo of both screens.\n");
            spoke = 0;
            ear_clear();
            ear_arm();
        }
        if (spoke && time_us() - answered > 5000000u) {
            say("Nothing came back. Press A on the\nother Pocket too.\n");
            spoke = 0;
        }
    }
}
