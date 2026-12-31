//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * The whole program on up to three simulated Pockets. Time runs in steps of a
 * quarter microsecond; the port, the lines and the wireless adapters are
 * modelled level by level, so a wrong order of register writes shows here.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ucontext.h>
#include <unistd.h>

#define T(us) ((uint64_t)((us) * 4))
enum { NONE, GBA, CROSSED, NO_SD, NO_CLOCK, ADAPTER };

/* link_gba.v with CABLE=1 */
typedef struct {
    uint8_t enable, armed, rx, started, so, master, use_sd, send_sd, sck, sck_f;
    int left, div;
    uint32_t shift;
    int in_si, in_sd, in_sck;           /* levels at the pins */
} port_t;

/* What the documentation says about the adapter */
typedef struct {
    int fitted, needs_reset, deaf_to_ready;
    int late, was_so;                   /* late: it takes SO after the core has let go of the last bit */
    uint64_t sd_high, sd_low_since, t;
    int logged, step, was_sck, bits, ready, si;
    uint32_t in, out, prev_gba, prev_own;
    int st, cmd, len, got; uint32_t arg[32];
    int nans, sent; uint32_t ans[40];
    int hosting, searching, connected, slot, host; uint16_t id;     /* radio */
    uint32_t bc[6], tx[24], txlen, rx[24]; int rxbytes[5];
} rfu_t;

typedef struct {
    port_t p; rfu_t a;
    ucontext_t c; char stack[256 * 1024];
    uint64_t until; int key; char log[65536]; int n;
    int (*app)(int, char **);
} pocket_t;

static pocket_t k[3], *me;
static ucontext_t top;
static uint64_t now;
static int cable, pockets, verbose, ok, failed;

static void spend(double us) { me->until = now + T(us); swapcontext(&me->c, &top); }

uint32_t link_rd(int reg)
{
    port_t *p = &me->p;
    uint32_t v;

    spend(0.25);
    if (reg == 0)
        return p->enable | p->master << 2 | p->use_sd << 3 | !p->armed << 4 | p->rx << 5 | 3u << 8 |
               (uint32_t)p->in_si << 10 | (uint32_t)p->in_sd << 11 | (uint32_t)p->left << 16;
    v = p->shift;
    p->rx = 0;
    return v;
}
void link_wr(int reg, uint32_t v)
{
    port_t *p = &me->p;

    spend(0.25);
    if (reg == 0) {
        p->enable = (v & 3) == 1;
        p->master = p->use_sd = p->send_sd = 0;
        if (v & 2) {
            p->armed = p->rx = 0; p->so = 1; p->left = 0;
        } else {
            p->master = v >> 2 & 1; p->use_sd = v >> 3 & 1; p->send_sd = v >> 4 & 1;
        }
    } else if (reg == 1 && p->enable && !p->armed) {
        p->shift = v; p->armed = 1; p->started = p->rx = 0; p->left = 32; p->so = 0; p->div = 0;
    }
}
uint32_t time_us(void) { spend(0.25); return (uint32_t)(now / 4) + 0xFFF00000u; }      /* wraps soon */
int pad(void) { int r = me->key; me->key = 0; spend(5); return r; }
void say(const char *f, ...)
{
    va_list v;
    va_start(v, f);
    int n = vsnprintf(me->log + me->n, sizeof(me->log) - (size_t)me->n, f, v);
    va_end(v);
    if (verbose) printf("[%d] %s", (int)(me - k), me->log + me->n);
    me->n += n;
    if (me->n > 60000) me->n = 0;
    spend(300);
}

static void port_step(port_t *p)
{
    if (!p->armed || !p->master) { p->sck = 1; p->div = 0; }
    else if (++p->div == 8) { p->sck = !p->sck; p->div = 0; }       /* 2 us */
    int c = p->master ? p->sck : p->in_sck;
    if (p->armed && p->sck_f && !c) { p->so = p->shift >> 31; p->started = 1; }
    if (p->armed && !p->sck_f && c && p->started) {
        p->shift = p->shift << 1 | (uint32_t)(p->use_sd ? p->in_sd : p->in_si);
        if (--p->left == 0) { p->armed = 0; p->rx = 1; p->so = 1; }
    }
    p->sck_f = (uint8_t)c;
}

/* ---- adapter ---- */

static void answer(rfu_t *a, int cmd, const uint32_t *w, int n)
{
    a->ans[0] = 0x99660000u | (uint32_t)n << 8 | (uint32_t)cmd;
    for (int i = 0; i < n; i++) a->ans[i + 1] = w[i];
    a->nans = n + 1;
    a->sent = 0;
}
static void refuse(rfu_t *a) { uint32_t one = 1; answer(a, 0xEE, &one, 1); }

static void command(rfu_t *a)
{
    uint32_t w[40]; int n = 0;

    switch (a->cmd) {
    case 0x10: case 0x17: break;
    case 0x12: w[n++] = 0x00830117; break;
    case 0x16: memcpy(a->bc, a->arg, sizeof(a->bc)); break;
    case 0x19: a->hosting = 1; a->id = (uint16_t)rand() | 1; a->t = now; break;
    case 0x1a:
        if (!a->hosting || now - a->t < T(900)) { refuse(a); return; }
        for (int i = 0; i < pockets; i++)
            if (k[i].a.connected && k[i].a.host == a->id) w[n++] = (uint32_t)k[i].a.slot << 16 | k[i].a.id;
        break;
    case 0x1c: if (a->hosting) { refuse(a); return; } a->searching = 1; a->t = now; break;
    case 0x1d: case 0x1e:
        if (!a->searching) { refuse(a); return; }
        for (int i = 0; i < pockets; i++)
            if (k[i].a.hosting && now - a->t > T(100000)) {
                int used = 0;
                for (int j = 0; j < pockets; j++) used += k[j].a.connected && k[j].a.host == k[i].a.id;
                w[n++] = (uint32_t)used << 16 | k[i].a.id;
                for (int j = 0; j < 6; j++) w[n++] = k[i].a.bc[j];
            }
        if (a->cmd == 0x1e) a->searching = 0;
        break;
    case 0x1f: a->host = (int)a->arg[0]; a->t = now; break;
    case 0x20: case 0x21:
        if (a->cmd == 0x20 && now - a->t < T(200000)) { w[n++] = 0x01000000; break; }
        if (!a->connected) {
            a->slot = 0;
            for (int j = 0; j < pockets; j++) a->slot += k[j].a.connected && k[j].a.host == a->host;
            a->connected = 1; a->id = (uint16_t)rand() | 1;
        }
        w[n++] = (uint32_t)a->slot << 16 | a->id;
        break;
    case 0x24:
        if (!a->hosting && !a->connected) { refuse(a); return; }
        a->txlen = a->hosting ? a->arg[0] & 127 : a->arg[0] >> (8 + 5 * a->slot) & 31;
        if (a->txlen > (a->hosting ? 87u : 16u) || (int)(a->txlen + 3) / 4 != a->len - 1) { a->txlen = 0; break; }
        memcpy(a->tx, a->arg + 1, a->txlen);
        if (a->hosting)
            for (int i = 0; i < pockets; i++) {
                rfu_t *c = &k[i].a;
                if (!c->connected || c->host != a->id) continue;
                memcpy(c->rx, a->tx, a->txlen); c->rxbytes[4] = (int)a->txlen;
                if (c->txlen) { memcpy(a->rx + 4 * c->slot, c->tx, c->txlen); a->rxbytes[c->slot] = (int)c->txlen; c->txlen = 0; }
            }
        break;
    case 0x26:
        if (a->hosting) {
            uint8_t b[64]; int l = 0; w[0] = 0;
            for (int c = 0; c < 4; c++) {
                memcpy(b + l, a->rx + 4 * c, (size_t)a->rxbytes[c]);
                l += a->rxbytes[c]; w[0] |= (uint32_t)a->rxbytes[c] << (8 + 5 * c); a->rxbytes[c] = 0;
            }
            if (l) { memcpy(w + 1, b, (size_t)l); n = 1 + (l + 3) / 4; }
        } else if (a->rxbytes[4]) {
            w[0] = (uint32_t)a->rxbytes[4]; memcpy(w + 1, a->rx, 88); n = 1 + (a->rxbytes[4] + 3) / 4; a->rxbytes[4] = 0;
        }
        break;
    case 0x3d: a->logged = 0; a->needs_reset = 1; break;
    default: refuse(a); return;
    }
    answer(a, a->cmd | 0x80, w, n);
}

static void got_word(rfu_t *a)
{
    static const uint16_t part[5] = { 0x494E, 0x544E, 0x4E45, 0x4F44, 0x8001 };
    uint32_t w = a->in;

    a->out = 0;
    if (!a->logged) {
        if (a->needs_reset) return;
        /* its own data moves on with the GBA's, once the high half matches */
        for (int i = 0; i < 5; i++)
            if ((w & 0xFFFF) == part[i] && i <= a->step + 1) a->step = i;
        if ((w & 0xFFFF) == 0x8001 && w >> 16 == (uint32_t)(uint16_t)~0x4F44) { a->logged = 1; a->st = 0; a->nans = 0; a->out = 0x80000000u; return; }
        uint32_t nxt = part[a->step];
        /* the second word of a pair: the next pair follows */
        if (w >> 16 == (uint32_t)(uint16_t)~part[a->step] && a->step < 4) nxt = part[a->step + 1];
        a->out = nxt << 16 | (~w & 0xFFFF);
        return;
    }
    a->ready = 1; a->t = a->t;
    a->out = 0x80000000u;
    if (a->nans) {                      /* it hands out its answer */
        if (a->sent < a->nans) a->out = a->ans[a->sent++];
        else a->nans = 0;
        if (a->nans) return;
    }
    if (a->st == 0) {
        if (w >> 16 != 0x9966) return;
        a->cmd = w & 0xFF; a->len = w >> 8 & 0xFF; a->got = 0; a->st = 1;
    } else
        a->arg[a->got++ & 31] = w;
    if (a->got == a->len) {
        a->st = 0;
        command(a);
        a->out = a->ans[a->sent++];
    }
}

static uint64_t ready_at[3];
static void adapter_step(int i)
{
    rfu_t *a = &k[i].a; port_t *p = &k[i].p;
    int sck = p->enable && p->master ? p->sck : 1, so = p->enable ? p->so : 1;
    int sd = p->enable && p->use_sd && p->send_sd && p->armed && p->started ? p->so : 0;

    if (sd) { a->sd_high++; a->sd_low_since = 0; }
    else if (++a->sd_low_since > T(10)) {
        if (a->sd_high > T(40000)) {
            int f = a->fitted, d = a->deaf_to_ready, l = a->late;
            memset(a, 0, sizeof(*a)); a->fitted = f; a->deaf_to_ready = d; a->late = l; a->was_sck = 1; a->sd_low_since = T(20);
        }
        a->sd_high = 0;
    }
    if (a->sd_high > T(1000)) { a->si = 0; a->bits = 0; a->was_sck = sck; return; }
    if (a->was_sck && !sck) {
        if (a->ready && a->ready < 4) a->ready = 0;
        a->si = a->out >> (31 - a->bits) & 1;
    }
    if (!a->was_sck && sck) {
        a->in = a->in << 1 | (uint32_t)(a->late ? so : a->was_so);
        if (++a->bits == 32) { a->bits = 0; ready_at[i] = now; got_word(a); }
    }
    a->was_sck = sck; a->was_so = so;
    if (!a->bits && !a->ready && now - ready_at[i] == T(1)) a->si = 0;
    if (a->bits || !a->logged || !a->ready) return;
    if (a->deaf_to_ready) { a->ready = 0; return; }
    switch (a->ready) {                 /* SO low, SI high, SO high, SI low */
    case 1: if (now - ready_at[i] == T(1)) a->si = 0;
        if (!so && now - ready_at[i] > T(3)) { a->si = 1; a->ready = 2; } break;
    case 2: if (so) { a->ready = 3; ready_at[i] = now; } break;
    case 3: if (now - ready_at[i] > T(20)) { a->si = 0; a->ready = 0; } break;
    }
    if (a->ready && now - ready_at[i] > T(800)) { a->ready = 0; a->si = 0; }
}

/* ---- */

static void lines(void)
{
    static int float_sck = 1;

    for (int i = 0; i < pockets; i++) {
        port_t *p = &k[i].p;
        p->in_si = p->in_sd = p->in_sck = 1;
        if (cable == ADAPTER) {
            adapter_step(i);
            p->in_si = k[i].a.fitted ? k[i].a.si : 0; p->in_sd = 0;
        }
    }
    if (cable == NONE || cable == ADAPTER) return;
    port_t *a = &k[0].p, *b = &k[1].p;
    int sa = a->enable && a->use_sd && a->send_sd && a->armed && a->started;
    int sb = b->enable && b->use_sd && b->send_sd && b->armed && b->started;
    if (cable == GBA || cable == NO_CLOCK) a->in_sd = b->in_sd = sa ? a->so : sb ? b->so : 1;
    if (cable != NO_CLOCK) {
        float_sck = a->enable && a->master ? a->sck : b->enable && b->master ? b->sck : 1;
        a->in_sck = b->in_sck = float_sck;
    }
    b->in_si = a->enable ? a->so : 1;
    a->in_si = cable == CROSSED || cable == NO_SD ? (b->enable ? b->so : 1) : 0;
}

static void entry(void) { char *v[] = { "linktest", 0 }; me->app(1, v); }

static void start(int kind, int n)
{
    cable = kind; pockets = n; now = 0;
    for (int i = 0; i < n; i++) {
        char f[64], cmd[160];
        memset(&k[i], 0, sizeof(k[i]));
        static int copy;
        snprintf(f, sizeof(f), "/tmp/linktest_app_%d_%d.so", (int)getpid(), copy++);
        snprintf(cmd, sizeof(cmd), "cp /tmp/linktest_app.so %s", f);
        if (system(cmd)) exit(2);
        void *h = dlmopen(LM_ID_BASE, f, RTLD_NOW | RTLD_LOCAL);
        if (!h) { puts(dlerror()); exit(2); }
        remove(f);
        k[i].app = (int (*)(int, char **))dlsym(h, "app_main");
        k[i].p.so = k[i].p.sck = k[i].p.sck_f = 1;
        k[i].a.needs_reset = 1; k[i].a.fitted = 1; k[i].a.was_sck = 1;
        getcontext(&k[i].c);
        k[i].c.uc_stack.ss_sp = k[i].stack; k[i].c.uc_stack.ss_size = sizeof(k[i].stack); k[i].c.uc_link = &top;
        makecontext(&k[i].c, entry, 0);
    }
}
static void run(double s)
{
    for (uint64_t end = now + T(s * 1e6); now < end; now++) {
        lines();
        for (int i = 0; i < pockets; i++) port_step(&k[i].p);
        for (int i = 0; i < pockets; i++)
            if (k[i].until <= now) { me = &k[i]; swapcontext(&top, &me->c); }
    }
}
static void has(int i, const char *what)
{
    if (strstr(k[i].log, what)) ok++;
    else { failed++; printf("FAIL: cable %d, Pocket %d: no \"%s\" in\n%s\n", cable, i, what, k[i].log); }
}

int main(int argc, char **argv)
{
    static const struct { int kind; const char *a, *b; } c[] = {
        { GBA, "this is plug 1", "this is plug 2" }, { CROSSED, "crossed", "crossed" }, { NO_SD, "crossed", "crossed" },
    };
    int part = argc > 1 ? atoi(argv[1]) : 0;

    verbose = argc > 2;
    if (part == 2) goto adapter;
    for (unsigned i = 0; i < 3; i++)
        for (int first = 0; first < 2; first++) {
            start(c[i].kind, 2);
            run(0.1); k[first].key = 1; run(4);
            has(0, c[i].a); has(1, c[i].b); has(0, "Take a photo"); has(1, "Take a photo");
        }
    start(NO_CLOCK, 2); run(0.1); k[0].key = 1; run(4); has(1, "No clock");
    start(NONE, 2);     run(0.1); k[0].key = 1; run(7); has(0, "Nothing came back");

    if (part == 1) goto end;
adapter:
    start(ADAPTER, 3);
    run(0.1); k[0].key = 4; run(0.5); k[1].key = 8; run(0.7); k[2].key = 8; run(5);
    has(0, "IT ANSWERS"); has(0, "CONNECTED: 2 others"); has(0, "Pl. 2: "); has(0, "Pl. 3: ");
    has(1, "CONNECTED as player"); has(2, "CONNECTED as player"); has(1, "packets/s from the host");
    for (int i = 0; i < 3; i++) if (strstr(k[i].log, " bad\n")) { failed++; printf("FAIL: bad data\n"); }
    char *p = strstr(k[0].log, "Pl. 2"); if (p) printf("%.60s\n", p);
    k[0].key = 2; run(0.3); has(0, "wireless adapter, first Pocket");

    start(ADAPTER, 1); k[0].a.fitted = 0; k[0].a.deaf_to_ready = 1;
    run(0.1); k[0].key = 4; run(3); has(0, "No wireless adapter that works");
    start(ADAPTER, 1); k[0].a.deaf_to_ready = 1;
    run(0.1); k[0].key = 4; run(4); has(0, "Works only without ready signals"); has(0, "Waiting for others");
    start(ADAPTER, 1); k[0].a.late = 1;
    run(0.1); k[0].key = 4; run(3); has(0, "last bit"); has(0, "No wireless adapter that works");
end:
    printf("=== Results: %d passed, %d failed ===\n", ok, failed);
    return failed != 0;
}
