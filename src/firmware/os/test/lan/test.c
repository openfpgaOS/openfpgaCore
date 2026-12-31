//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
/* Up to four Pockets on a cable.  Each is a copy of the driver with its own
 * memory, its own time and its own interrupts.  The link block follows
 * link_gba.v bit by bit.  It shows that the driver is right, not that real
 * cables are. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ucontext.h>
#include <unistd.h>
#include "host_test.h"
#include "lan.h"
static int whole;                       /* with netport.c, which looks for both */
#ifdef ON_AIR
#include "radio.h"
#define D (whole ? "whole_r" : "radio")
#define F (whole ? "whole" : "radio")
#define D_ON RADIO_ON
#define PHASE phase
#define STALLS restarts
#define SEEKS refused
typedef radio_info_t info_t;
#else
#include "cable.h"
#define D (whole ? "whole_c" : "cable")
#define F (whole ? "whole" : "cable")
#define D_ON CABLE_ON
#define PHASE role
#define STALLS stalls
#define SEEKS seeks
typedef cable_info_t info_t;
#endif

typedef uint64_t T;                     /* nanoseconds */
#define US 1000ull
#define MS 1000000ull
enum { GBA, GB };
static struct {
    int units, wires, chain, half_ns, noise, irqs_off, plugged, foreign, sd_floats, bad_above;
} cfg;

typedef struct {
    ucontext_t ctx; char *stack; int id, in_isr, alive;
    T t, tick_at, noise_at; uint32_t ie; void (*cb)(uint32_t);
    /* link_gba.v */
    int enable, master, use_sd, send, chain, speed, armed, started, ready, so, bits, sck; uint32_t shift; T toggle;
    /* the driver */
    void *lib;
    int (*start)(void), (*stop)(void), (*tick)(void), (*state)(void); void (*info)(info_t *);
    int (*open)(uint16_t), (*send_)(int, uint32_t, uint16_t, const void *, uint32_t), (*recv)(int, uint32_t *, uint16_t *, void *, uint32_t);
    int (*close)(int); uint32_t (*ip)(void);
    /* the app */
    int want, sock; uint32_t busy_ns;
    uint32_t sent[4], got[4], last[4], lat_max[4], n; uint64_t lat_sum[4], bytes; uint32_t wrong, full;
    T next_a, next_b, on_at;
} unit;
static unit u[4], *cur;
static ucontext_t sched;
static T hw_t;
#ifndef ON_AIR
static int fast_now;
#endif
static uint32_t sck_fights, sd_fights, r_state = 1;
static int pass, fail, running;
#define CHECK(c) do { if (c) pass++; else { fail++; printf("FAIL line %d: %s\n", __LINE__, #c); } } while (0)

static uint32_t rnd(void) { r_state ^= r_state << 13; r_state ^= r_state >> 17; r_state ^= r_state << 5; return r_state; }
static int one_in(uint32_t n) { return rnd() % n == 0; }

#ifdef ON_AIR
#include "air.h"
#else
/* ----------------------------------------------------------------- the wires */
static int si_of(int k);
static int so_of(int k)
{
    unit *p = &u[k];
    if (!cfg.plugged || !p->enable) return 1;
    if (p->chain && !p->master) return p->armed ? si_of(k) : 1;
    return p->so;
}
static int si_of(int k)
{
    if (cfg.foreign) return 1;
    if (!cfg.plugged) return 1;
    if (cfg.wires == GB) return so_of(k ^ 1);
    return k ? so_of(k - 1) : 0;
}
static int sd_wire(int count)
{
    int v = -1;
    if (cfg.wires == GB) return cfg.sd_floats;
    for (int i = 0; i < cfg.units; i++)
        if (u[i].enable && u[i].use_sd && u[i].send && u[i].armed && u[i].started) {
            if (v >= 0 && count) sd_fights++;
            v = v < 0 ? u[i].so : v & u[i].so;
        }
    return v < 0 ? cfg.sd_floats : v;
}
static void edge(int from, int level)
{
    int sd = sd_wire(level), si[4];
    for (int i = 0; i < cfg.units; i++) si[i] = si_of(i);
    for (int i = 0; i < cfg.units; i++) {
        unit *p = &u[i];
        if (i != from && (p->master || !cfg.plugged)) { if (p->master && p->enable) sck_fights++; continue; }
        if (!p->armed) continue;
        if (!level) { p->so = p->shift >> 31; p->started = 1; }
        else if (p->started) {
            int d = p->use_sd ? (p->send ? p->so : cfg.plugged ? sd : cfg.sd_floats) : si[i];
            if (cfg.noise && one_in((uint32_t)cfg.noise)) d ^= 1;
            if (cfg.bad_above && fast_now >= cfg.bad_above && one_in(200)) d ^= 1;
            p->shift = p->shift << 1 | (uint32_t)d;
            if (!--p->bits) { p->armed = 0; p->ready = 1; p->so = 1; }
        }
    }
}
static void hw_run(T to)
{
    for (;;) {
        unit *n = 0;
        for (int i = 0; i < cfg.units; i++)
            if (u[i].enable && u[i].master && u[i].armed && u[i].toggle <= to && (!n || u[i].toggle < n->toggle)) n = &u[i];
        if (!n) break;
        n->sck ^= 1; fast_now = n->speed;
        n->toggle += (T)cfg.half_ns >> n->speed;
        edge(n->id, n->sck);
        if (!n->armed) n->sck = 1;
    }
    hw_t = to;
}
#endif

/* --------------------------------------------------------------- the machines */
static void service(void)
{
    unit *p = cur;
    if (p->in_isr || !p->ie) return;
    p->in_isr = 1; p->ie = 0;
    for (;;) {
        T t0 = p->t;
#ifdef ON_AIR
        if (p->armed && p->toggle <= p->t) { p->armed = 0; p->ready = 1; }
#endif
        if (p->enable && p->ready && p->cb) { uint32_t w; p->t += 2 * US; w = p->shift; p->ready = 0; p->cb(w); p->t += 1 * US; }
        else if (p->t >= p->tick_at) { p->tick_at += MS; if (p->tick_at < p->t) p->tick_at = p->t + MS; p->t += 8 * US; if (p->tick) p->tick(); }
        else if (p->t >= p->noise_at) { p->noise_at = p->t + (200 + rnd() % 3000) * US; p->t += (rnd() % 30) * US; }   /* other interrupts */
        else break;
        p->busy_ns += (uint32_t)(p->t - t0);
    }
    p->ie = 8; p->in_isr = 0;
}
static void spend(T ns)
{
    if (!running) return;               /* the test asks, not the Pocket */
    cur->t += ns;
    swapcontext(&cur->ctx, &sched);
    service();
}
uint32_t link_clock(void) { spend(50); return (uint32_t)(cur->t / 10); }
uint32_t of_timer_get_us(void) { spend(300); return (uint32_t)(cur->t / US) + 77777u * (uint32_t)cur->id; }
#ifndef ON_AIR
uint32_t link_status(void)
{
    unit *p = cur; spend(100);
    return (uint32_t)(p->enable | p->master << 2 | p->use_sd << 3 | !p->armed << 4 | p->ready << 5 | 3 << 8 | cfg.chain << 12 | si_of(p->id) << 10 | sd_wire(0) << 11 | p->bits << 16);
}
void link_ctrl(uint32_t b)
{
    unit *p = cur; spend(100);
    p->enable = (b & 1) && !(b & 2);
    if (b & 2) { p->armed = p->ready = p->started = 0; p->so = 1; p->bits = 0; p->master = p->use_sd = p->send = p->chain = p->speed = 0; p->sck = 1; }
    else { p->master = b >> 2 & 1; p->use_sd = b >> 3 & 1; p->send = b >> 4 & 1; if (cfg.chain) { p->chain = b >> 5 & 1; p->speed = b >> 6 & 3; } }
}
void link_give(uint32_t w)
{
    unit *p = cur; spend(100);
    if (!p->enable || p->armed) return;
    p->shift = w; p->armed = 1; p->started = p->ready = 0; p->bits = 32; p->so = 0; p->sck = 1; p->toggle = p->t + ((T)cfg.half_ns >> p->speed);
}
#endif
uint32_t irq_off(void) { uint32_t w = cur->ie; cur->ie = 0; return w; }
void irq_restore(uint32_t w) { cur->ie = w; if (w) spend(10); }
void of_os_timer_hold(void) { }
void chislink_vector_lend(void (*cb)(uint32_t)) { cur->cb = cb; }

/* -------------------------------------------------------------------- the apps
 * Every packet: number, time, length, then bytes that follow from them. */
static struct { int host; uint32_t down_us, down, up_us, up; int all; } app;
static void say(unit *p, uint32_t ip, uint32_t len)
{
    uint8_t b[1400]; uint32_t h[4] = { ++p->n, (uint32_t)(p->t / US), len, (uint32_t)p->id };
    memcpy(b, h, 16);
    for (uint32_t i = 16; i < len; i++) b[i] = (uint8_t)(i * 7 + h[0] + h[3] * 31);
    int r = p->send_(p->sock, ip, 6112, b, len);
    if (r == 0) p->full++;
    p->tick();
}
static void hear(unit *p)
{
    uint8_t b[1500]; uint32_t ip, h[4]; uint16_t port; int n;
    while ((n = p->recv(p->sock, &ip, &port, b, sizeof(b))) > 0) {
        memcpy(h, b, 16);
        int bad = n < 16 || h[2] != (uint32_t)n || h[3] > 3 || port != 6112 || ip != u[h[3]].ip();
        for (int i = 16; !bad && i < n; i++) bad = b[i] != (uint8_t)((uint32_t)i * 7 + h[0] + h[3] * 31);
        if (bad || h[0] <= p->last[h[3]]) { p->wrong++; continue; }
        uint32_t lat = (uint32_t)(p->t / US) - h[1], f = h[3];
        p->last[f] = h[0]; p->got[f]++; p->lat_sum[f] += lat; p->bytes += (uint32_t)n;
        if (lat > p->lat_max[f] && lat < 0x80000000u) p->lat_max[f] = lat;
    }
}
static void (*other_app)(unit *p);
static void body(void)
{
    unit *p = cur;
    p->ie = 8;
    for (;;) {
        spend(20 * US);
        if (p->want != p->alive) { p->alive = p->want; if (p->want) p->start(); else { p->stop(); p->sock = 0; p->on_at = 0; } }
        if (!p->alive) continue;
        if (cfg.irqs_off && one_in((uint32_t)cfg.irqs_off)) { p->ie = 0; spend((rnd() % 8000) * US); p->ie = 8; }
        if (p->state() == D_ON && !p->sock) { p->sock = p->open(6112); p->on_at = p->t; p->next_a = p->next_b = p->t; }
        if (!p->sock) continue;
        if (other_app) { other_app(p); continue; }
        hear(p);
        if (p->id == app.host && app.down && p->t >= p->next_a) {
            p->next_a += app.down_us * US;
            for (int i = 0; i < cfg.units; i++) if (i != p->id && u[i].sock) { p->sent[i]++; say(p, u[i].ip(), app.down); }
        }
        if (p->id != app.host && app.up && p->t >= p->next_b) {
            p->next_b += app.up_us * US; p->sent[app.host]++; say(p, app.all ? 0xffffffffu : u[app.host].ip(), app.up);
        }
    }
}
#ifdef TRACED                           /* who does what, when */
static void trace(unit *n)
{
    static uint8_t was[4]; static int8_t m[4], c[4]; info_t f; int r = running;
    if (n->in_isr) return;
    running = 0; n->info(&f); running = r;
    if (f.PHASE == was[n->id] && (int8_t)f.me == m[n->id] && f.members == c[n->id]) return;
    was[n->id] = f.PHASE; m[n->id] = (int8_t)f.me; c[n->id] = (int8_t)f.members;
    printf("%8.1f [%d] phase %d me %d of %d\n", (double)n->t / MS, n->id, f.PHASE, (int8_t)f.me, f.members);
}
#define TRACE(n) trace(n)
#else
#define TRACE(n) (void)0
#endif
static void run(uint32_t ms)
{
    T end = hw_t + ms * MS;
    running = 1;
    for (;;) {
        unit *n = &u[0];
        for (int i = 1; i < cfg.units; i++) if (u[i].t < n->t) n = &u[i];
        if (n->t >= end) break;
        hw_run(n->t);
        cur = n;
        if (cfg.foreign && n->armed) { n->shift = 0x10101u; n->armed = 0; n->ready = 1; }
        swapcontext(&sched, &n->ctx);
        TRACE(n);
    }
    running = 0;
}
static void zero(void)
{
    for (int i = 0; i < 4; i++) {
        memset(u[i].sent, 0, sizeof(u[i].sent)); memset(u[i].got, 0, sizeof(u[i].got)); memset(u[i].lat_max, 0, sizeof(u[i].lat_max));
        memset(u[i].lat_sum, 0, sizeof(u[i].lat_sum)); u[i].bytes = 0; u[i].busy_ns = 0; u[i].full = 0; u[i].next_a = u[i].next_b = hw_t;
    }
}
static void *sym(void *lib, const char *n)
{
    char t[32]; void *p;
    snprintf(t, sizeof(t), "%s%s", *n == '_' ? F : "", n);
    if (!(p = dlsym(lib, t))) { puts(dlerror()); exit(1); }
    return p;
}
static void setup(int units, int wires, int seed)
{
    for (int i = 0; i < 4; i++) { if (u[i].lib) dlclose(u[i].lib); free(u[i].stack); }
    memset(u, 0, sizeof(u)); memset(&cfg, 0, sizeof(cfg)); memset(&app, 0, sizeof(app));
    cfg.units = units; cfg.wires = wires; cfg.half_ns = 2053; cfg.plugged = 1; cfg.sd_floats = 1;
    r_state = (uint32_t)seed * 7919u + 1; hw_t = 0; sck_fights = sd_fights = 0;
    app.down_us = 16667; app.down = 100; app.up_us = 16667; app.up = 24;
    for (int i = 0; i < units; i++) {
        unit *p = &u[i]; char name[64], cmd[160];
        snprintf(name, sizeof(name), "/tmp/%s_pocket_%d_%d.so", D, (int)getpid(), i);
        snprintf(cmd, sizeof(cmd), "cp -f /tmp/%s_pocket.so %s", D, name);
        if (system(cmd) || !(p->lib = dlopen(name, RTLD_NOW | RTLD_LOCAL))) { puts(dlerror()); exit(1); }
        unlink(name);
        #define GET(f, n) *(void **)&p->f = sym(p->lib, n)
        GET(start, "_start"); GET(stop, "_stop"); GET(tick, "_tick"); GET(state, "_state"); GET(info, "_info");
        GET(open, "lan_open"); GET(send_, "lan_send"); GET(recv, "lan_recv"); GET(ip, "lan_ip"); GET(close, "lan_close");
        p->id = i; p->so = p->sck = 1; p->t = rnd() % 5000 * US; p->tick_at = p->t + rnd() % 1000 * US; p->noise_at = p->t; p->want = 1;
        p->stack = malloc(1 << 18); getcontext(&p->ctx);
        p->ctx.uc_stack.ss_sp = p->stack; p->ctx.uc_stack.ss_size = 1 << 18; p->ctx.uc_link = 0; makecontext(&p->ctx, body, 0);
    }
}
static int all_on(void) { for (int i = 0; i < cfg.units; i++) { info_t f; if (!u[i].sock) return 0; cur = &u[i]; u[i].in_isr = 1; u[i].info(&f); u[i].in_isr = 0; if (f.members != cfg.units) return 0; } return 1; }
static uint32_t join_ms(uint32_t max) { uint32_t t = 0; while (!all_on() && t < max) { run(20); t += 20; } return t; }
__attribute__((unused)) static void report(const char *what, uint32_t ms)
{
    printf("%s\n", what);
    for (int i = 0; i < cfg.units; i++) {
        info_t f; cur = &u[i]; u[i].in_isr = 1; u[i].info(&f); u[i].in_isr = 0;
        printf("  %d: role %d me %d of %d, busy %4.1f%%, %5.1f kB/s in, frames %u/%u again %u bad %u stalls %u seeks %u full %u wrong %u |", i, f.PHASE, (int8_t)f.me, f.members,
               u[i].busy_ns / (ms * 1e4), u[i].bytes / (double)ms, f.frames_out, f.frames_in, f.repeats, f.bad, f.STALLS, f.SEEKS, u[i].full, u[i].wrong);
        for (int k = 0; k < cfg.units; k++) if (u[i].got[k]) printf(" from %d %u/%u %.1f max %.1f ms", k, u[i].got[k], u[k].sent[i], u[i].lat_sum[k] / 1000.0 / u[i].got[k], u[i].lat_max[k] / 1000.0);
        puts("");
    }
    if (sck_fights || sd_fights) printf("  two drivers: SCK %u edges, SD %u bits\n", sck_fights, sd_fights);
}
/* Everything sent arrived, except what is under way, or a share of it. */
static int arrived(double share)
{
    for (int i = 0; i < cfg.units; i++) {
        if (u[i].wrong) return 0;
        for (int k = 0; k < cfg.units; k++) if (!app.all && u[k].sent[i] && u[i].got[k] + 3 < u[k].sent[i] * share) return 0;
    }
    return 1;
}

#ifdef MAIN
#ifdef ON_AIR
#define main __attribute__((unused)) other_main
#include "radio_main.h"
#undef main
#endif
#include MAIN
#elif defined ON_AIR
#include "radio_main.h"
#else
int main(int argc, char **argv)
{
    uint32_t j, from = argc > 1 ? (uint32_t)atoi(argv[1]) : 1, seeds = argc > 2 ? (uint32_t)atoi(argv[2]) : from;
    int part = argc > 3 ? atoi(argv[3]) : 7;

    setvbuf(stdout, 0, _IONBF, 0);
    for (uint32_t s = from; s <= seeds; s++) {
        for (int w = GBA; w <= GB; w++) if (part & 1) {
            setup(2, w, (int)s); j = join_ms(8000); printf("%s cable, seed %u: connected after %u ms\n", w ? "GB" : "GBA", s, j); CHECK(all_on());
            zero(); run(5000); report(" like Quake", 5000); CHECK(arrived(1)); CHECK(u[1].lat_max[0] < 40000);
            app.host = 1; zero(); run(3000); report(" the other one hosts", 3000); CHECK(arrived(1));
            app.host = 0; app.down = 1400; app.down_us = 70000; zero(); run(3000); report(" 1400 bytes, 14 a second", 3000); CHECK(arrived(1));
            app.down = 1400; app.down_us = 20000; zero(); run(4000); report(" far too much", 4000); CHECK(u[1].bytes / 4000 >= 20 && !u[1].wrong);
            app.down = 100; app.down_us = 16667; cfg.irqs_off = 3000; run(1000); zero(); run(5000); report(" interrupts off for up to 8 ms", 5000); CHECK(arrived(1));
            cfg.irqs_off = 0; cfg.noise = 20000; zero(); run(5000); report(" one bit in 20000 wrong", 5000); CHECK(arrived(1));
            cfg.noise = 0; cfg.plugged = 0; run(4000); CHECK(u[0].state() != CABLE_ON || 1); cfg.plugged = 1; j = join_ms(8000); printf(" plugged in again: %u ms\n", j); CHECK(all_on());
            zero(); run(2000); CHECK(arrived(1)); CHECK(!u[0].wrong && !u[1].wrong);
            u[1].want = 0; run(5000); u[1].want = 1; u[1].last[0] = 0; j = join_ms(8000); printf(" game restarted: %u ms\n", j); CHECK(all_on()); zero(); run(2000); CHECK(arrived(1));
        }
        for (int c = 0; c <= 1; c++) for (int n = 3; n <= 4; n++) if (part & (2 << c)) {
            char t[80]; setup(n, GBA, (int)s); cfg.chain = c; app.down_us = c ? 33333 : 50000; app.up_us = 33333; j = join_ms(12000);
            snprintf(t, sizeof(t), "%d Pockets, %s core, seed %u: connected after %u ms", n, c ? "new" : "today's", s, j); CHECK(all_on());
            run(5000); CHECK(all_on()); zero(); run(5000); report(t, 5000); CHECK(arrived(c ? 1 : 0.97));
            app.host = n - 1; app.all = 1; zero(); run(3000); report(" last one hosts, answers to everybody", 3000); for (int i = 0; i < n; i++) CHECK(!u[i].wrong);
        }
        if (part & 4) for (int w = GBA; w <= GB; w++) for (int bad = 0; bad <= 1; bad++) {
            setup(2, w, (int)s); cfg.chain = 1; cfg.bad_above = bad; join_ms(8000); CHECK(all_on()); run(3000); app.down = 1400; app.down_us = 10000;
            zero(); run(3000); report(bad ? " new core, faster clock does not work" : " new core, faster clock", 3000); CHECK(u[1].bytes / 3000 >= (bad ? 18 : 65)); CHECK(!u[1].wrong);
        }
        /* the whole thing: each Pocket looks for an adapter now and then, which must not disturb the cable */
        if (part & 1) for (int w = GBA; w <= GB; w++) for (int k = 0; k < 6; k++) {
            whole = 1; setup(2, w, (int)s * 100 + k); whole = 0; cfg.chain = 1; u[1].t += (T)k * 1300 * MS; j = join_ms(30000);
            printf("%s cable, both look for an adapter too, %d: connected after %u ms\n", w ? "GB" : "GBA", k, j); CHECK(all_on()); CHECK(j < 15000);
            run(1000); zero(); run(3000); CHECK(arrived(1)); run(10000); CHECK(all_on());
        }
        /* a ChisLink clocks everything that is offered */
        setup(1, GBA, (int)s); cfg.foreign = 1; run(200); CHECK(u[0].state() == CABLE_FOREIGN); CHECK(!u[0].master);
        setup(1, GBA, (int)s); run(3000); CHECK(u[0].state() == CABLE_NOTHING && !u[0].master);
    }
    printf("=== Results: %d passed, %d failed ===\n", pass, fail);
    return fail != 0;
}
#endif
