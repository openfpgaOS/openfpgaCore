//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------
/* A link block, a ChisLink, a controller and an echo server, written from
 * chislink/proto.h.  It shows that the driver is right, not that the real
 * things behave like this. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "host_test.h"
#include "chislink.h"
#include "chislink/proto.h"
#include "of_input_types.h"

#ifndef SEED
#define SEED 1u
#endif

/* The machine: every look at the clock takes 1 us. */
static struct {
    int noport, empty, noble, needs, bonded, connect_us, refuse_net;
    int shy;                    /* no Wi-Fi: 1 while a controller is there, 2 ever, 3 once Bluetooth was used */
    int drop;                   /* it forgets every n-th command */
    int late;                   /* 60 NOPs before one in n answers, at random: with every
                                 * n-th it depends on the order of commands whose they are */
    int error;                  /* it answers every n-th command with an error word */
    int nowifi;                 /* never, and it says so */
    int deaf_us;                /* the first look at the Wi-Fi takes this long */
    int pause;                  /* 30 ms in the middle of long answers, 400 ms before every 50th */
    int old_news;               /* tells of a disconnect that is long over */
    int slow;                   /* 130 ms between words until it was greeted */
} cfg;
static uint32_t now, due, rx, words, commands, held, tick_at, in_isr, ie = 8;
static uint32_t irqs;
static void (*isr)(uint32_t);
static uint32_t in[600], out[600], nin, nout, pout;

/* The ChisLink */
static int scanning, connected, encrypted, described, on, kind, hung, pad_away, connects;
static int ble_used; static uint32_t dropped;
static uint32_t last_report, report_gap, report_seq, scans;
static uint8_t report[16];
static struct { uint8_t data[1500]; uint32_t len, from, ip, port, at; } echo[64];
static uint32_t echo_in, echo_out, net_socks, status_asked, sent_seen;

static int one_in(int n)
{
    static uint32_t r = SEED;
    r = r * 1103515245u + 12345u;
    return (r >> 16) % (uint32_t)n == 0;
}

static void step(uint32_t us)
{
    static int nested;
    now += us;
    if (nested || in_isr || !ie) return;
    nested = 1;
    if (due && (int32_t)(now - due) >= 0 && isr) {
        due = 0; in_isr = 1; ie = 0; irqs++;
        isr(rx);
        ie = 8; in_isr = 0;
    }
    if (now - tick_at >= (held ? 1000u : 16667u)) {
        tick_at = now; in_isr = 1; ie = 0;
        chislink_tick();
        ie = 8; in_isr = 0;
    }
    nested = 0;
}
uint32_t of_timer_get_us(void) { step(1); return now; }
uint32_t irq_off(void) { uint32_t w = ie; ie = 0; return w; }
void irq_restore(uint32_t w) { ie = w; }
void of_os_timer_hold(void) { held = 1; }
void of_irq_register_link_rx(void (*cb)(uint32_t)) { isr = cb; }
static void run(uint32_t us) { for (uint32_t t = now; now - t < us; ) step(5); }

static void answer(const clp_header_t *q, uint8_t status, const void *p, uint32_t len)
{
    memset(out, 0, sizeof(out));
    out[0] = clp_make_word(CLP_TYPE_RESPONSE, q->channel, q->opcode, status);
    out[1] = len;
    out[2] = clp_make_seq_flags(q->seq, 0);
    if (len) memcpy(out + 4, p, len);
    nout = 4 + (len + 3) / 4; pout = 0;
}
static void refuse(const clp_header_t *q, uint8_t status)       /* the short form */
{
    out[0] = clp_make_word(CLP_TYPE_ACK, q->channel, q->opcode, status);
    nout = 1; pout = 0;
}
static void event(const clp_header_t *q, uint8_t type, uint32_t attr, const void *d, uint32_t len)
{
    uint8_t e[64] = { type, (uint8_t)-50, 1, (uint8_t)len, (uint8_t)attr, (uint8_t)(attr >> 8), 3, 4, 5, 6 };
    memcpy(e + 12, d, len); answer(q, 0, e, 12 + len);
}
static uint32_t ble(const clp_header_t *q)
{
    static const uint8_t tv[] = { 2, 1, 6, 5, 9, 'T', 'V', '1', '2' };
    static const uint8_t adv[] = { 2, 1, 6, 3, 0x19, 0xC4, 3, 6, 0xFF, 6, 0, 3, 0, 0x80, 3, 3, 0x12, 0x18 };
    uint32_t r[140] = {0}; const uint32_t *a = in + 4; const uint8_t *b = (const uint8_t *)a;

    switch (q->opcode) {
    case CLP_BLE_SECURITY_CONFIG: kind = b[1] & CLP_BLE_SECURITY_SC ? 2 : 1; answer(q, 0, 0, 0); return 0;
    case CLP_BLE_SCAN_START: if (connected) { puts("scan while connected"); exit(1); }
        if ((a[1] || a[2]) && (a[1] > 0x4000 || a[2] < 4 || a[2] > a[1])) { puts("bad scan rhythm"); exit(1); }
        scanning = 1; scans++; answer(q, 0, 0, 0); return 0;
    case CLP_BLE_SCAN_STOP: scanning = 0; answer(q, 0, 0, 0); return 0;
    case CLP_BLE_CONNECT:
        if (scanning || a[0] != (1u | 0u << 8 | 3u << 16 | 4u << 24) || a[1] != (5u | 6u << 8 | 1u << 16)) { puts("bad connect"); exit(1); }
        connects++; connected = 1; encrypted = described = on = hung = 0; r[0] = 1; answer(q, 0, r, 4); return (uint32_t)cfg.connect_us;
    case CLP_BLE_DISCONNECT: connected = on = 0; answer(q, 0, 0, 0); return 0;
    case CLP_BLE_PAIR:
        if (cfg.needs & kind || cfg.bonded) { encrypted = 1; cfg.bonded = 1; } else hung = 1;
        answer(q, 0, 0, 0); return 0;
    case CLP_BLE_CONN_UPDATE: if (a[0] != 1 || a[1] != (9 | 9 << 16) || a[2] != 300 << 16) break;
        report_gap = 11250; answer(q, 0, 0, 0); return 0;
    case CLP_BLE_CONN_INFO:
        if (a[0] != 1 || !connected) { refuse(q, CLP_STATUS_NOT_FOUND); return 0; }
        r[0] = (uint32_t)(1 | encrypted << 1); answer(q, 0, r, 32); return 0;
    case CLP_BLE_GATT_FIND_SERVICE: if (a[2] != 0x1812) break;
        r[0] = 20 | 60 << 16; r[1] = 0x1812; answer(q, 0, r, 8); return 30000;
    case CLP_BLE_GATT_FIND_CHR:
        if (a[2] == 0x2A4B) { r[0] = 24 | 25 << 16; r[1] = 2; }
        else if ((a[1] & 0xffff) <= 30) { r[0] = 30 | 31 << 16; r[1] = 8; }     /* rumble: write only */
        else if ((a[1] & 0xffff) <= 33) { r[0] = 33 | 34 << 16; r[1] = 0x12; }
        else { refuse(q, CLP_STATUS_NOT_FOUND); return 0; }
        r[2] = a[2]; answer(q, 0, r, 12); return 30000;
    case CLP_BLE_GATT_FIND_DESC:
        if (a[1] != (34u | 60u << 16) || a[2] != 0x2902) { refuse(q, CLP_STATUS_NOT_FOUND); return 0; }
        r[0] = 35; r[1] = 0x2902; answer(q, 0, r, 8); return 30000;
    case CLP_BLE_GATT_READ_LONG: described = a[1] == 25; answer(q, 0, r, 283); return 60000;
    case CLP_BLE_GATT_READ: answer(q, 0, r, 16); return 15000;
    case CLP_BLE_GATT_WRITE: if (q->length != 10 || a[1] != 35 || a[2] != 1) break;
        r[0] = 2; answer(q, 0, r, 4); return 15000;
    case CLP_BLE_GATT_NOTIFY: if (a[1] != 34 || a[2] != 1) break;
        on = described && encrypted; answer(q, 0, 0, 0); return 0;
    case CLP_BLE_EVENT_NEXT:
        if (hung) { hung = 0; connected = on = 0; event(q, CLP_BLE_EVENT_DISCONNECT, 1, r, 0); return 0; }
        if (scanning && now - last_report > 30000) {
            last_report = now; report_seq++;
            if (report_seq & 1) event(q, CLP_BLE_EVENT_SCAN_RESULT, 9, tv, sizeof(tv));
            else if (pad_away) event(q, CLP_BLE_EVENT_NONE, 0, r, 0);
            else event(q, CLP_BLE_EVENT_SCAN_RESULT, 1, adv, sizeof(adv));
            return 0;
        }
        if (cfg.old_news && connected) { cfg.old_news--; event(q, CLP_BLE_EVENT_DISCONNECT, 1, r, 0); return 0; }
        if (on && now - last_report >= report_gap) { last_report = now; event(q, CLP_BLE_EVENT_GATT_DATA, 34, report, 16); return 0; }
        event(q, CLP_BLE_EVENT_NONE, 0, r, 0); return 0;
    }
    refuse(q, CLP_STATUS_UNSUPPORTED); return 0;
}
/* Returns how long the ChisLink works on it. */
static uint32_t do_command(void)
{
    clp_header_t h = { .channel = clp_word_channel(in[0]), .opcode = clp_word_opcode(in[0]), .length = in[1], .seq = clp_seq_from_word(in[2]) };
    uint32_t r[400] = {0}; const uint32_t *a = in + 4;

    commands++;
    if (h.channel == CLP_CH_CONTROL) { r[0] = CLP_CAP_NET | (cfg.noble ? 0 : CLP_CAP_BLE); answer(&h, 0, r, 16); return 0; }
    if (h.channel == CLP_CH_BLE) { ble_used = 1; return ble(&h); }
    switch (h.opcode) {
    case CLP_NET_STATUS:
        if (cfg.nowifi) { r[0] = CLP_NET_STATUS_FLAG_DISABLED; answer(&h, 0, r, 60); return 0; }
        if (cfg.shy == 3 && ble_used && status_asked < 4) { r[14] = 201; answer(&h, 0, r, 60); return 0; }
        if (cfg.shy != 2 && !(a[0] & CLP_NET_STATUS_CONNECT_IF_NEEDED) && status_asked < 4) { answer(&h, 0, r, 60); return 0; }
        if ((a[0] & CLP_NET_STATUS_CONNECT_IF_NEEDED) && (connected || scanning)) { puts("Wi-Fi asked beside a controller"); exit(1); }
        if (cfg.shy == 2 || (cfg.shy && (connected || scanning))) { r[14] = 201; answer(&h, 0, r, 60); return 0; }
        if (++status_asked > 3) { r[0] = CLP_NET_STATUS_FLAG_CONNECTED; r[2] = 0xC0A80105; r[3] = 0xC0A80101; }
        answer(&h, 0, r, 60); return status_asked == 1 ? (uint32_t)cfg.deaf_us : 0;
    case CLP_NET_OPEN: case CLP_NET_BIND:
        if (cfg.refuse_net) { refuse(&h, CLP_STATUS_BUSY); return 0; }
        r[0] = 70 + net_socks++; answer(&h, 0, r, 4); return 2000;
    case CLP_NET_CLOSE: answer(&h, 0, 0, 0); return 0;
    case CLP_NET_RESOLVE:
        if (strcmp((const char *)(a + 1), "host.example")) { refuse(&h, CLP_STATUS_NOT_FOUND); return 0; }
        r[0] = 0x0A000001; answer(&h, 0, r, 4); return 200000;
    case CLP_NET_SENDTO: {
        uint32_t i = echo_in++ % 64;
        echo[i].len = h.length - 12; echo[i].from = a[0]; echo[i].ip = a[1]; echo[i].port = a[2]; echo[i].at = now;
        memcpy(echo[i].data, a + 3, echo[i].len); sent_seen++;
        r[0] = echo[i].len; answer(&h, 0, r, 4); return 0; }
    case CLP_NET_RECVFROM: {
        uint32_t i = echo_out % 64;
        if (echo_in == echo_out || echo[i].from != a[0] || now - echo[i].at < 3000) { answer(&h, 0, 0, 0); return 0; }
        echo_out++;
        r[0] = echo[i].ip; r[1] = echo[i].port; memcpy(r + 2, echo[i].data, echo[i].len);
        answer(&h, 0, r, 8 + echo[i].len); return 0; }
    }
    refuse(&h, CLP_STATUS_UNSUPPORTED); return 0;
}
uint32_t link_status(void)
{
    if (cfg.noport) return 0;
    return 0x101u | (due && (int32_t)(now - due) >= 0 ? 0x20u : 0);
}
void link_give(uint32_t w)
{
    uint32_t slow = 0;
    words++;
    if (cfg.empty) return;
    rx = pout < nout ? out[pout++] : clp_make_word(CLP_TYPE_NOP, 0, 0, 0);
    if (nin || (clp_word_version(w) == CLP_VERSION && clp_word_type(w) == CLP_TYPE_COMMAND)) {
        in[nin++] = w;
        if (nin >= 4 && nin == 4 + (in[1] + 3) / 4) { if (cfg.drop && commands && ++dropped % (uint32_t)cfg.drop == 0) nout = pout = 0; else if (cfg.error && commands && ++dropped % (uint32_t)cfg.error == 0) { out[0] = clp_make_word(CLP_TYPE_ERROR, 0, 0, 2); nout = 1; pout = 0; } else { slow = do_command(); if (cfg.late && one_in(cfg.late) && nout) { memmove(out + 60, out, nout * 4); memset(out, 0, 240); nout += 60; } } nin = 0; }
    }
    if (cfg.pause && nout > 12 && pout == 9) slow += 30000;
    if (cfg.pause && nout && pout == 1 && commands % 50 == 0) slow += 400000;
    if (commands && pout == nout) cfg.slow = 0;
    due = now + 83 + slow + (cfg.slow ? 130000 : 0);
}
uint32_t *link_reset(void) { static uint32_t ctrl; due = 0; return &ctrl; }

static int fails, checks;
#define CHECK(x) do { checks++; if (!(x)) { fails++; printf("FAIL line %d: %s\n", __LINE__, #x); } } while (0)
static chislink_pad_t p;
static void scene(const char *name)
{
    printf("- %s\n", name);
    chislink_stop();
    memset(&cfg, 0, sizeof(cfg)); cfg.needs = 3; cfg.connect_us = 150000;
    due = nin = nout = pout = words = commands = held = irqs = 0;
    scanning = connected = encrypted = on = hung = pad_away = connects = 0;
    report_gap = 50000; echo_in = echo_out = net_socks = status_asked = sent_seen = scans = 0;
    ble_used = 0; memset(report, 0, 16);
    report[1] = report[3] = report[5] = report[7] = 0x80;
    chislink_pad_read(&p);
}
static int wait_pad(uint32_t us) { for (uint32_t t = now; now - t < us; run(1000)) if (chislink_pad_read(&p)) return 1; return 0; }
static int wait_wifi(void) { for (int i = 0; i < 5000; i++) { if (chislink_wifi(1, 0) == OF_WIFI_ON) return 1; run(1000); } return 0; }

/* Packets to the echo server and back for us; the worst time there and back,
 * and how late a button gets through at worst. */
static void traffic(int s, uint32_t us, uint32_t size, uint32_t *n, uint32_t *back, uint32_t *worst, uint32_t *pad_worst, uint32_t gap)
{
    static uint8_t d[1400], e[1400];
    uint32_t t0 = now, sent = 0, ip, at[256], pressed_at = now, want = 0; uint16_t port;
    *n = *back = *worst = *pad_worst = 0;
    while (now - t0 < us) {
        if (now - sent > gap) {
            sent = now; at[*n & 255] = now;
            for (uint32_t i = 0; i < size; i++) d[i] = (uint8_t)(*n + i);
            CHECK(chislink_udp_send(s, 0x0A000001, 27910, d, size) == (int)size || gap == 40000);
            ++*n;
        }
        for (int r; (r = chislink_udp_recv(s, &ip, &port, e, sizeof(e))) > 0; ) {
            CHECK(r == (int)size && ip == 0x0A000001 && port == 27910);
            for (int i = 1; i < r; i++) if (e[i] != (uint8_t)(e[0] + i)) { CHECK(!"packet changed"); break; }
            if (now - at[e[0]] > *worst) *worst = now - at[e[0]];
            ++*back;
        }
        if (on) {
            chislink_pad_read(&p);
            if ((p.buttons & OF_BTN_A) == want && now - pressed_at > 60000) {
                want ^= OF_BTN_A; report[13] = want ? 1 : 0; pressed_at = now;
            } else if ((p.buttons & OF_BTN_A) != want && now - pressed_at > *pad_worst) *pad_worst = now - pressed_at;
        }
        run(500);
    }
}

int main(void)
{
    uint32_t n, back, worst, pw; uint8_t b[1500]; uint32_t ip; uint16_t port; struct of_wifi_info w;

    scene("a core without the port");
    cfg.noport = 1; chislink_start(); run(3000000);
    CHECK(words == 0 && !chislink_pad_read(&p) && chislink_wifi(1, &w) == OF_WIFI_UNSUPPORTED && !chislink_stop());
    CHECK(chislink_udp_open(0) == -1 && chislink_udp_send(1, 1, 1, b, 1) == -1 && chislink_udp_recv(1, 0, 0, b, 1) == -1);

    scene("nothing plugged in");
    cfg.empty = 1; chislink_start(); run(20000000);
    CHECK(words <= 21 && words >= 15 && irqs == 0 && !held && !chislink_heard());
    CHECK(!chislink_pad_read(&p) && chislink_wifi(1, &w) == OF_WIFI_NO_ADAPTER && chislink_udp_open(0) == -1);
    cfg.empty = 0; CHECK(wait_pad(5000000));                     /* plugged in later */

    scene("it was just switched on and leaves long pauses");
    cfg.slow = 1; commands = 0; chislink_start(); CHECK(!chislink_heard()); CHECK(wait_pad(10000000)); CHECK(chislink_heard()); chislink_wifi(0, &w); CHECK(w.losses == 0);

    scene("a new controller");
    chislink_start(); CHECK(wait_pad(5000000)); CHECK(connects == 1);
    run(50000); chislink_pad_read(&p); CHECK(!p.buttons && !p.lx && !p.ly && !p.rx && !p.ry && !p.lt && !p.rt);
    report[0] = report[1] = 0xff; report[2] = report[3] = 0; report[9] = 3; report[8] = 0xff; report[10] = 200;
    report[12] = 8; report[13] = 0x41; report[14] = 0x24;
    run(50000); CHECK(chislink_pad_read(&p));
    CHECK(p.lx == 32767 && p.ly == -32768 && !p.rx && p.lt == 32736 && p.rt == 6400);
    CHECK(p.buttons == (OF_BTN_UP | OF_BTN_LEFT | OF_BTN_A | OF_BTN_L1 | OF_BTN_L2 | OF_BTN_SELECT | OF_BTN_L3));
    CHECK(p.pressed == p.buttons && !p.released);
    chislink_pad_read(&p); CHECK(p.buttons && !p.pressed);
    memset(report + 8, 0, 8); run(20000); report[13] = 2; run(20000); report[13] = 0; run(20000);
    chislink_pad_read(&p); CHECK(!p.buttons && (p.pressed & OF_BTN_B) && (p.released & OF_BTN_B) && (p.released & OF_BTN_A));
    chislink_wifi(0, &w); CHECK(w.state == OF_WIFI_ON && (w.pad & 1) && w.pad >> 16 > 5 && status_asked == 4);
    { uint32_t i0 = irqs, t0 = now; run(10000000); printf("  controller alone: %u interrupts a second\n", (irqs - i0) / ((now - t0) / 1000000)); }

    printf("- it goes away and comes back\n");
    report[13] = 1; run(50000); hung = 1; pad_away = 1; run(100000);
    CHECK(chislink_pad_read(&p) && !p.buttons && (p.released & OF_BTN_A)); CHECK(!chislink_pad_read(&p));
    run(5000000); CHECK(!chislink_pad_read(&p)); pad_away = 0; CHECK(wait_pad(5000000));

    printf("- the next game starts, it is still connected\n");
    n = (uint32_t)connects; chislink_stop(); CHECK(!chislink_pad_read(&p) || !p.buttons); held = 0; chislink_start();
    CHECK(wait_pad(3000000) && connects == (int)n);

    scene("a controller that wants the simple kind"); cfg.needs = 1; chislink_start(); CHECK(wait_pad(10000000) && connects == 2);
    scene("somebody else's controller"); cfg.needs = 0; chislink_start(); CHECK(!wait_pad(55000000)); CHECK(connects == 4);
    scene("a ChisLink without Bluetooth"); cfg.noble = 1; chislink_start(); CHECK(!wait_pad(3000000)); CHECK(wait_wifi());

    scene("network without a controller");
    pad_away = 1; chislink_start(); CHECK(chislink_udp_open(0) == -1); CHECK(wait_wifi());
    chislink_wifi(1, &w); CHECK(w.ip == 0xC0A80105 && w.gateway == 0xC0A80101);
    CHECK(chislink_resolve("host.example", &ip) == 0 && ip == 0x0A000001); CHECK(chislink_resolve("no.example", &ip) == -1);
    memset(b, 'x', 200); b[200] = 0; CHECK(chislink_resolve((char *)b, &ip) == -1);
    int s = chislink_udp_open(0), s2 = chislink_udp_open(27910);
    CHECK(s == 1 && s2 == 2 && chislink_udp_open(1) == -1);
    traffic(s, 5000000, 60, &n, &back, &worst, &pw, 16667);
    CHECK(n > 290 && back + 2 >= n); printf("  %u of %u packets back, worst %u us\n", back, n, worst);
    traffic(s2, 6000000, 1400, &n, &back, &worst, &pw, 90000); CHECK(n > 60 && back + 2 >= n);
    printf("  full size: %u of %u back, worst %u us\n", back, n, worst);
    traffic(s2, 6000000, 1400, &n, &back, &worst, &pw, 40000);
    printf("  twice what fits: %u of %u back\n", back, n); CHECK(back > 50); run(500000); echo_out = echo_in;
    CHECK(chislink_udp_send(s, 1, 1, b, 1401) == -1 && chislink_udp_send(s, 1, 1, b, 0) == -1 && chislink_udp_send(3, 1, 1, b, 1) == -1);
    for (n = 0; chislink_udp_send(s, 1, 1, b, 1400) == 1400; n++) { } CHECK(n >= 7 && n <= 9);
    n = sent_seen; chislink_udp_close(s); CHECK(sent_seen >= n + 7); CHECK(chislink_udp_recv(s, 0, 0, b, 1) == -1);
    CHECK(chislink_udp_open(0) == 1); echo_out = echo_in;
    chislink_udp_send(1, 7, 8, "hello", 5); run(30000); n = 0;
    for (int i = 0; i < 100 && !n; i++, run(1000)) n = (uint32_t)chislink_udp_recv(1, &ip, &port, b, 3);
    CHECK(n == 3 && !memcmp(b, "hel", 3) && ip == 7 && port == 8);
    cfg.refuse_net = 1; chislink_udp_close(1); CHECK(chislink_udp_open(0) == -1);

    scene("both");
    chislink_start(); CHECK(wait_wifi()); s = chislink_udp_open(0); CHECK(wait_pad(5000000));
    traffic(s, 10000000, 200, &n, &back, &worst, &pw, 16667);
    CHECK(n > 570 && back + 2 >= n && worst < 40000 && pw < 40000);
    printf("  %u of %u packets back, worst %u us; a button takes %u us at worst\n", back, n, worst, pw);
    scene("the Wi-Fi does not come on once Bluetooth was used"); cfg.shy = 3;
    chislink_start(); CHECK(wait_pad(5000000)); CHECK(wait_wifi()); run(100000); CHECK(chislink_pad_read(&p) && connects == 1);
    scene("the Wi-Fi is switched off, a controller"); cfg.nowifi = 1; chislink_start(); CHECK(wait_pad(3000000));
    scene("both, and it pauses in long answers"); cfg.pause = 1;
    chislink_start(); CHECK(wait_pad(5000000)); CHECK(wait_wifi()); CHECK(wait_pad(20000000)); s = chislink_udp_open(0);
    traffic(s, 10000000, 200, &n, &back, &worst, &pw, 100000); CHECK(n > 90 && back + 6 >= n);
    chislink_wifi(1, &w); CHECK(w.losses == 0 && w.lost == 0);
    scene("both, and it forgets every 7th command"); cfg.drop = 7;
    chislink_start(); CHECK(wait_wifi()); CHECK(wait_pad(8000000)); s = chislink_udp_open(0); CHECK(s > 0);
    traffic(s, 10000000, 200, &n, &back, &worst, &pw, 16667); CHECK(n > 570 && back + 3 >= n && pw < 60000);
    chislink_wifi(1, &w); CHECK(w.losses == 0 && w.slips > 100 && connects == 1);
    printf("  %u of %u packets back, worst %u us; a button takes %u us at worst; %u said again\n", back, n, worst, pw, w.slips);
    scene("both, and it answers every 5th command with an error"); cfg.error = 5;
    chislink_start(); CHECK(wait_wifi()); CHECK(wait_pad(8000000)); s = chislink_udp_open(0); CHECK(s > 0);
    traffic(s, 10000000, 200, &n, &back, &worst, &pw, 16667); CHECK(n > 570 && back + 3 >= n && pw < 60000);
    chislink_wifi(1, &w); CHECK(w.losses == 0 && w.slips > 100 && w.odd >> 24 && connects == 1);
    scene("both, and one in 9 answers is late"); cfg.late = 9;
    chislink_start(); CHECK(wait_wifi()); CHECK(wait_pad(8000000)); s = chislink_udp_open(0); CHECK(s > 0);
    traffic(s, 10000000, 200, &n, &back, &worst, &pw, 16667); CHECK(n > 570 && back + 30 >= n && pw < 60000);
    chislink_wifi(1, &w); CHECK(w.losses == 0 && w.slips > 100 && connects == 1);
    printf("  %u of %u back, button %u us\n", back, n, pw);
    scene("news of an old disconnect"); cfg.old_news = 1;
    chislink_start(); CHECK(wait_pad(5000000) && connects == 1);
    cfg.old_news = 1; run(200000); report[13] = 1; run(100000); CHECK(chislink_pad_read(&p) && (p.buttons & OF_BTN_A) && connects == 1);
    scene("no Wi-Fi while a controller is there"); cfg.shy = 2;
    chislink_start(); CHECK(wait_pad(35000000)); cfg.shy = 1; run(20000000); CHECK(connects == 1);
    { uint32_t t0 = now; while (chislink_wifi(1, &w) != OF_WIFI_ON && now - t0 < 60000000) run(5000);
      CHECK(w.state == OF_WIFI_ON); printf("  Wi-Fi on after %u ms", (now - t0) / 1000);
      CHECK(wait_pad(5000000)); printf(", controller back after %u ms\n", (now - t0) / 1000); CHECK(connects == 2 && now - t0 < 12000000); }
    cfg.shy = 0; s = chislink_udp_open(0); CHECK(s > 0);
    traffic(s, 5000000, 60, &n, &back, &worst, &pw, 16667); CHECK(back + 2 >= n && pw < 40000);

    scene("no Wi-Fi at all, and a controller"); cfg.shy = 2;
    chislink_start(); CHECK(wait_pad(35000000));
    { uint32_t t0 = now; while (now - t0 < 60000000) { chislink_wifi(1, &w); run(5000); }
      CHECK(w.state == OF_WIFI_JOINING && w.error == 201 && (w.pad & 1) && connects == 2 && w.losses == 0); }
    run(3000000); cfg.shy = 0; CHECK(wait_wifi()); CHECK(wait_pad(5000000) && connects == 3);

    scene("the ChisLink is deaf for 20 s while it joins"); cfg.deaf_us = 20000000;
    chislink_start(); CHECK(wait_pad(25000000));
    { uint32_t t0 = now; while (chislink_wifi(1, &w) != OF_WIFI_ON && now - t0 < 60000000) run(5000);
      CHECK(w.state == OF_WIFI_ON && w.losses == 0); CHECK(wait_pad(8000000)); }

    scene("both"); chislink_start(); CHECK(wait_wifi()); s = chislink_udp_open(0); CHECK(wait_pad(5000000));
    printf("- both, and interrupts off for 20 ms again and again\n");
    chislink_wifi(1, &w); n = w.losses; report[13] = 1; run(50000);
    for (int i = 0; i < 200; i++) { chislink_udp_send(s, 5, 5, b, 300); while (chislink_udp_recv(s, 0, 0, b, 1400) > 0) { }
        ie = 0; now += 20000; ie = 8; run(13000 + (uint32_t)i * 37); chislink_pad_read(&p); if (!(p.buttons & OF_BTN_A)) { CHECK(!"button let go"); break; } }
    chislink_wifi(1, &w); printf("  lost the ChisLink %u times\n", w.losses - n); CHECK(connects == 1);
    run(500000); while (chislink_udp_recv(s, 0, 0, b, 1400) > 0) run(20000);
    traffic(s, 3000000, 60, &n, &back, &worst, &pw, 16667); CHECK(back + 3 >= n);

    printf("- the ChisLink is pulled out and plugged in\n");
    cfg.empty = 1; due = 0; run(3000000); CHECK(!chislink_pad_read(&p) || !p.buttons);
    chislink_wifi(1, &w); CHECK(w.state == OF_WIFI_NO_ADAPTER); CHECK(chislink_udp_send(s, 1, 1, b, 9) == 0);
    cfg.empty = 0; nin = nout = pout = 0; connected = encrypted = on = scanning = 0; status_asked = 0;
    CHECK(wait_wifi()); run(3000000); CHECK(chislink_pad_read(&p) && connects == 2);
    chislink_udp_close(s); CHECK(chislink_udp_open(0) >= 1);

    printf("- somebody else takes the port\n");
    CHECK(chislink_stop() == 1 && !isr && chislink_stop() == 0); n = words; run(1000000); chislink_pad_read(&p); CHECK(words == n && !p.buttons && !chislink_pad_read(&p));

    printf("=== Results: %d passed, %d failed ===\n", checks - fails, fails);
    return fails != 0;
}
