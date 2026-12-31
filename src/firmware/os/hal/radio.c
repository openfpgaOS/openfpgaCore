//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * openfpgaOS wireless, see radio.h.
 *
 * THE ADAPTER is described by the gba-link-connection project (wireless_adapter.md).
 * SD high resets it, ten words log in at 256 kHz, then it takes commands at
 * 2 MHz: 0x9966 << 16 | words << 8 | command, the words, and as many words back.
 * After each word both sides signal that they are ready; the core does that.
 *
 * WHO HOSTS.  A Pocket looks for a host for a while.  If there is none it hosts,
 * and if nobody comes it looks again.  The times are random, so two meet soon.
 *
 * THE AIR.  Up to 87 bytes from the host go to all, and each of the others can
 * put 16 bytes ready, which travel when the host sends.  So the host sends, all
 * the time, and what one client has to say to another goes through the host.
 * Packets can be lost, so every link between the host and a client numbers its
 * pieces, up to WINDOW of them under way, and starts over from the first one that
 * was not confirmed.
 *
 * CHANGING PLACES.  The host has far more room than a client, and a game's server
 * says far more than its players.  A client that cannot get rid of its data asks
 * the host for its place.  If the host has little to say itself, it tells
 * everybody, and they meet again half a second later around the new host.  The
 * addresses stay.
 *
 * PULLED OUT.  An adapter without power forgets everything.  A Pocket logs in
 * again until it is back, with the same address and a new number of its visit, so
 * the host knows that it starts over.  If all have to meet again they may end up
 * around two hosts.  So a client that knows of more players leaves up to three
 * times and looks for the others.  At the very beginning it does so once.
 *
 * FRAMES of the host: a word MAGIC << 24 | version << 20 | next host << 17 | words << 12 |
 *   LIST | next piece expected from clients 0 to 2, 3 bits each; with LIST the
 *   four members; pieces, a word to << 30 | from << 28 | number << 25 |
 *   words << 20 and the words; a check word.
 * Of a client: next piece expected << 29 | number << 26 | to << 24 |
 *   words << 22 | PLACE | JOIN | version << 16 | a check of 16 bits; up to 3 words.
 */

#include "radio.h"
#include "lan.h"

#ifdef HOST_TEST
#include "host_test.h"
#else
#include "regs.h"
#include "timer.h"
#include "chislink.h"
#include "../kernel/irq.h"
extern void of_os_timer_hold(void);
static inline uint32_t link_clock(void) { return SYS_CYCLE_LO; }
static inline void link_give(uint32_t word) { LINK_TX_DATA = word; }
static inline void link_ctrl(uint32_t bits) { LINK_CTRL = bits; }
static inline uint32_t irq_off(void)
{
    uint32_t was;
    __asm__ volatile("csrrci %0, mstatus, 0x8" : "=r"(was) :: "memory");
    return was & 0x8u;
}
static inline void irq_restore(uint32_t was)
{
    if (was)
        __asm__ volatile("csrrsi zero, mstatus, 0x8" ::: "memory");
}
#endif

/* link_gba.v */
#define C_ENABLE  0x001u
#define C_RESET   0x002u
#define C_MASTER  0x004u
#define C_FAST    0x0C0u                /* 2 MHz, else 256 kHz */
#define C_SO_LOW  0x100u                /* between words */
#define C_SD_HIGH 0x200u
#define C_KEEP    0x400u                /* the last bit stays on SO for a while */
#define C_READY   0x800u                /* the ready signals after a word */
#define S_CAN     0x1300u               /* link_gba.v with CABLE=2 */
#define SLOW      (C_ENABLE | C_MASTER | C_KEEP)
#define COMMANDS  (SLOW | C_FAST | C_SO_LOW | C_READY)
#define NOTHING   0x80000000u           /* what is sent to hear an answer */

enum {
    HELLO = 0x10, NAME = 0x16, SETUP = 0x17, HOST = 0x19, CLIENTS = 0x1a,
    SCAN = 0x1c, SCAN_LOOK = 0x1d, SCAN_END = 0x1e, CONNECT = 0x1f, CONNECTED = 0x20, CONNECT_END = 0x21,
    SEND = 0x24, RECEIVE = 0x26, DROP = 0x30,
};
#define SETUP_CLIENT 0x003C0300u        /* three tries for a packet */
#define SETUP_HOST   0x003D0300u        /* the same, four players */

/* What the hosts of this OS are called: number, "OF" "openfpgaOS", version */
static const uint32_t name[6] = { 0x464F4F46u, 0x6E65706Fu, 0x67706620u, 0x00534F61u, 0x00000001u, 0 };

#define MAGIC    0xD5u
#define LIST     0x200u
#define JOIN     0x100000u
#define PLACE    0x200000u              /* lets me be the host */
#define WINDOW   4u
#define PIECE    18u                    /* words in a piece of the host */
#define HOST_MAX 21u                    /* words in a frame: 84 bytes */
#define CLIENTS_MAX 3
#define RELAY    32u                    /* words per client that wait for being passed on */

/* Microseconds */
#define RESET_US   52000u               /* at least 50 ms */
#define LOGIN_US   1500u                /* between the words of the login */
#define STUCK_US   30000u               /* a command that never ends */
#define ALONE_US   2000000u             /* and up to as much again: a host without clients */
#define SCAN_US    500000u              /* and up to twice as much */
#define JOIN_US    1500000u
#define LIST_US    500000u
#define CLIENTS_US 200000u
#define PACE_MIN   2000u                /* between the frames of a busy host, as the clients can follow */
#define PACE_MAX   16000u
#define CALM_US    12000u               /* between the frames of a host with nothing to say */
#define NEAR_US    200000u              /* nobody waits for a client that was silent for longer */
#define BUSY_US    300000u
#define LOST_US    1500000u             /* client: no host */
#define DROP_US    3000000u             /* host: a client that says nothing */
#define LOAD_US    1000000u             /* the load is looked at so often */
#define LOAD_FULL  700u                 /* of the about 1000 ticks in it the client could not keep up */
#define LOAD_HOST  700u                 /* words a second that a client could say as well */
#define STAY_US    10000000u            /* before a host gives its place away */
#define FAREWELLS  12                   /* frames that say it */
#define WAIT_US    4000000u             /* for the new host, before anybody else is one */
#define LOOK_US    3000000u             /* and up to as much again: a client that misses others */
#define FIRST_US   1000000u             /* the same when the game has just begun */
#define LOOKS      3
#define FEWER_US   30000000u            /* then it is no longer expected that they come back */
#define TRIES      3                    /* logins, until there is no adapter */
#define STALL      4                    /* frames without a confirmation: start over */

static volatile uint8_t phase;
enum { OFF, ABSENT, RESET, LOGIN, STARTING, SCANNING, JOINING, CLIENT, HOSTING };

static volatile uint32_t now;           /* of the last tick or word */
static uint32_t rnd;
static radio_info_t count;
static uint32_t phase_at, phase_us, next_at;
static uint8_t tries, known;            /* known: an adapter did answer */

/* The command that is under way */
static uint8_t op, stage, cmd_n, cmd_i, ans_n, ans_i, refused;
enum { NONE, SENDING, ASKING, HEARING };
static uint32_t cmd[1 + 22], ans[72], word_at;

/* Login */
static uint8_t login_i;
static uint16_t its;

/* Members */
static uint32_t roster[LAN_SLOTS];      /* address << 16 | number of the visit, 0: free.  0 is the host */
static uint8_t version;
static int8_t me;
static uint16_t visit;                  /* 12 bits for this Pocket, 4 that count */
static uint8_t players;                 /* so many there were */
static uint8_t were;                    /* that is known */
static uint8_t looks;                   /* so often it may still look for them */
static uint32_t fewer_at, look_us;
static uint8_t number;                  /* of this client at the host */
static uint32_t host_id, old_host;      /* old_host: it gave its place away */

typedef struct { uint8_t n, to, from; uint32_t w[PIECE]; } piece_t;
static struct {
    piece_t out[WINDOW];                /* by number % WINDOW */
    uint8_t base, next, end;            /* first unconfirmed, next to send, next free number, mod 256 */
    uint8_t expect;                     /* from the other side */
    uint8_t stall;
    uint32_t heard_at;
    uint32_t relay[RELAY];              /* host: from other clients, a word from << 8 | words before each piece */
    uint8_t r_head, r_tail;
} link[CLIENTS_MAX];                    /* the host has one per client, a client the first one */

static uint32_t pace = 4000, list_at, clients_at, sent_at, traffic_at;
static uint32_t load_at, load, load_was, host_at;
static uint8_t plan, next_host, farewells, ask;
enum { ANY, BE_HOST, FOLLOW };         /* plan: after a restart */
static uint8_t list_now, answered, turn, waiting;

static uint32_t random_word(void)
{
    rnd = (rnd ^ link_clock()) * 0x9E3779B1u;
    rnd ^= rnd >> 15;
    return rnd;
}

static uint32_t check(const uint32_t *w, uint32_t n)
{
    uint32_t h = 0x4F465241u;

    while (n--) {
        h = (h ^ *w++) * 0x9E3779B1u;
        h ^= h >> 15;
    }
    return h;
}

/* --------------------------------------------------------------- the members */

static void link_reset(int c)
{
    uint32_t t = link[c].heard_at;

    __builtin_memset(&link[c], 0, sizeof(link[c]));
    link[c].heard_at = t;
}

static uint32_t my_entry(void)
{
    return lan_ip() << 16 | visit;
}

static void members_clear(void)
{
    for (int i = 0; i < LAN_SLOTS; i++) {
        roster[i] = 0;
        lan_slot(i, 0);
    }
    for (int c = 0; c < CLIENTS_MAX; c++)
        link_reset(c);
    me = -1;
}

static int member_count(void)
{
    int n = 0;

    for (int i = 0; i < LAN_SLOTS; i++)
        n += roster[i] != 0;
    return n;
}

static void member(int slot, uint32_t entry)
{
    roster[slot] = entry;
    lan_slot(slot, entry ? LAN_NET | entry >> 16 : 0);
}

/* A client gets the list. */
static void members_set(const uint32_t *list, uint32_t v)
{
    int was = me;

    me = list[number + 1] == my_entry() ? (int8_t)(number + 1) : -1;
    for (int i = 0; i < LAN_SLOTS; i++) {
        if (i != number + 1 && list[i] >> 16 == (lan_ip() & 0xffffu) && !lan_ip_in_use())
            lan_new_ip(random_word());  /* somebody else has this address */
        if (me != was)
            roster[i] = 0;
    }
    if (me != was)
        link_reset(0);
    for (int i = 0; i < LAN_SLOTS; i++)
        if (me >= 0 && list[i] != roster[i]) {
            member(i, list[i]);
            if (i == me)
                lan_slot(i, 0);
        }
    version = (uint8_t)(v & 15);
}

/* ---------------------------------------------------------------- the pieces */

/* A new piece for this link, of at most max words, if there is something to say. */
static int cut(int c, uint32_t max)
{
    piece_t *p;

    if ((uint8_t)(link[c].end - link[c].base) >= WINDOW || !max)
        return 0;
    p = &link[c].out[link[c].end % WINDOW];
    p->n = 0;
    if (phase == CLIENT) {
        for (int k = 0; k < LAN_SLOTS && !p->n; k++) {
            int i = (turn + k) & 3;

            if (i != me && roster[i] && (p->n = (uint8_t)lan_pull(i, p->w, max))) {
                p->to = (uint8_t)i;
                /* Stay until the packet is over?  No: pieces of streams to different
                 * members may mix, each has its own order. */
                turn = (uint8_t)(i + 1);
            }
        }
        p->from = (uint8_t)me;
    } else {
        p->to = (uint8_t)(c + 1);
        if (link[c].r_head != link[c].r_tail) {
            uint32_t h = link[c].relay[link[c].r_tail % RELAY];

            if ((h & 0xffu) > max)
                return 0;
            link[c].r_tail++;
            p->from = (uint8_t)(h >> 8);
            for (p->n = 0; p->n < (h & 0xffu); p->n++)
                p->w[p->n] = link[c].relay[link[c].r_tail++ % RELAY];
        } else {
            p->from = 0;
            p->n = (uint8_t)lan_pull(c + 1, p->w, max);
            load += p->n;
        }
    }
    if (!p->n)
        return 0;
    link[c].end++;
    traffic_at = now;
    return 1;
}

/* The next piece to send that has room, or 0. */
static piece_t *piece(int c, uint32_t max, uint32_t *num)
{
    piece_t *p;

    if (link[c].next == link[c].end && !cut(c, max))
        return 0;
    p = &link[c].out[link[c].next % WINDOW];
    if (p->n > max)
        return 0;
    *num = link[c].next++ & 7u;
    return p;
}

/* Before a frame: what was not confirmed for so long is said again. */
static void again(int c)
{
    if (link[c].base == link[c].next) {
        link[c].stall = 0;
    } else if (++link[c].stall > STALL) {
        count.repeats += (uint8_t)(link[c].next - link[c].base);
        link[c].next = link[c].base;
        link[c].stall = 0;
    }
}

static void confirmed(int c, uint32_t expects)
{
    uint8_t n = (uint8_t)((expects - link[c].base) & 7u);

    if (n && n <= (uint8_t)(link[c].end - link[c].base)) {
        link[c].base = (uint8_t)(link[c].base + n);
        /* It may confirm what is about to be said again. */
        if ((uint8_t)(link[c].end - link[c].next) > (uint8_t)(link[c].end - link[c].base))
            link[c].next = link[c].base;
        link[c].stall = 0;
    }
}

/* ------------------------------------------------------------- the commands */

static void command(uint32_t what, uint32_t n)
{
    op = (uint8_t)what;
    cmd[0] = 0x99660000u | n << 8 | what;
    cmd_n = (uint8_t)(n + 1);
    cmd_i = 1;
    refused = 0;
    stage = SENDING;
    word_at = now;
    link_give(cmd[0]);
}

static void to_phase(uint32_t p, uint32_t us)
{
    phase = (uint8_t)p;
    phase_at = next_at = now;
    phase_us = us;
}

static void restart(void)
{
    members_clear();
    visit = (uint16_t)((visit & 0xfff0u) | ((visit + 1) & 15u));
    looks = were ? LOOKS : 1;
    stage = NONE;
    count.restarts++;
    link_ctrl(C_RESET);
    link_ctrl(SLOW | C_SD_HIGH);
    to_phase(RESET, RESET_US);
}

static void send_host(void)
{
    uint32_t n = 1, acks = 0, num;

    for (int c = 0; c < CLIENTS_MAX; c++)
        acks |= (link[c].expect & 7u) << (3 * c);
    if (list_now || now - list_at > LIST_US) {
        acks |= LIST;
        list_now = 0;
        list_at = now;
        for (int i = 0; i < LAN_SLOTS; i++)
            cmd[1 + ++n] = roster[i];
    }
    for (int c = 0; c < CLIENTS_MAX; c++)
        again(c);
    for (int k = 0, first = turn; k < CLIENTS_MAX; k++) {
        int c = (first + k) % CLIENTS_MAX;
        piece_t *p;

        /* n words are used, the check and the word before the piece as well */
        while (roster[c + 1] && n + 2 < HOST_MAX && (p = piece(c, HOST_MAX - 2 - n, &num))) {
            cmd[1 + ++n] = (uint32_t)p->to << 30 | (uint32_t)p->from << 28 | num << 25 | (uint32_t)p->n << 20;
            for (uint32_t i = 0; i < p->n; i++)
                cmd[1 + ++n] = p->w[i];
            turn = (uint8_t)((c + 1) % CLIENTS_MAX);
        }
    }
    /* cmd[1] is for the adapter: bytes.  The frame is cmd[2] and on. */
    cmd[2] = MAGIC << 24 | (uint32_t)version << 20 | (uint32_t)next_host << 17 | (n + 1) << 12 | acks;
    cmd[2 + n] = check(cmd + 2, n);
    cmd[1] = (n + 1) * 4;
    sent_at = now;
    answered = 0;
    count.frames_out++;
    command(SEND, n + 2);
}

static void send_client(void)
{
    uint32_t h = (uint32_t)(link[0].expect & 7u) << 29 | (uint32_t)version << 16 | (ask ? PLACE : 0), n = 0, num;
    piece_t *p;

    if (me < 0) {
        h |= JOIN | 1u << 22;
        cmd[3] = my_entry();
        n = 1;
    } else {
        again(0);
        p = piece(0, 3, &num);
        if (p) {
            h |= num << 26 | (uint32_t)p->to << 24 | (uint32_t)p->n << 22;
            for (; n < p->n; n++)
                cmd[3 + n] = p->w[n];
        }
    }
    cmd[2] = h;
    cmd[2] = h | (check(cmd + 2, n + 1) & 0xffffu);
    cmd[1] = (n + 1) * 4 << (8 + 5 * number);
    count.frames_out++;
    command(SEND, n + 2);
}

/* A client hears the host. */
static void from_host(const uint32_t *w, uint32_t n)
{
    uint32_t h = w[0], i = 1;

    if (n < 2 || h >> 24 != MAGIC || (h >> 12 & 31u) != n || check(w, n - 1) != w[n - 1]) {
        count.bad++;
        return;
    }
    count.frames_in++;
    link[0].heard_at = now;
    if (me > 0 && (h >> 17 & 7u)) {
        plan = (h >> 17 & 7u) == (uint32_t)me ? BE_HOST : FOLLOW;
        old_host = host_id;
        restart();
        return;
    }
    if (h & LIST) {
        if (n < 6)
            return;
        members_set(w + 1, h >> 20);
        i = 5;
    } else if (version != (h >> 20 & 15u) && me >= 0) {
        version = (uint8_t)((h >> 20) + 8) & 15;       /* not the right one: the host sends the list */
    }
    if (me < 0)
        return;
    confirmed(0, h >> (3 * number) & 7u);
    while (i < n - 1) {
        uint32_t s = w[i++], len = s >> 20 & 31u;

        if (len > n - 1 - i)
            return;
        if (s >> 30 == (uint32_t)me && (s >> 25 & 7u) == (link[0].expect & 7u)) {
            link[0].expect++;
            traffic_at = now;
            lan_push((int)(s >> 28 & 3u), w + i, len);
        }
        i += len;
    }
}

/* The host hears client c. */
static void from_client(int c, const uint32_t *w, uint32_t bytes)
{
    uint32_t h, n, to, copy[4];

    if (bytes < 4 || bytes > 16 || bytes & 3u)
        goto bad;
    h = w[0];
    n = h >> 22 & 3u;
    to = h >> 24 & 3u;
    if (bytes != 4 + 4 * n)
        goto bad;
    copy[0] = h & 0xffff0000u;
    for (uint32_t i = 1; i <= n; i++)
        copy[i] = w[i];
    if ((check(copy, n + 1) & 0xffffu) != (h & 0xffffu))
        goto bad;
    count.frames_in++;
    answered |= (uint8_t)(1u << c);
    link[c].heard_at = now;
    if (h & JOIN) {
        if (n == 1 && roster[c + 1] != copy[1]) {
            for (int i = 0; i < LAN_SLOTS; i++)
                if (i != c + 1 && roster[i] >> 16 == copy[1] >> 16) {
                    if (i && (roster[i] ^ copy[1]) < 16u) {     /* it was here before */
                        member(i, 0);
                        link_reset(i - 1);
                        continue;
                    }
                    list_now = 1;       /* it sees that the address is taken */
                    return;
                }
            link_reset(c);
            member(c + 1, copy[1]);
            version = (uint8_t)((version + 1) & 15);
        }
        list_now = 1;
        return;
    }
    if (!roster[c + 1]) {
        list_now = 1;
        return;
    }
    if (h & PLACE && !next_host && load_was < LOAD_HOST && now - host_at > STAY_US) {
        next_host = (uint8_t)(c + 1);
        farewells = FAREWELLS;
    }
    if ((h >> 16 & 15u) != version)
        list_now = 1;
    confirmed(c, h >> 29);
    if (!n || (h >> 26 & 7u) != (link[c].expect & 7u))
        return;
    if (!to) {
        lan_push(c + 1, copy + 1, n);
    } else if ((int)to != c + 1 && roster[to]) {
        uint32_t t = to - 1;

        if (RELAY - (uint8_t)(link[t].r_head - link[t].r_tail) < n + 1)
            return;                     /* it will say it again */
        link[t].relay[link[t].r_head++ % RELAY] = (uint32_t)(c + 1) << 8 | n;
        for (uint32_t i = 1; i <= n; i++)
            link[t].relay[link[t].r_head++ % RELAY] = copy[i];
    }
    link[c].expect++;
    traffic_at = now;
    return;
bad:
    count.bad++;
}

/* The answer to RECEIVE. */
static void received(void)
{
    if (phase == CLIENT) {
        if (ans_n > 1)
            from_host(ans + 1, ans_n - 1u);
        /* What is put ready now travels with the next frame of the host. */
        if (ans_n > 1 && phase == CLIENT)
            send_client();
        return;
    }
    if (ans_n > 1) {
        const uint8_t *at = (const uint8_t *)(ans + 1);
        uint32_t left = (ans_n - 1u) * 4;

        for (int c = 0; c < 4; c++) {
            uint32_t bytes = ans[0] >> (8 + 5 * c) & 31u, w[8];

            if (!bytes)
                continue;
            if (bytes > left) {
                count.bad++;
                break;
            }
            __builtin_memcpy(w, at, bytes);
            if (c < CLIENTS_MAX)
                from_client(c, w, bytes);
            at += bytes;
            left -= bytes;
        }
    }
}

static void be_host(uint32_t us)
{
    to_phase(HOSTING, us);
    waiting = 1;
    cmd[1] = SETUP_HOST;
    command(SETUP, 1);
}

/* A command is over, its answer is in ans. */
static void finished(void)
{
    if (refused)
        count.refused++;
    switch (op) {
    case HELLO:
        if (refused) {
            restart();
            break;
        }
        known = 1;
        tries = 0;
        cmd[1] = SETUP_CLIENT;
        command(SETUP, 1);
        break;
    case SETUP:
        if (phase == STARTING) {
            uint32_t p = plan;

            plan = ANY;
            host_id = 0;
            if (p != FOLLOW)
                old_host = 0x10000u;    /* none */
            if (p == BE_HOST) {
                host_at = now;
                be_host(WAIT_US);
                break;
            }
            to_phase(SCANNING, (p == FOLLOW ? WAIT_US : SCAN_US) + random_word() % (2 * SCAN_US));
            command(SCAN, 0);
        } else {
            for (int i = 0; i < 6; i++)
                cmd[1 + i] = name[i];
            command(NAME, 6);
        }
        break;
    case SCAN:
        next_at = now + 100000u;
        break;
    case SCAN_LOOK: {
        uint32_t best = 0;

        /* The one with the most players, so that all come together. */
        for (int i = 0; !refused && i + 7 <= ans_n; i += 7) {
            uint32_t players = 1 + (ans[i] >> 16 & 0xffu);

            if (__builtin_memcmp(ans + i + 1, name, sizeof(name)) || players > CLIENTS_MAX ||
                (ans[i] & 0xffffu) == old_host)
                continue;
            if (players > best || (players == best && (ans[i] & 0xffffu) < host_id)) {
                best = players;
                host_id = ans[i] & 0xffffu;
            }
        }
        next_at = now + 50000u;
        if (best || now - phase_at > phase_us)
            command(SCAN_END, 0);
        break;
    }
    case SCAN_END:
        if (host_id) {
            to_phase(JOINING, JOIN_US);
            cmd[1] = host_id;
            command(CONNECT, 1);
        } else {
            host_at = now - STAY_US;     /* nobody chose this one */
            be_host(ALONE_US + random_word() % ALONE_US);
        }
        break;
    case CONNECT:
        next_at = now + 20000u;
        break;
    case CONNECTED:
        if (refused || (ans[0] != 0x01000000u && ans[0] >> 16 >= CLIENTS_MAX))
            restart();
        else if (ans[0] == 0x01000000u)
            next_at = now + 20000u;
        else
            command(CONNECT_END, 0);
        break;
    case CONNECT_END:
        if (refused || ans[0] >> 16 >= CLIENTS_MAX) {
            restart();
            break;
        }
        number = (uint8_t)(ans[0] >> 16);
        members_clear();
        to_phase(CLIENT, 0);
        look_us = were ? LOOK_US + random_word() % LOOK_US : FIRST_US + random_word() % FIRST_US;
        link[0].heard_at = load_at = now;
        load = ask = 0;
        break;
    case NAME:
        command(HOST, 0);
        break;
    case HOST:
        members_clear();
        me = 0;
        roster[0] = my_entry();
        version = (uint8_t)(random_word() & 15);
        list_at = clients_at = sent_at = load_at = now;
        next_host = farewells = 0;
        load = 0;
        load_was = LOAD_HOST;           /* not known yet */
        waiting = 0;
        next_at = now + 2000u;          /* it needs a moment */
        break;
    case RECEIVE:
        if (!refused)
            received();
        break;
    default:
        break;
    }
}

/* Every word that the port has received.  Interrupt. */
#ifdef HOST_TEST
void radio_word(uint32_t w)
#else
static void radio_word(uint32_t w)
#endif
{
    now = word_at = of_timer_get_us();
    switch (stage) {
    case SENDING:
        if (cmd_i < cmd_n) {
            link_give(cmd[cmd_i++]);
        } else {
            stage = ASKING;
            link_give(NOTHING);
        }
        return;
    case ASKING:
        ans_n = (uint8_t)(w >> 8);
        ans_i = 0;
        if (w >> 16 != 0x9966u || ((w & 0xffu) != (op | 0x80u) && (w & 0xffu) != 0xEEu) || ans_n > 72) {
            stage = NONE;
            count.bad++;
            restart();
            return;
        }
        refused = (w & 0xffu) == 0xEEu;
        if (ans_n) {
            stage = HEARING;
            link_give(NOTHING);
            return;
        }
        break;
    case HEARING:
        ans[ans_i++] = w;
        if (ans_i < ans_n) {
            link_give(NOTHING);
            return;
        }
        break;
    default:
        if (phase == LOGIN)             /* the tick looks at it */
            ans[0] = w;
        return;
    }
    stage = NONE;
    finished();
}

/* ----------------------------------------------------------------- the time */

static void login_tick(void)
{
    static const uint16_t part[10] = { 0x494E, 0x494E, 0x494E, 0x544E, 0x544E, 0x4E45, 0x4E45, 0x4F44, 0x4F44, 0x8001 };

    if (now - next_at < LOGIN_US)
        return;
    next_at = now;
    if (login_i) {
        uint16_t own = login_i > 1 ? part[login_i - 2] : 0xFFFF;

        /* Its words are ours, and our last one inverted.  The first two are anything. */
        if (login_i > 2 && ans[0] != ((uint32_t)part[login_i - 1] << 16 | (uint16_t)~own)) {
            if (++tries >= (known ? 10 * TRIES : TRIES)) {
                link_ctrl(C_RESET);
                to_phase(ABSENT, 0);
            } else {
                restart();
            }
            return;
        }
        its = (uint16_t)(ans[0] >> 16);
    }
    if (login_i == 10) {
        to_phase(STARTING, 0);
        link_ctrl(C_RESET);
        link_ctrl(COMMANDS);
        command(HELLO, 0);
        return;
    }
    ans[0] = 0;
    link_give((uint32_t)(uint16_t)~its << 16 | part[login_i++]);
}

/* Are all there that were there? */
static int complete(void)
{
    int n = member_count();

    if (n >= players || now - fewer_at > FEWER_US) {
        players = (uint8_t)n;
        were = 1;
        looks = 0;
        fewer_at = now;
    }
    return n >= players;
}

/* A client: does it all get out? */
static void load_tick(void)
{
    int more = 0;

    for (int i = 0; me > 0 && i < LAN_SLOTS; i++)
        more |= i != me && roster[i] && lan_waiting(i);
    load += (uint32_t)more;
    if (now - load_at > LOAD_US) {
        ask = load > LOAD_FULL;
        load = 0;
        load_at = now;
    }
}

static void host_tick(void)
{
    uint8_t here = 0, near = 0;

    if (waiting)
        return;
    complete();
    if (now - load_at > LOAD_US) {
        load_at = now;
        load_was = load;
        load = 0;
    }
    for (int c = 0; c < CLIENTS_MAX; c++)
        if (roster[c + 1]) {
            here |= (uint8_t)(1u << c);
            if (now - link[c].heard_at < NEAR_US)
                near |= (uint8_t)(1u << c);
            if (now - link[c].heard_at > DROP_US) {
                member(c + 1, 0);
                link_reset(c);
                version = (uint8_t)((version + 1) & 15);
                list_now = 1;
                cmd[1] = 1u << c;
                command(DROP, 1);
                return;
            }
        }
    if (here) {
        phase_at = now;
    } else if (now - phase_at > phase_us) {
        restart();                      /* nobody came: look for others */
        return;
    }
    if (now - clients_at > CLIENTS_US) {        /* lets new ones in */
        clients_at = now;
        command(CLIENTS, 0);
        return;
    }
    {
        int busy = list_now || now - traffic_at < BUSY_US;

        for (int c = 0; !busy && c < CLIENTS_MAX; c++)
            busy = lan_waiting(c + 1);
        busy = busy && here;
        if (now - sent_at >= (busy ? pace : CALM_US)) {
            /* Who has read the frame before the last one had an answer ready
             * for the last one.  If one is missing, it was too fast, or lost. */
            if (busy) {
                pace = (answered & near) == near ? pace - pace / 32 : pace + pace / 4;
                pace = pace < PACE_MIN ? PACE_MIN : pace > PACE_MAX ? PACE_MAX : pace;
            }
            if (next_host && !farewells--) {
                plan = FOLLOW;
                restart();
                return;
            }
            send_host();
            return;
        }
    }
    command(RECEIVE, 0);
}

void radio_tick(void)
{
    uint32_t irq;

    if (phase <= ABSENT)
        return;
    irq = irq_off();
    now = of_timer_get_us();
    if (phase == CLIENT)
        load_tick();
    if (stage != NONE) {
        if (now - word_at > STUCK_US) {
            if (++tries >= (known ? 10 * TRIES : TRIES)) {
                link_ctrl(C_RESET);
                stage = NONE;
                to_phase(ABSENT, 0);
            } else {
                restart();
            }
        }
    } else switch (phase) {
    case RESET:
        if (now - phase_at > phase_us) {
            link_ctrl(C_RESET);
            link_ctrl(SLOW);
            to_phase(LOGIN, 0);
            login_i = 0;
            its = 0x8000;
        }
        break;
    case LOGIN:
        login_tick();
        break;
    case SCANNING:
        if ((int32_t)(now - next_at) >= 0)
            command(SCAN_LOOK, 0);
        break;
    case JOINING:
        if (now - phase_at > phase_us)
            restart();
        else if ((int32_t)(now - next_at) >= 0)
            command(CONNECTED, 0);
        break;
    case CLIENT:
        if (now - link[0].heard_at > LOST_US) {
            restart();
        } else if (me >= 0 && !complete() && looks && now - phase_at > look_us) {
            uint8_t left = looks - 1;

            restart();
            looks = left;
        } else {
            command(RECEIVE, 0);
        }
        break;
    case HOSTING:
        if ((int32_t)(now - next_at) >= 0)
            host_tick();
        break;
    default:
        break;
    }
    irq_restore(irq);
}

int radio_possible(void)
{
    return (LINK_STATUS & S_CAN) == S_CAN;
}

void radio_start(void)
{
    uint32_t irq;

    if (phase > ABSENT || !radio_possible())
        return;
    irq = irq_off();
    now = of_timer_get_us();
    rnd ^= now;
    {
        uint32_t ip = lan_ip();

        lan_reset(random_word());
        if (ip != lan_ip() || !visit) {         /* not the same network */
            visit = (uint16_t)(random_word() | 16u);
            players = LAN_SLOTS;                /* there may be so many: look once */
            were = 0;
        }
        fewer_at = now;
    }
    __builtin_memset(&count, 0, sizeof(count));
    known = tries = waiting = 0;
    chislink_vector_lend(radio_word);
    restart();
    count.restarts = 0;
    of_os_timer_hold();
    irq_restore(irq);
}

void radio_stop(void)
{
    uint32_t irq = irq_off();

    if (phase != OFF) {
        phase = OFF;
        stage = NONE;
        chislink_vector_lend(0);
        link_ctrl(C_RESET);
        lan_reset(random_word());
    }
    irq_restore(irq);
}

int radio_state(void)
{
    if (phase <= ABSENT)
        return RADIO_NOTHING;
    if (me >= 0 && member_count() > 1)
        return RADIO_ON;
    return known ? RADIO_ALONE : RADIO_LOOKING;
}

void radio_info(radio_info_t *out)
{
    uint32_t irq = irq_off();

    *out = count;
    out->phase = phase;
    out->me = (uint8_t)me;
    out->members = (uint8_t)member_count();
    irq_restore(irq);
}
