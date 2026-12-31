//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * openfpgaOS link cable, see cable.h.
 *
 * THE WIRES.  A GBA cable joins SD and SCK of all Pockets.  SO goes to SI of the
 * next Pocket, away from the small plug, and SI of the first one is ground.
 * Data goes over SD, one speaker at a time.  A Game Boy cable crosses SI and SO
 * instead, for two Pockets, and has no SD.  Whoever speaks does so on SO as
 * well, so only the side that listens has to know the kind of cable.
 *
 * READY.  SO is low while a Pocket waits for a word (link_gba.v).  Only the next
 * Pocket sees that, on SI.  So the last one makes the clock: it never clocks a
 * word before the one in front of it can take it.  With more than two the
 * others are not seen, and it leaves a gap as well.
 *
 * WHO IS LAST.  While nothing is connected, each Pocket sends pulses on SO.
 * Their length is its place: 1 for the one that hears nothing, else one more
 * than what it hears.  With crossed wires the numbers grow without end, that is
 * how such a cable is recognised.  Nobody drives SCK before it heard pulses, so
 * two Pockets rarely, and a ChisLink never, get a second clock against theirs.
 *
 * FRAMES.  One header word, up to 32 words, one check word:
 *   31:24 MAGIC   23:22 from   21:20 to   19:18 who answers   17:16 kind
 *   15:10 words   9 sequence   8 more to say   7:4 last sequence heard from 0-3
 *   3:0 version of the member list
 * The master (member 0) sends one, and the member it names answers with one.
 * Everybody hears everything, so members talk to each other directly.  Each
 * pair and direction repeats a frame until the sequence bit comes back.
 */

#include "cable.h"
#include "lan.h"

#ifdef HOST_TEST
#include "host_test.h"
#else
#include "regs.h"
#include "timer.h"
#include "chislink.h"
#include "../kernel/irq.h"
static inline uint32_t link_clock(void) { return SYS_CYCLE_LO; }
#define LINK_CLOCKS(us) ((us) * (CPU_FREQ_HZ / 1000000u))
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
#define C_ENABLE  0x01u
#define C_RESET   0x02u
#define C_MASTER  0x04u
#define C_SD      0x08u                 /* listen on SD, else on SI */
#define C_SPEAK   0x10u                 /* and drive it */
#define C_CHAIN   0x20u                 /* newer cores: SO is low only if SI is, too */
#define C_SPEED   6                     /* newer cores: 256, 512, 1024 or 2048 kHz */
#define S_IDLE    0x10u
#define S_READY   0x20u
#define S_GBA     0x100u
#define S_CABLE   0x200u
#define S_SI      0x400u
#define S_CHAIN   0x1000u               /* it knows C_CHAIN and C_SPEED */
#define S_BITS(s) ((s) >> 16 & 0x3fu)

#define MAGIC     0xC5u
#define DATA_MAX  32
enum { DATA, BEACON, JOIN, ANEW };

/* Microseconds */
#define PULSE_US  6000u                 /* times the place */
#define CROSSED   5                     /* the place, with crossed wires */
#define QUIET_US  30000u                /* no pulses while there is a clock */
#define GONE_US   200000u               /* no more pulses */
#define CLAIM_US  150000u
#define PLACE_US  400000u               /* and so much more for each place before the fourth */
#define NEW_US    3000000u              /* the master may not be the last one yet, see ANEW */
#define TRY_US    400000u               /* without an error: a faster clock */
#define FASTEST   2
#define LOST_US   1000000u              /* slave: no master; master: nobody at all */
#define DROP_US   3000000u              /* a member that says nothing: loading may take a while */
#define STUCK_US  5000u                 /* a word or answer that never ends */
#define AGAIN_US  20000u                /* repeat even if the other one said nothing since */
#define BUSY_US   300000u
#define POLL_US   2000u                 /* ask for news, while there is traffic */
#define CALM_US   8000u                 /* and else */
#define SPIN_US   12u                   /* wait in the interrupt for the ready line */
#define GAP_US    20u                   /* more than two: for those that are not seen */

static volatile uint8_t role;
enum { OFF, SEEK, SLAVE, MASTER };

/* All times are those of the last tick, which costs nothing in an interrupt. */
static volatile uint32_t now;
static uint32_t rnd;
static cable_info_t count;

/* Seeking */
static uint8_t level, upstream, code_last, si_last, crossed, so_low;
static uint32_t si_rise, up_at, stable_at, phase_at, claim_us;
static uint32_t foreign;                /* words since the last good frame */

/* Words */
static uint32_t word_clock;             /* link_clock of the last one */
static uint32_t word_at;                /* the same as a time */
static uint32_t tx[DATA_MAX + 2], rx[DATA_MAX + 2];
static uint8_t tx_n, tx_i, rx_n, speaking;
static uint32_t stuck_bits;
static uint32_t before_from;
static uint8_t before_low;
static uint32_t before_at;              /* slave: when the Pocket in front did not look like the master */

/* Members */
static uint32_t roster[LAN_SLOTS];      /* address << 16 | number of the visit, 0: free */
static uint8_t version;
static int8_t me;                       /* -1: not a member yet */
static uint16_t visit;
static uint32_t heard_at;               /* slave: the master */
static struct {
    uint32_t w[DATA_MAX];
    uint8_t n, busy, seq, answered;     /* answered: it spoke after we sent this */
    uint8_t in_seq;                     /* last heard from it */
    uint8_t more, want;
    uint32_t sent_at, heard_at, polled_at;
} peer[LAN_SLOTS];
static uint8_t turn, anew;

/* Master */
static uint8_t speed, fastest, tries_bad;
static uint32_t speed_at, joined_at;
static uint8_t m_idle, pending, asked, beacon_now, beacon_turn;
static uint32_t pending_word, pending_at, next_at, beacon_at, traffic_at;

static uint8_t chain;                   /* the core has it */

/* Two seekers with crossed wires would wait for each other: only a slave passes it on. */
#define EAR (crossed ? 0u : chain && role == SLAVE ? C_SD | C_CHAIN : C_SD)
#define CLOCK (C_ENABLE | C_MASTER | (uint32_t)speed << C_SPEED)

static uint32_t random_word(void)
{
    rnd = (rnd ^ link_clock()) * 0x9E3779B1u;
    rnd ^= rnd >> 15;
    return rnd;
}

static uint32_t check(const uint32_t *w, uint32_t n)
{
    uint32_t h = 0x4F464C4Bu;

    while (n--) {
        h = (h ^ *w++) * 0x9E3779B1u;
        h ^= h >> 15;
    }
    return h;
}

/* --------------------------------------------------------------- the members */

static void peer_reset(int i)
{
    uint32_t t = peer[i].heard_at;

    __builtin_memset(&peer[i], 0, sizeof(peer[i]));
    peer[i].in_seq = 1;                 /* the first one has 0 */
    peer[i].heard_at = t;
}

static uint32_t ip_of(uint32_t entry)
{
    return entry ? LAN_NET | entry >> 16 : 0;
}

static uint32_t my_entry(void)
{
    return lan_ip() << 16 | visit;
}

static void members_clear(void)
{
    for (int i = 0; i < LAN_SLOTS; i++) {
        roster[i] = 0;
        peer_reset(i);
        lan_slot(i, 0);
    }
    me = -1;
}

/* The list from the master. */
static void members_set(const uint32_t *list, uint32_t v)
{
    int i, was = me;

    me = -1;
    for (i = 0; i < LAN_SLOTS; i++)
        if (list[i] == my_entry())
            me = (int8_t)i;
    for (i = 0; i < LAN_SLOTS; i++) {
        if (me < 0 && (list[i] >> 16) == (lan_ip() & 0xffffu) && !lan_ip_in_use() &&
            (list[i] & 0xffffu) != (uint32_t)(visit - 1)) {
            lan_new_ip(random_word());  /* somebody else has this address */
        }
        if (me != was || list[i] != roster[i]) {
            peer_reset(i);
            lan_slot(i, me >= 0 && i != me ? ip_of(list[i]) : 0);
        }
        roster[i] = list[i];
    }
    version = (uint8_t)(v & 15);
}

static int member_count(void)
{
    int n = 0;

    for (int i = 0; i < LAN_SLOTS; i++)
        n += roster[i] != 0;
    return n;
}

/* ---------------------------------------------------------------- the frames */

static void frame(uint32_t kind, uint32_t to, uint32_t answers, const uint32_t *w, uint32_t n,
                  uint32_t seq, uint32_t more)
{
    uint32_t acks = 0;

    for (int i = 0; i < LAN_SLOTS; i++)
        acks |= (uint32_t)peer[i].in_seq << i;
    tx[0] = MAGIC << 24 | (uint32_t)(me & 3) << 22 | to << 20 | answers << 18 | kind << 16 |
            n << 10 | seq << 9 | more << 8 | acks << 4 | version;
    for (uint32_t i = 0; i < n; i++)
        tx[1 + i] = w[i];
    tx[1 + n] = check(tx, 1 + n);
    tx_n = (uint8_t)(n + 2);
    tx_i = 0;
    count.frames_out++;
}

/* What this Pocket has to say, to one of the others. */
static void frame_data(int answers)
{
    int to = -1, more = 0;

    for (int k = 0; k < LAN_SLOTS; k++) {
        int i = (turn + k) & 3;

        if (i == me || !roster[i])
            continue;
        if (to >= 0) {
            more |= peer[i].busy || lan_waiting(i);
            continue;
        }
        if (peer[i].busy) {
            if (!peer[i].answered && now - peer[i].sent_at < AGAIN_US)
                continue;
            count.repeats++;
        } else {
            peer[i].n = (uint8_t)lan_pull(i, peer[i].w, DATA_MAX);
            if (!peer[i].n)
                continue;
            peer[i].busy = 1;
        }
        to = i;
        peer[i].answered = 0;
        peer[i].sent_at = now;
        more |= lan_waiting(i);
    }
    if (to < 0) {
        frame(DATA, (uint32_t)(me & 3), (uint32_t)answers, 0, 0, 0, 0);
        return;
    }
    turn = (uint8_t)((to + 1) & 3);
    traffic_at = now;
    peer[to].want = 1;
    frame(DATA, (uint32_t)to, (uint32_t)answers, peer[to].w, peer[to].n, peer[to].seq, (uint32_t)more);
}

/* 0: goes on, 1: a good frame, -1: not a frame. */
static int feed(uint32_t w)
{
    uint32_t n;

    if (!rx_n && w >> 24 != MAGIC)
        return -1;
    rx[rx_n++] = w;
    n = rx[0] >> 10 & 63;
    if (n > DATA_MAX)
        return -1;
    if (rx_n < n + 2)
        return 0;
    return check(rx, n + 1) == w ? 1 : -1;
}

/* A good frame.  A slave may have an answer in tx then, and speaks. */
static void heard(void)
{
    uint32_t h = rx[0], n = h >> 10 & 63, kind = h >> 16 & 3, seq = h >> 9 & 1;
    int from = h >> 22 & 3, to = h >> 20 & 3, answers = h >> 18 & 3;

    count.frames_in++;
    foreign = 0;
    if (kind == BEACON) {
        if (role == MASTER || n != LAN_SLOTS)
            return;
        if (role == SEEK) {
            role = SLAVE;
            word_at = before_at = now;
        }
        heard_at = now;
        members_set(rx + 1, h);
        if (me < 0 && (crossed || answers == ((level - 1) & 3))) {
            uint32_t w = my_entry();

            frame(JOIN, 0, 0, &w, 1, 0, 0);
            speaking = 1;
        }
        return;
    }
    if (kind == JOIN) {
        if (role == MASTER && n == 1) {
            int place = 0;

            for (int i = LAN_SLOTS - 1; i > 0; i--)
                if (!roster[i] && place <= 0)
                    place = i;
                else if (!roster[i])
                    place = i;
            for (int i = 1; i < LAN_SLOTS; i++)
                if (roster[i] >> 16 == rx[1] >> 16)
                    place = i;          /* it is back */
            if (rx[1] >> 16 == (lan_ip() & 0xffffu))
                place = 0;              /* it sees that and takes another address */
            if (place && roster[place] != rx[1]) {
                roster[place] = rx[1];
                peer_reset(place);
                peer[place].heard_at = joined_at = now;
                speed = 0;
                lan_slot(place, ip_of(rx[1]));
                version = (version + 1) & 15;
            }
            beacon_now = 1;
        }
        return;
    }
    if (kind == ANEW) {
        /* To the master: you are not the last one.  From it: all look again. */
        if (role == MASTER)
            anew = 1;
        else if (from == 0 && role == SLAVE)
            heard_at = now - 2 * LOST_US;
        return;
    }
    if (kind != DATA || me < 0 || from == me || !roster[from])
        return;
    if (from == 0)
        heard_at = now;
    peer[from].heard_at = now;
    if ((h & 15) == version) {
        peer[from].answered = 1;
        peer[from].want = 0;
        peer[from].more = h >> 8 & 1;
        if (peer[from].busy && (h >> (4 + me) & 1) == peer[from].seq) {
            peer[from].busy = 0;
            peer[from].seq ^= 1;
        }
        if (n) {
            traffic_at = now;
            peer[to].want = 1;          /* it has to say that it got this */
            if (to == me && seq != peer[from].in_seq) {
                peer[from].in_seq = (uint8_t)seq;
                lan_push(from, rx + 1, n);
            }
        }
    } else if (role == MASTER) {
        beacon_now = 1;
    }
    if (role == SLAVE && answers == me) {
        if (now - before_at > LOST_US)
            frame(ANEW, 0, 0, 0, 0, 0, 0);
        else
            frame_data(0);
        speaking = 1;
    }
}

/* ---------------------------------------------------------------- the master */

/* The word goes when the Pocket in front is ready.  It mostly is by now. */
static void m_try(void)
{
    uint32_t t0 = link_clock();

    while (LINK_STATUS & S_SI) {
        if (link_clock() - t0 > LINK_CLOCKS(SPIN_US)) {
            /* The tick tries again.  With more than two, go on without it. */
            if (member_count() < 3 || now - pending_at < STUCK_US * 4)
                return;
            break;
        }
    }
    if (member_count() > 2 && (!chain || now - joined_at < NEW_US))
        while (link_clock() - word_clock < LINK_CLOCKS(GAP_US))
            ;
    pending = 0;
    link_give(pending_word);
}

static void m_give(uint32_t w)
{
    pending_word = w;
    pending = 1;
    pending_at = now;
    m_try();
}

static void m_say(int expect)
{
    asked = (uint8_t)expect;
    m_idle = 0;
    speaking = 1;
    tx_i = 1;
    link_ctrl(CLOCK | EAR | C_SPEAK);
    m_give(tx[0]);
}

static int any_member(void)
{
    return (roster[1] | roster[2] | roster[3]) != 0;
}

static void m_next(void)
{
    int best = 0, any = 0;
    uint32_t age = 0;

    m_idle = 1;
    if ((int32_t)(now - next_at) < 0)
        return;
    for (int i = 1; i < LAN_SLOTS; i++) {
        if (roster[i] && now - peer[i].heard_at > DROP_US) {
            roster[i] = 0;
            peer_reset(i);
            lan_slot(i, 0);
            version = (version + 1) & 15;
            beacon_now = 1;
            next_at = now;
            word_at = now;              /* alone from now on */
        }
        any |= roster[i] != 0;
    }
    if (anew) {
        if (++anew > 4) {               /* said it three times */
            anew = 0;
            word_at = now - 2 * DROP_US;
            return;
        }
        frame(ANEW, 0, 0, 0, 0, 0, 0);
        m_say(0);
        return;
    }
    if (beacon_now || now - beacon_at > (any ? 100000u : 10000u)) {
        beacon_now = 0;
        beacon_at = now;
        beacon_turn = (beacon_turn + 1) & 3;
        frame(BEACON, 0, beacon_turn, roster, LAN_SLOTS, 0, 0);
        m_say(0);
        return;
    }
    for (int i = 1; i < LAN_SLOTS; i++) {
        uint32_t a = now - peer[i].polled_at;

        if (!roster[i])
            continue;
        if (!(peer[i].want || peer[i].more || lan_waiting(i) ||
              a >= (now - traffic_at < BUSY_US ? POLL_US : CALM_US)))
            continue;
        if (!best || a > age || (a == age && ((i - turn) & 3) < ((best - turn) & 3))) {
            best = i;
            age = a;
        }
    }
    if (!best)
        return;
    peer[best].polled_at = now;
    peer[best].want = 0;
    turn = (uint8_t)best;               /* its own news first */
    frame_data(best);
    turn = (uint8_t)best;
    m_say(best);
}

static void m_word(uint32_t w)
{
    int r;

    if (speaking) {
        if (tx_i < tx_n) {
            m_give(tx[tx_i++]);
            return;
        }
        speaking = 0;
        rx_n = 0;
        link_ctrl(CLOCK | EAR);
        m_give(0);
        return;
    }
    r = feed(w);
    if (!r) {
        m_give(0);
        return;
    }
    if (r > 0) {
        word_at = now;
        if (now - speed_at > TRY_US) {
            if (chain && speed < fastest && any_member() && (member_count() == 2 || now - joined_at > NEW_US))
                speed++;
            speed_at = now;
            tries_bad = 0;
        }
        heard();
    } else if (asked || rx_n || (w && w != 0xffffffffu)) {
        count.bad++;
        if (++tries_bad > 3 && speed) {
            speed--;                    /* the cable is not good enough, stay below that */
            fastest = speed;
            tries_bad = 0;
        }
        next_at = now + STUCK_US + 2000u;       /* it may still want to speak: let it give up */
    }
    rx_n = 0;
    m_next();
}

/* ------------------------------------------------------------------ the slave */

static void s_listen(int again)
{
    speaking = 0;
    rx_n = 0;
    if (again)
        link_ctrl(C_RESET);
    link_ctrl(C_ENABLE | EAR);
    link_give(0);
}

/* The last word was none of ours, perhaps because this Pocket started to listen
 * in the middle of one.  Then a pause comes with bits left: start anew in it. */
static void s_hunt(void)
{
    uint32_t t0, t, b, s;

    s_listen(0);
    b = S_BITS(LINK_STATUS);
    t = t0 = link_clock();
    while (link_clock() - t0 < LINK_CLOCKS(250u)) {
        s = LINK_STATUS;
        if (s & S_READY)
            return;
        if (S_BITS(s) != b) {
            b = S_BITS(s);
            t = link_clock();
        } else if (link_clock() - t > LINK_CLOCKS(10u)) {
            if (b != 32)
                s_listen(1);
            return;
        }
    }
}

static void s_word(uint32_t w)
{
    int r;

    word_at = now;
    foreign++;
    if (speaking) {
        if (tx_i < tx_n)
            link_give(tx[tx_i++]);
        else
            s_listen(0);
        return;
    }
    r = feed(w);
    if (!r) {
        link_give(0);
        return;
    }
    if (r > 0) {
        heard();
        rx_n = 0;
        if (speaking) {
            link_ctrl(C_ENABLE | EAR | C_SPEAK);
            tx_i = 1;
            link_give(tx[0]);
        } else {
            link_give(0);
        }
        return;
    }
    if (rx_n || (w && w != 0xffffffffu)) {
        count.bad++;
        s_hunt();
    } else {
        link_give(0);
    }
}

static void cable_word(uint32_t w)
{
    word_clock = link_clock();
    if (role == MASTER)
        m_word(w);
    else if (role != OFF)
        s_word(w);
}

/* ------------------------------------------------------------------- the tick */

static void seek(void)
{
    role = SEEK;
    count.seeks++;
    visit++;
    members_clear();
    level = 1;
    upstream = code_last = crossed = 0;
    si_last = 0;
    si_rise = stable_at = phase_at = now;
    up_at = now;
    foreign = 0;
    pending = 0;
    word_at = now - QUIET_US;
    so_low = 1;
    s_listen(1);
}

/* A slave, or a seeker with its line low: is it still in step? */
static void s_check(void)
{
    uint32_t s = LINK_STATUS;

    if (s & S_READY)
        return;                         /* its interrupt comes */
    if (s & S_IDLE) {
        s_listen(0);
        return;
    }
    if (speaking || S_BITS(s) != 32) {
        if (s != stuck_bits || now - word_at < STUCK_US) {
            stuck_bits = s;
            return;
        }
        count.stalls++;
        s_listen(1);
    } else if (rx_n && now - word_at > STUCK_US * 4) {
        rx_n = 0;
    }
    stuck_bits = s;
}

static void seek_tick(void)
{
    uint8_t si = (LINK_STATUS & S_SI) != 0, l;

    if (now - word_at < QUIET_US) {     /* somebody makes a clock: listen */
        si_last = si;
        si_rise = now;
        code_last = 0;
        if (!so_low) {
            so_low = 1;
            s_listen(0);
        }
        s_check();
        return;
    }
    if (si && !si_last) {
        si_rise = now;
    } else if (!si && si_last) {
        uint32_t code = (now - si_rise + PULSE_US / 2) / PULSE_US;

        if (code >= 1 && code <= CROSSED && code == code_last) {
            upstream = (uint8_t)code;
            up_at = now;
        }
        code_last = (uint8_t)(code > CROSSED ? 0 : code);
    }
    si_last = si;
    if (upstream && now - up_at > GONE_US)
        upstream = 0;
    l = upstream >= CROSSED - 1 ? CROSSED : (uint8_t)(upstream + 1);
    if (l != level) {
        level = l;
        crossed = l == CROSSED;
        stable_at = now;
        claim_us = CLAIM_US + (crossed ? random_word() % 300000u : (4u - l) * PLACE_US);
        if (so_low)
            s_listen(1);                /* with the other ear */
    }
    if (upstream && now - stable_at > claim_us) {
        role = MASTER;
        members_clear();
        me = 0;
        roster[0] = my_entry();
        version = (uint8_t)(random_word() & 15);
        m_idle = 1;
        pending = speaking = anew = speed = tries_bad = 0;
        fastest = FASTEST;
        speed_at = now;
        next_at = beacon_at = word_at = now;
        beacon_now = 1;
        link_ctrl(C_RESET);
        link_ctrl(CLOCK | EAR);
        return;
    }
    if (now - phase_at >= (so_low ? PULSE_US : PULSE_US * level)) {
        phase_at = now;
        so_low = !so_low;
        if (so_low) {
            s_listen(0);
        } else if (S_BITS(LINK_STATUS) == 32) {
            link_ctrl(C_RESET);         /* high */
            link_ctrl(C_ENABLE | EAR);
        } else {
            so_low = 1;                 /* a word has just begun */
        }
    }
}

static void master_tick(void)
{
    if (now - word_at > LOST_US && (member_count() < 2 || now - word_at > DROP_US)) {
        seek();
        return;
    }
    if (pending) {
        if (now - pending_at > DROP_US)
            seek();
        else
            m_try();
        return;
    }
    if (m_idle)
        m_next();
}

void cable_tick(void)
{
    uint32_t irq;

    if (role == OFF)
        return;
    irq = irq_off();
    now = of_timer_get_us();
    if (role == SEEK)
        seek_tick();
    else if (role == MASTER)
        master_tick();
    else if (now - heard_at > LOST_US)
        seek();
    else {
        /* Between frames the line of the master is high, that of others low. */
        if (crossed || !(LINK_STATUS & S_SI)) {
            if (++before_low > 5)       /* of ten looks */
                before_at = now;
        }
        if (now - before_from > 10000u) {
            before_from = now;
            before_low = 0;
        }
        s_check();
    }
    irq_restore(irq);
}

int cable_possible(void)
{
    return (LINK_STATUS & (S_GBA | S_CABLE)) == (S_GBA | S_CABLE);
}

void cable_start(void)
{
    uint32_t irq;

    if (role != OFF || !cable_possible())
        return;
    irq = irq_off();
    now = of_timer_get_us();
    chain = (LINK_STATUS & S_CHAIN) != 0;
    rnd ^= now;
    lan_reset(random_word());
    visit = (uint16_t)random_word();
    __builtin_memset(&count, 0, sizeof(count));
    chislink_vector_lend(cable_word);
    seek();
    irq_restore(irq);
}

void cable_stop(void)
{
    uint32_t irq = irq_off();

    if (role != OFF) {
        role = OFF;
        chislink_vector_lend(0);
        link_ctrl(C_RESET);
        lan_reset(random_word());
    }
    irq_restore(irq);
}

int cable_line_low(void)
{
    return !(LINK_STATUS & S_SI);
}

int cable_state(void)
{
    if (role == OFF)
        return CABLE_NOTHING;
    if (me >= 0 && member_count() > 1)
        return CABLE_ON;
    if (role == SEEK && foreign > 200)
        return CABLE_FOREIGN;
    return role != SEEK || upstream ? CABLE_SEEN : CABLE_NOTHING;
}

void cable_info(cable_info_t *out)
{
    uint32_t irq = irq_off();

    *out = count;
    out->role = role;
    out->me = (uint8_t)me;
    out->members = (uint8_t)member_count();
    out->crossed = crossed;
    out->level = level;
    irq_restore(irq);
}
