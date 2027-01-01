// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
/* The OS's driver (hal/chislink.c) and this firmware, both with their real code, on one wire: a model of link_gba.v that
 * sees every edge. The Pocket, the firmware's tasks and the world outside each have a clock of their own, and the one
 * that is behind goes on, so they meet at any moment. Times are assumptions where no ChisLink told them: see below. */
#include <stdio.h>
#include <stdlib.h>
#include <ucontext.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <sys/socket.h>
#include "chip.h"
#include "pocketlink.h"
#include "radio.h"
#include "hal/chislink.h"
#include "of_input_types.h"

/* Nanoseconds */
#define PIN_NS     40           /* the ESP32 sets or reads a pin */
#define ISR_IN_NS  5000         /* the Pocket: from the interrupt to the driver, with its own short way in */
#define ISR_OUT_NS 3000
#define REG_NS     200          /* a register of the link port */
#define SWITCH_NS  15000        /* the ESP32: a task wakes up */
#define SERVER_US  3000

/* ------------------------------------------------------------------- clocks */
struct fake_task { ucontext_t c; uint64_t t; volatile unsigned notified; const char *name; };
enum { POCKET, LINK, WORKER, LISTEN, SEARCH, WORLD, TASKS };
static struct fake_task tasks[TASKS], *me;
static ucontext_t home;
static bool over;
static int critical;
static struct { unsigned hiccup, flip, slow_ns; bool old, search; } how;        /* one in n; 0 never */
static unsigned one_in(unsigned n) { return n && (unsigned)rand() % n == 0; }

static void pocket_interrupts(void);
static void pass(uint64_t ns)
{
    struct fake_task *next = &tasks[0], *was = me;

    if (me == &tasks[LINK] && !critical && one_in(how.hiccup)) ns += (uint64_t)(rand() % 200) * 1000;  /* Wi-Fi's interrupts */
    me->t += ns;
    for (int i = 1; i < TASKS; i++) if (tasks[i].t < next->t) next = &tasks[i];
    now = (unsigned)(next->t / 1000);
    if (over) { me = 0; swapcontext(&was->c, &home); }
    if (next != me) { me = next; swapcontext(&was->c, &next->c); }
    now = (unsigned)(me->t / 1000);
    if (me == &tasks[POCKET]) pocket_interrupts();
}
static void spend(uint64_t ns)
{
    if (me == &tasks[POCKET]) for (; ns > 1000; ns -= 1000) pass(1000);         /* an interrupt does not wait */
    pass(ns);
}
void fake_critical(int more) { critical += more; }
TaskHandle_t xTaskGetCurrentTaskHandle(void) { return me; }
void xTaskNotifyGive(TaskHandle_t t) { t->notified++; }
uint32_t ulTaskNotifyTake(int clear, uint32_t ms)
{
    uint64_t until = me->t + ms * 1000000ull;
    unsigned n;
    if (!me->notified) { while (!me->notified && me->t < until) spend(5000); if (me->notified) spend(SWITCH_NS); }
    n = me->notified;
    me->notified = 0;
    return n;
}
void vTaskDelay(uint32_t ms) { spend(ms * 1000000ull); }
SemaphoreHandle_t xSemaphoreCreateBinary(void) { return calloc(1, sizeof(int)); }
SemaphoreHandle_t xSemaphoreCreateMutex(void) { SemaphoreHandle_t s = xSemaphoreCreateBinary(); *s = 1; return s; }
void xSemaphoreGive(SemaphoreHandle_t s) { *s = 1; }
int xSemaphoreTake(SemaphoreHandle_t s, uint32_t ms)
{
    uint64_t until = me->t + ms * 1000000ull;
    while (!*s && me->t < until) spend(20000);
    if (!*s) return 0;
    *s = 0;
    return 1;
}

/* ----------------------------------------------------------------- the wire */
static struct { bool enable, armed, rx_ready, started, so; int left; uint32_t shift; } port = { .so = true };
static bool si, sck = true;
gpio_dev_t GPIO;
static void (*pin_isr)(void *);
static bool pin_on, pin_latched;
static int pin_type;
static unsigned long words, cut_short;

static bool so(void) { return !port.enable || port.so; }
static void pin_changed(bool before)
{
    if (!before && so() && pin_type == GPIO_INTR_POSEDGE) pin_latched = true;
    if (pin_on && (pin_type == GPIO_INTR_LOW_LEVEL ? !so() : pin_latched)) pin_isr(0);
}
#define CHANGE(x) do { bool b_ = so(); x; pin_changed(b_); } while (0)
void gpio_ll_set_level(gpio_dev_t *g, int pin, uint32_t level)
{
    spend(PIN_NS);
    if (pin == 2) { si = level; return; }
    if (pin || (bool)level == sck) return;
    sck = level;
    if (!port.armed) return;
    if (!sck) {
        port.started = true;
        CHANGE(port.so = port.shift >> 31);
    } else if (port.started) {
        port.shift = port.shift << 1 | (si ^ one_in(how.flip));
        if (!--port.left) {
            words++;
            if (how.old && port.shift == (CLP_CAP_NET | CLP_CAP_BLE | PUSH_CAP)) port.shift &= ~PUSH_CAP;
            CHANGE((port.armed = false, port.rx_ready = true, port.so = true));
        }
    }
}
int gpio_ll_get_level(gpio_dev_t *g, int pin) { spend(PIN_NS); return so(); }
void gpio_ll_intr_disable(gpio_dev_t *g, int pin) { pin_on = false; }
void gpio_intr_disable(int pin) { spend(500); pin_on = false; }
void gpio_intr_enable(int pin) { spend(500); pin_on = true; pin_latched = false; pin_changed(so()); }
void gpio_set_intr_type(int pin, int type) { spend(500); pin_type = type; }
void gpio_isr_handler_add(int pin, void (*isr)(void *), void *arg) { pin_isr = isr; }
int64_t esp_timer_get_time(void) { spend(300); return (int64_t)(me->t / 1000); }
uint32_t esp_cpu_get_cycle_count(void) { spend(20); return (uint32_t)(me->t * 160 / 1000); }
void esp_rom_delay_us(uint32_t us) { spend(us * 1000); }

/* --------------------------------------------------------------- the Pocket */
static void (*isr)(uint32_t);
static uint32_t ie = 8;
static bool held;
static uint64_t tick_at, isr_ns;
static unsigned long irqs;

static void pocket_interrupts(void)
{
    static bool within;
    if (within || !ie) return;
    within = true;
    ie = 0;
    if (port.enable && port.rx_ready && isr) {
        uint64_t from = me->t;
        irqs++;
        spend(ISR_IN_NS);
        port.rx_ready = false;
        isr(port.shift);
        spend(ISR_OUT_NS);
        isr_ns += me->t - from;
    }
    if (me->t - tick_at >= (held ? 1000000u : 16667000u)) { tick_at = me->t; chislink_tick(); }
    ie = 8;
    within = false;
}
uint32_t *link_reset(void)
{
    static uint32_t written;
    spend(REG_NS + (how.slow_ns ? (unsigned)rand() % how.slow_ns : 0));
    if (port.armed && port.started) cut_short++;
    CHANGE((port.enable = true, port.armed = port.rx_ready = false, port.so = true, port.left = 0));
    return &written;
}
void link_give(uint32_t w)
{
    spend(REG_NS);
    if (port.armed) return;
    CHANGE((port.shift = w, port.armed = true, port.started = false, port.rx_ready = false, port.left = 32, port.so = false));
}
uint32_t link_status(void)
{
    spend(REG_NS);
    return 0x100u | port.enable | (uint32_t)!port.armed << 4 | (uint32_t)port.rx_ready << 5 | (uint32_t)port.left << 16;
}
uint32_t of_timer_get_us(void) { spend(300); return (uint32_t)(me->t / 1000); }
uint32_t irq_off(void) { uint32_t w = ie; ie = 0; return w; }
void irq_restore(uint32_t w) { ie = w; }
void of_os_timer_hold(void) { held = true; }
void of_irq_register_link_rx(void (*cb)(uint32_t)) { isr = cb; }

/* ---------------------------------------------------------------- the world */
bool joined = true;
conf_t conf = { .there = true, .ssid = "Home" };
void wifi_start(void) { }
void wifi_bluetooth_on(bool yes) { }
bool wifi_on(void) { return true; }
bool wifi_wanted(void) { return wifi_on(); }
bool wifi_most;
void wifi_mostly(bool yes) { wifi_most = yes; }
void wifi_state(wifi_state_t *s) { *s = (wifi_state_t){ .started = true, .on = true, .ip = 0x7F000001, .gateway = 0x7F000002 }; }
int wifi_scan(uint32_t first, uint32_t max, cmd_t *c) { return CLP_STATUS_BUSY; }

typedef struct { double sum, worst; unsigned n; double all[20000]; } stat_t;
static stat_t pad_s, down_s, up_s;
static void note(stat_t *s, uint64_t ns) { double us = ns / 1000.0; if (s->n < 20000) s->all[s->n] = us; s->sum += us; s->n++; if (us > s->worst) s->worst = us; }
static int by_size(const void *a, const void *b) { double d = *(const double *)a - *(const double *)b; return d < 0 ? -1 : d > 0; }
static void tell(const char *what, stat_t *s)
{
    if (!s->n) { printf("    %-34s none\n", what); return; }
    qsort(s->all, s->n < 20000 ? s->n : 20000, sizeof(double), by_size);
    printf("    %-34s mean %5.2f  99 in 100 under %5.2f  worst %5.2f ms  (%u)\n", what, s->sum / s->n / 1000,
           s->all[(s->n < 20000 ? s->n : 20000) * 99 / 100] / 1000, s->worst / 1000, s->n);
}

typedef struct { uint64_t at; uint32_t number, size; } mark_t;   /* at the start of every packet */
static struct { unsigned down_gap_us, down_size, burst; bool toggle; } play;
static int server = -1;
static struct sockaddr_in player;
static bool player_there;
static unsigned served, server_got;
static uint64_t button_at;                      /* when the ChisLink got the last change */

static void world(void)
{
    static uint8_t b[1500];
    uint64_t next = 0;
    unsigned seen = 0;
    for (;;) {
        socklen_t len = sizeof(player);
        int n;
        spend(20000);
        radio();
        if (reports != seen) {                  /* the next report has the button changed */
            seen = reports;
            if (play.toggle) { button_at = me->t; report_buttons ^= 1; }
        }
        while ((n = recvfrom(server, b, sizeof(b), 0, (void *)&player, &len)) > 0) {
            mark_t m;
            memcpy(&m, b, sizeof(m));
            player_there = true;
            server_got++;
            for (int i = sizeof(m); i < n; i++) if (b[i] != (uint8_t)(m.number + i)) { printf("a packet to the server changed\n"); exit(1); }
            if (m.at) note(&up_s, me->t - m.at);
        }
        if (play.down_gap_us && player_there && me->t >= next) {
            next = me->t + play.down_gap_us * 1000ull + (uint64_t)(rand() % 2000) * 1000;
            for (unsigned k = 0; k < play.burst; k++) {
                mark_t m = { me->t, served++, play.down_size };
                memcpy(b, &m, sizeof(m));
                for (unsigned i = sizeof(m); i < play.down_size; i++) b[i] = (uint8_t)(m.number + i);
                sendto(server, b, play.down_size, 0, (void *)&player, len);
            }
        }
    }
}
/* lwIP's select, with time as it passes here */
int fake_select(int n, fd_set *r, void *w, void *e, struct timeval *t)
{
    uint64_t until = me->t + (uint64_t)t->tv_sec * 1000000000 + (uint64_t)t->tv_usec * 1000;
    fd_set want = *r;
    for (;;) {
        struct timeval none = { 0, 0 };
        int k;
        *r = want;
        k = select(n, r, 0, 0, &none);
        if (k || me->t >= until) { if (k) spend(SWITCH_NS); return k; }
        spend(20000);
    }
}

/* ----------------------------------------------------------------- the game */
static int fails, checks;
#define CHECK(x) do { checks++; if (!(x)) { fails++; printf("FAIL line %d: %s\n", __LINE__, #x); } } while (0)
static struct { uint32_t want_a; unsigned got, sent, sends, last, disorder; int sock; } game;
static chislink_pad_t pad;

/* What a game does, but it looks all the time: so the numbers are the driver's, not those of a frame rate. */
static void game_look(void)
{
    static uint8_t b[1500];
    static uint64_t counted;
    uint32_t ip; uint16_t p;
    int n;

    if (chislink_pad_read(&pad) && play.toggle && (pad.buttons & OF_BTN_A) != game.want_a) {
        game.want_a = pad.buttons & OF_BTN_A;
        if (report_at * 1000ull != counted) note(&pad_s, me->t - report_at * 1000ull);
        counted = report_at * 1000ull;
    }
    while (game.sock > 0 && (n = chislink_udp_recv(game.sock, &ip, &p, b, sizeof(b))) > 0) {
        mark_t m;
        memcpy(&m, b, sizeof(m));
        CHECK((uint32_t)n == m.size && ip == 0x7F000003 && p == 27910);
        for (int i = sizeof(m); i < n; i++) if (b[i] != (uint8_t)(m.number + i)) { CHECK(!"a packet changed"); break; }
        if (game.got && m.number <= game.last) game.disorder++;
        game.last = m.number;
        game.got++;
        note(&down_s, me->t - m.at);
    }
}
static void game_send(unsigned size)
{
    static uint8_t b[1500];
    mark_t m = { me->t, game.sends++, size };
    memcpy(b, &m, sizeof(m));
    for (unsigned i = sizeof(m); i < size; i++) b[i] = (uint8_t)(m.number + i);
    if (chislink_udp_send(game.sock, 0x7F000003, 27910, b, size) == (int)size) game.sent++;
}
static void run(unsigned ms, unsigned send_size, unsigned send_gap_us)
{
    uint64_t end = me->t + ms * 1000000ull, next = me->t;
    while (me->t < end) {
        if (send_size && me->t >= next) { next += send_gap_us * 1000ull; game_send(send_size); }
        game_look();
        spend(50000);
    }
}
static bool wait_for_all(unsigned ms)
{
    for (uint64_t end = me->t + ms * 1000000ull; me->t < end; spend(1000000))
        if (chislink_wifi(1, 0) == OF_WIFI_ON && chislink_pad_read(&pad)) return true;
    return false;
}
static void clear(void)
{
    static const stat_t none;
    pad_s = down_s = up_s = none;
    words = irqs = 0; isr_ns = 0;
    game.got = game.sent = game.disorder = 0; served = server_got = 0;
}
static void measure(const char *what, unsigned up, unsigned up_gap, unsigned down, unsigned down_gap, unsigned burst)
{
    uint64_t t0 = me->t;
    double s;
    struct of_wifi_info w0, w1;

    play.toggle = true; play.down_size = down; play.burst = burst;
    chislink_wifi(1, &w0);
    clear();
    play.down_gap_us = down ? down_gap : 0;
    run(10000, up, up_gap);
    chislink_wifi(1, &w1);
    s = (me->t - t0) / 1e9;
    printf("  %s\n", what);
    tell("report to driver", &pad_s);
    if (up) tell("packet to Wi-Fi", &up_s);
    if (down) tell("packet from Wi-Fi to game", &down_s);
    printf("    %.0f interrupts a second, %.2f %% of the time\n", irqs / s, isr_ns / 1e7 / s);
    CHECK(pad_s.n > (how.old ? 500 : 800) && w1.losses == w0.losses);
    play.down_gap_us = 0;
    run(100, 0, 0);
    CHECK(game.got == served && server_got == game.sent && !game.disorder);
}
static void open_it(void)
{
    chislink_start();
    CHECK(wait_for_all(20000));
    game.sock = chislink_udp_open(0);
    CHECK(game.sock > 0);
    game_send(40);                              /* the server learns where we are */
    run(500, 0, 0);
}

/* A gamepad is switched on during an online game, at any moment: how long until the game has it? */
static int search_ms = 100;
static void search_test(void)
{
    static double t[400];
    int n = 50;
    unsigned long at;

    cfg.adv_ms = search_ms; cfg.lost = 50; play.toggle = false; play.down_size = 200; play.burst = 1; play.down_gap_us = 50000;
    for (int i = 0; i < n; i++) {
        cfg.nopad = 1; radio_hang_up(); run(11000 + (unsigned)rand() % 1500, 60, 16667);        /* gone for longer than GONE_MS */
        heard_us = longest_us = 0;
        if (!i) { run(20000, 60, 16667); printf("  searching during a game: %.1f %% of the time, at most %u ms at once\n", heard_us / 2e5, longest_us / 1000); CHECK(heard_us > 200000 && heard_us < 1400000 && longest_us < 60000); }
        cfg.nopad = 0; at = now;
        for (int k = 0; k < 900 && !chislink_pad_read(&pad); k++) run(100, 60, 16667);
        CHECK(chislink_pad_read(&pad));
        t[i] = (now - at) / 1e6;
    }
    qsort(t, (size_t)n, sizeof(*t), by_size);
    printf("  gamepad speaks every %d ms: median %.1f s, 90 in 100 within %.1f, worst of %d %.1f s\n", search_ms, t[n / 2], t[n * 9 / 10], n, t[n - 1]);
    for (int i = 0; i < 20; i++) {                      /* it drops out and comes right back */
        run(3000, 60, 16667); radio_hang_up(); at = now;
        for (int k = 0; k < 900 && (k < 3 || !chislink_pad_read(&pad)); k++) run(100, 60, 16667);
        t[i] = (now - at) / 1e6;
    }
    qsort(t, 20, sizeof(*t), by_size);
    printf("  drops out and comes right back: median %.1f s, worst of 20 %.1f s\n", t[10], t[19]);
    play.down_gap_us = 0; run(100, 0, 0);
    CHECK(game.got == served && server_got == game.sent && !game.disorder);
    cfg.nopad = 1; radio_hang_up(); run(15000, 0, 0); heard_us = longest_us = 0; run(10000, 0, 0);
    cfg.nopad = 0; run(300, 0, 0);
    printf("  no game any more: searching %.1f %% of the time\n", heard_us / 1e5);
}

static void console(void)
{
    struct of_wifi_info w;
    unsigned was;

    printf("- %s\n", how.old ? "question and answer, as before" : "pushing");
    open_it();
    if (how.search) { clear(); search_test(); goto end; }
    run(2000, 0, 0); CHECK(wifi_most);
    measure("controller alone", 0, 0, 0, 0, 0);
    measure("a game: 60 packets of 60 bytes out, 20 of 200 in, a second", 60, 16667, 200, 48000, 1);
    measure("much: 60 of 100 out, 40 of 1400 in", 100, 16667, 1400, 24000, 1);
    measure("bursts of 6 packets of 600", 60, 16667, 600, 99000, 6);
    if (how.old) goto end;

    printf("- the ChisLink is interrupted at any moment\n");
    how.hiccup = 1000; clear(); play.down_size = 300; play.down_gap_us = 14000; play.burst = 1;
    run(8000, 80, 10000); play.down_gap_us = 0; run(500, 0, 0); how.hiccup = 0;
    chislink_wifi(1, &w); CHECK(w.losses == 0 && game.got == served && server_got == game.sent && served > 400);
    printf("  %u of %u in, %u of %u out, lost %u times\n", game.got, served, server_got, game.sent, w.losses);

    printf("- both begin at the same moment: the console takes its idle word back while the ChisLink says one\n");
    clear(); cut_short = 0; how.slow_ns = 10000; play.down_size = 40; play.down_gap_us = 1000;
    run(12000, 40, 3000); play.down_gap_us = 0; run(100, 0, 0); how.slow_ns = 0;
    chislink_wifi(1, &w); CHECK(w.losses == 0 && game.got == served && server_got == game.sent && cut_short > 5 && !game.disorder);
    printf("  %lu times, %u of %u in, %u of %u out\n", cut_short, game.got, served, server_got, game.sent);

    printf("- the game takes nothing for two seconds: packets wait, none twice\n");
    clear(); play.down_size = 100; play.down_gap_us = 100000;
    spend(1000000000); spend(400000000); run(100, 0, 0); play.down_gap_us = 0; run(100, 0, 0);
    printf("  %u of %u, %u in disorder\n", game.got, served, game.disorder);
    CHECK(served >= 12 && game.got == served && !game.disorder);

    printf("- interrupts off for 20 ms again and again\n");
    clear(); play.down_gap_us = 7000;
    for (int i = 0; i < 100; i++) { ie = 0; spend(20000000); ie = 8; run(15 + (unsigned)i % 7, 60, 4000); }
    play.down_gap_us = 0; run(300, 0, 0);
    chislink_wifi(1, &w); CHECK(w.losses == 0 && game.got + 30 >= served && server_got == game.sent);

    printf("- one bit in 60000 is wrong\n");
    clear(); how.flip = 60000; play.down_gap_us = 20000;
    run(20000, 60, 16667); how.flip = 0; play.down_gap_us = 0; run(1500, 0, 0);
    chislink_wifi(1, &w); was = w.losses;
    printf("  started over %u times, %u of %u in, %u of %u out\n", w.losses, game.got, served, server_got, game.sent);
    CHECK(w.losses > 3 && !game.disorder && game.got * 10 > served * 8 && server_got * 10 > game.sent * 8);
    clear(); play.down_gap_us = 20000; run(3000, 60, 16667); play.down_gap_us = 0; run(100, 0, 0);
    chislink_wifi(1, &w); CHECK(w.losses == was && game.got == served && server_got == game.sent && pad_s.n > 200);

    printf("- the controller goes away and comes back\n");
    radio_hang_up(); play.toggle = false; report_buttons = 0; run(200, 0, 0); CHECK(!chislink_pad_read(&pad));
    CHECK(wait_for_all(20000)); clear(); play.toggle = true; run(1000, 0, 0); CHECK(pad_s.n > 60);

    printf("- while one is connected, packets go on\n");
    radio_hang_up(); clear(); play.down_gap_us = 20000; run(4000, 60, 16667); play.down_gap_us = 0; run(100, 0, 0);
    CHECK(game.got == served && server_got == game.sent && down_s.worst < 15000); tell("packet from Wi-Fi to game", &down_s);
    CHECK(wait_for_all(20000));

    printf("- a game closes its socket and opens another, with packets on their way\n");
    for (int i = 0; i < 20; i++) {
        play.down_size = 700; play.burst = 6; play.down_gap_us = 3000; run(60 + (unsigned)rand() % 20, 60, 5000);
        chislink_udp_close(game.sock);
        game.sock = chislink_udp_open(0);
        CHECK(game.sock > 0);
        play.down_gap_us = 0; player_there = false; run(100, 60, 16667);         /* old ones may still come */
        clear(); play.down_size = 200; play.burst = 1; play.down_gap_us = 20000; run(500, 60, 16667); play.down_gap_us = 0; run(100, 0, 0);
        CHECK(game.got == served && served > 15 && server_got == game.sent);
    }
    printf("- the next game, again and again, in the middle of anything\n");
    for (int i = 0; i < 12; i++) {
        play.down_size = 1400; play.down_gap_us = 3000; run(50, 1000, 2000);
        spend((uint64_t)(rand() % 3000) * 1000);
        chislink_stop(); play.down_gap_us = 0; player_there = false; held = false; spend(3000000);
        open_it(); clear(); game.disorder = 0;
        run(300, 0, 0); play.down_size = 200; play.down_gap_us = 20000; run(500, 60, 16667); play.down_gap_us = 0; run(100, 0, 0);
        CHECK(game.got == served && server_got == game.sent && net_open_sockets() == 1 && pad_s.n > 20);
    }
    printf("- then one that knows only the old way\n");
    chislink_stop(); how.old = true; held = false; player_there = false; open_it(); clear();
    play.down_size = 200; play.down_gap_us = 20000; run(1000, 60, 16667); play.down_gap_us = 0; run(200, 0, 0);
    CHECK(!push_on() && game.got == served && server_got == game.sent && pad_s.n > 50);
end:
    over = true;
    spend(1);
}

static void start(int i, const char *name, void (*f)(void))
{
    getcontext(&tasks[i].c);
    tasks[i].c.uc_stack.ss_sp = malloc(1 << 18);
    tasks[i].c.uc_stack.ss_size = 1 << 18;
    tasks[i].c.uc_link = &home;
    tasks[i].name = name;
    makecontext(&tasks[i].c, f, 0);
}
static void worker_main(void) { push_worker(0); }
static void listen_main(void) { net_listen(0); }
static void search_main(void) { ble_search(0); }

int main(int argc, char **argv)
{
    struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(27910), .sin_addr.s_addr = htonl(0x7F000003) };

    how.old = argc > 1 && !strcmp(argv[1], "old");
    how.search = argc > 1 && !strcmp(argv[1], "search");
    if (how.search && argc > 3) search_ms = atoi(argv[3]);
    srand(argc > 2 ? (unsigned)atoi(argv[2]) : 1);
    cfg.needs = 3;
    server = socket(AF_INET, SOCK_DGRAM, 0);
    if (bind(server, (void *)&a, sizeof(a))) { perror("bind"); return 1; }
    fcntl(server, F_SETFL, O_NONBLOCK);
    start(POCKET, "pocket", console);
    start(LINK, "link", link_run);
    start(WORKER, "worker", worker_main);
    start(LISTEN, "listen", listen_main);
    start(SEARCH, "search", search_main);
    start(WORLD, "world", world);
    me = &tasks[LINK];                          /* the ChisLink is there first */
    tasks[POCKET].t = 1000000;
    swapcontext(&home, &me->c);
    printf("=== Results: %d passed, %d failed ===\n", checks - fails, fails);
    return fails != 0;
}
