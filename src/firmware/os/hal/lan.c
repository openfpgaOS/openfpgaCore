//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * openfpgaOS small network, see lan.h.
 *
 * Queues are rings of words with one writer and one reader: the app and the
 * carrier's interrupt.  In a stream a packet is
 *   MAGIC << 16 | bytes,  source port << 16 | destination port,  data.
 */

#include "lan.h"
#include "of_udp.h"

#ifdef HOST_TEST
#include "host_test.h"
#else
#include "timer.h"
#endif

#define MAGIC     0x4F46u
#define OUT_WORDS 2048u                 /* per slot, a power of two */
#define IN_WORDS  2048u                 /* per socket */
#define MAX_WORDS ((OF_UDP_MAX + 3u) / 4u)
#define OLD_US    1500000u              /* a packet that waited so long is of no use to a game */
#define QUEUE_US  150000u               /* what would wait for longer is refused, so that the game waits instead */
#define RATE_US   100000u               /* the speed is measured over so long */
#define ROOM_MIN  64u                   /* words */

#define BARRIER() __asm__ volatile("" ::: "memory")

/* In the out ring every packet has one word more in front: when it was sent. */
typedef struct {
    volatile uint32_t ip;               /* 0: nobody */
    volatile uint32_t head, tail;
    volatile uint32_t room;             /* words that go out in QUEUE_US */
    uint32_t rate_at, rate_n;           /* since when there is always something to pull, words since */
    uint32_t left;                      /* words of the packet that is being pulled */
    uint32_t got, need;                 /* words of the packet that is being pushed */
    uint32_t in[2 + MAX_WORDS];
    uint32_t ring[OUT_WORDS];
} slot_t;

/* In the in ring: bytes, ip, port, data. */
typedef struct {
    volatile uint32_t port;             /* 0: closed */
    volatile uint32_t head, tail;
    uint32_t ring[IN_WORDS];
} sock_t;

static slot_t slots[LAN_SLOTS];
static sock_t socks[OF_UDP_SOCKETS];
static uint32_t my_ip;
static uint16_t next_port;
static uint8_t held;

/* --------------------------------------------------------- the carrier's side */

void lan_new_ip(uint32_t random)
{
    random = (random ^ random >> 15) * 0x2C1B3C6Du;
    random = (random ^ random >> 12) * 0x297A2D39u;
    random ^= random >> 15;
    my_ip = LAN_NET | (1u + (random >> 8 & 0xffu) % 254u) << 8 | (1u + (random & 0xffu) % 254u);
    next_port = (uint16_t)(49152u + (random >> 16 & 0x3fffu));
}

void lan_hold(int on)
{
    held = (uint8_t)on;
}

void lan_reset(uint32_t random)
{
    for (int i = 0; i < LAN_SLOTS; i++)
        lan_slot(i, 0);
    if (held && my_ip)
        return;
    for (int i = 0; i < OF_UDP_SOCKETS; i++)
        socks[i].port = 0;
    lan_new_ip(random);
}

uint32_t lan_ip(void)
{
    return my_ip;
}

int lan_ip_in_use(void)
{
    for (int i = 0; i < OF_UDP_SOCKETS; i++)
        if (socks[i].port)
            return 1;
    return 0;
}

void lan_slot(int slot, uint32_t ip)
{
    slot_t *s = &slots[slot];

    s->ip = ip;
    s->tail = s->head;
    s->left = 0;
    s->rate_n = 0;
    s->room = OUT_WORDS;                /* not known yet */
    s->got = 0;
}

int lan_waiting(int slot)
{
    slot_t *s = &slots[slot];

    return s->ip && (s->left || s->head != s->tail);
}

uint32_t lan_pull(int slot, uint32_t *words, uint32_t max)
{
    slot_t *s = &slots[slot];
    uint32_t n = 0, now;

    if (!s->ip || !lan_waiting(slot))
        return 0;
    now = of_timer_get_us();
    if (!s->rate_n)
        s->rate_at = now;
    while (n < max) {
        if (!s->left) {
            uint32_t len, at;

            if (s->head == s->tail)
                break;
            at = s->ring[s->tail % OUT_WORDS];
            len = 2 + ((s->ring[(s->tail + 1) % OUT_WORDS] & 0xffffu) + 3) / 4;
            if (now - at > OLD_US) {
                s->tail += 1 + len;
                continue;
            }
            s->tail++;
            s->left = len;
        }
        words[n++] = s->ring[s->tail % OUT_WORDS];
        BARRIER();
        s->tail++;
        s->left--;
    }
    s->rate_n += n;
    if (now - s->rate_at > RATE_US) {
        uint32_t room = s->rate_n * (QUEUE_US / 1000u) / ((now - s->rate_at) / 1000u);

        s->room = room < ROOM_MIN ? ROOM_MIN : room;
        s->rate_n = 0;
    }
    if (!lan_waiting(slot))
        s->rate_n = 0;
    return n;
}

static void deliver(uint32_t ip, uint32_t from, uint32_t port, const uint32_t *data, uint32_t len)
{
    uint32_t words = (len + 3) / 4;

    for (int i = 0; i < OF_UDP_SOCKETS; i++) {
        sock_t *k = &socks[i];
        uint32_t h = k->head;

        if (!port || k->port != port)
            continue;
        if (IN_WORDS - (h - k->tail) >= 3 + words) {    /* else it is lost, as on any network */
            k->ring[h++ % IN_WORDS] = len;
            k->ring[h++ % IN_WORDS] = ip;
            k->ring[h++ % IN_WORDS] = from;
            for (uint32_t w = 0; w < words; w++)
                k->ring[h++ % IN_WORDS] = data[w];
            BARRIER();
            k->head = h;
        }
        return;
    }
}

void lan_push(int slot, const uint32_t *words, uint32_t n)
{
    slot_t *s = &slots[slot];

    if (!s->ip)
        return;
    while (n--) {
        uint32_t w = *words++;

        if (!s->got) {
            /* A wrong first word cannot be.  If it is, look for the next right one. */
            if (w >> 16 != MAGIC || !(w & 0xffffu) || (w & 0xffffu) > OF_UDP_MAX)
                continue;
            s->need = 2 + ((w & 0xffffu) + 3) / 4;
        }
        s->in[s->got++] = w;
        if (s->got == s->need) {
            s->got = 0;
            deliver(s->ip, s->in[1] >> 16, s->in[1] & 0xffffu, s->in + 2, s->in[0] & 0xffffu);
        }
    }
}

/* ------------------------------------------------------------ the apps' side */

static sock_t *sock_of(int sock)
{
    return sock >= 1 && sock <= OF_UDP_SOCKETS && socks[sock - 1].port ? &socks[sock - 1] : 0;
}

int lan_open(uint16_t port)
{
    int place = -1;

    if (!port) {
        port = next_port;
        next_port = next_port >= 65000u ? 49152u : (uint16_t)(next_port + 1);
    }
    for (int i = OF_UDP_SOCKETS - 1; i >= 0; i--) {
        if (!socks[i].port)
            place = i;
        else if (socks[i].port == port)
            return -1;
    }
    if (place < 0)
        return -1;
    socks[place].tail = socks[place].head;
    BARRIER();
    socks[place].port = port;
    return place + 1;
}

void lan_close(int sock)
{
    sock_t *k = sock_of(sock);

    if (k)
        k->port = 0;
}

int lan_is_empty(void)
{
    for (int i = 0; i < LAN_SLOTS; i++)
        if (lan_waiting(i))
            return 0;
    return 1;
}

static int put(slot_t *s, uint32_t ports, const void *data, uint32_t len)
{
    uint32_t words = (len + 3) / 4, h = s->head;
    const uint8_t *d = data;

    if (OUT_WORDS - (h - s->tail) < 3 + words || (h != s->tail && h - s->tail + 3 + words > s->room))
        return 0;
    s->ring[h++ % OUT_WORDS] = of_timer_get_us();
    s->ring[h++ % OUT_WORDS] = MAGIC << 16 | len;
    s->ring[h++ % OUT_WORDS] = ports;
    for (uint32_t w = 0; w < words; w++, d += 4, len -= 4) {
        uint32_t v = 0;

        __builtin_memcpy(&v, d, len < 4 ? len : 4);
        s->ring[h++ % OUT_WORDS] = v;
    }
    BARRIER();
    /* If the slot was emptied meanwhile (lan_slot), tail is at the old head: still right. */
    s->head = h;
    return 1;
}

int lan_send(int sock, uint32_t ip, uint16_t port, const void *data, uint32_t len)
{
    sock_t *k = sock_of(sock);
    uint32_t ports;
    int ok = 1;

    if (!k || !len || len > OF_UDP_MAX)
        return -1;
    ports = k->port << 16 | port;
    for (int i = 0; i < LAN_SLOTS; i++) {
        uint32_t to = slots[i].ip;

        if (to && to != my_ip && (ip == 0xffffffffu || ip == (LAN_NET | 0xffffu) || ip == to))
            ok &= put(&slots[i], ports, data, len);
    }
    /* Nobody there: gone, as on any network. */
    return ok ? (int)len : 0;
}

int lan_recv(int sock, uint32_t *ip, uint16_t *port, void *data, uint32_t size)
{
    sock_t *k = sock_of(sock);
    uint32_t t, len, words;
    uint8_t *d = data;

    if (!k)
        return -1;
    t = k->tail;
    if (k->head == t)
        return 0;
    BARRIER();
    len = k->ring[t++ % IN_WORDS];
    words = (len + 3) / 4;
    if (ip)
        *ip = k->ring[t % IN_WORDS];
    t++;
    if (port)
        *port = (uint16_t)k->ring[t % IN_WORDS];
    t++;
    if (len > size)
        len = size;
    for (uint32_t left = len, at = t; left; ) {
        uint32_t v = k->ring[at++ % IN_WORDS], n = left < 4 ? left : 4;

        __builtin_memcpy(d, &v, n);
        d += n;
        left -= n;
    }
    BARRIER();
    k->tail = t + words;
    return (int)len;
}
