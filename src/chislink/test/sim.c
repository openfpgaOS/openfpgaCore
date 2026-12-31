// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
/* The console's test program (chislinkpad) talks to this firmware, word by word: its real protocol, socket and
 * Bluetooth code, with a pretend NimBLE, controller, Wi-Fi and network around it. It shows that the two understand
 * each other; the radios, the link's timing and the memory only show on a ChisLink. */
#include <stdio.h>
#include <stdlib.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <sys/socket.h>
#include "nimble.h"
#include "pocketlink.h"

int run_test(void);

static struct { int nopad, needs, hangup, late_wifi, no_wifi, noserver, slow; } cfg;
static unsigned now;

/* --------------------------------------------------------------------- link */
static uint32_t next_word, rxw;
static int ready;
static int server_fd = -1, router_fd = -1;
static void network(void);
static void radio(void);

unsigned time_us(void) { return now += 1; }
int pressed_a(void) { return 0; }
uint32_t link_rd(int reg)
{
    if (reg == 2) { ready = 0; return rxw; }
    return 0x100u | (ready ? 0x20u : 0);
}
void link_wr(int reg, uint32_t v)
{
    if (reg == 0 && (v & 2)) ready = 0;
    if (reg != 1) return;
    now += 40;
    rxw = next_word;
    ready = 1;
    next_word = clp_word_in(v);
    network();
    radio();
}

/* ------------------------------------------------------- Wi-Fi and network */
static bool joined, bluetooth;
void wifi_start(void) { }
void wifi_bluetooth_on(bool yes) { bluetooth = yes; }
bool wifi_on(void) { return joined = !cfg.no_wifi && now > (cfg.late_wifi ? 9000000u : 0); }
void wifi_state(wifi_state_t *s)
{
    *s = (wifi_state_t){ .started = true, .on = wifi_on(), .attempts = 1, .rssi = -60, .error = joined ? 0 : 201 };
    if (joined) { s->ip = 0x7F000001; s->gateway = 0x7F000002; }
}
int wifi_scan(uint32_t first, uint32_t max, cmd_t *c) { put32(c, 0); put32(c, 0); return CLP_STATUS_OK; }
static int serve(uint32_t ip, uint16_t port)
{
    struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(ip) };
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (bind(fd, (void *)&a, sizeof(a))) { perror("bind"); exit(1); }
    fcntl(fd, F_SETFL, O_NONBLOCK);
    return fd;
}
static void network(void)
{
    static unsigned turn;
    char b[600];
    struct sockaddr_in a;
    socklen_t len = sizeof(a);
    int fd = ++turn & 1 ? server_fd : router_fd, n = recvfrom(fd, b, sizeof(b), 0, (void *)&a, &len);
    if (n > 0 && !(cfg.noserver && fd == server_fd)) sendto(fd, b, (size_t)n, 0, (void *)&a, len);
}

/* ------------------------------------------- pretend NimBLE and controller */
struct ble_hs_cfg ble_hs_cfg;
static ble_gap_event_fn *gap;
static ble_gap_event_fn *connecting;
static void *connect_arg;
static unsigned connect_at;
static int scanning, connected, encrypted, described, on, dropped, adv, bonded;
static unsigned last_adv, last_report, interval;
static const ble_addr_t pad_addr = { 0, { 1, 2, 3, 4, 5, 6 } };
static void (*job)(void);           /* what a GATT command started */
static ble_gatt_disc_svc_fn *svc_cb; static ble_gatt_chr_fn *chr_cb; static ble_gatt_dsc_fn *dsc_cb; static ble_gatt_attr_fn *attr_cb;
static void *job_arg; static uint16_t job_from, job_uuid, job_attr;
static const struct ble_gatt_error good = { 0, 0 }, over = { BLE_HS_EDONE, 0 };

static void drop(int reason)
{
    struct ble_gap_event e = { .type = BLE_GAP_EVENT_DISCONNECT, .disconnect.reason = reason };
    if (!connected) return;
    connected = encrypted = on = described = 0;
    gap(&e, 0);
}
static void radio(void)
{
    static const uint8_t other[] = { 2, 1, 6, 5, 9, 'T', 'V', '1', '2' };
    static const uint8_t mine[] = { 2, 1, 6, 3, 0x19, 0xC4, 3, 6, 0xFF, 6, 0, 3, 0, 0x80, 3, 3, 0x12, 0x18 };
    if (scanning && now - last_adv > 20000) {
        struct ble_gap_event e = { .type = BLE_GAP_EVENT_DISC };
        int pad = !cfg.nopad && ++adv % 5 == 0 && adv > 30;
        last_adv = now;
        e.disc.rssi = -50; e.disc.addr = pad_addr; if (!pad) e.disc.addr.val[0] = 99;
        e.disc.data = pad ? mine : other; e.disc.length_data = pad ? sizeof(mine) : sizeof(other);
        gap(&e, 0);
    }
    if (connecting && now - connect_at > 300000) {
        struct ble_gap_event e = { .type = BLE_GAP_EVENT_CONNECT, .connect.conn_handle = 0 };
        ble_gap_event_fn *cb = connecting;
        connecting = 0; gap = cb; connected = 1; interval = 50000;
        cb(&e, connect_arg);
    }
    if (job) { void (*j)(void) = job; job = 0; j(); }
    if (cfg.hangup && on && now > 45000000) drop(8);
    if (on && now - last_report > interval) {
        uint8_t d[16] = { 0, 0x80, 0, 0x80, 0, 0x80, 0, 0x80 };
        struct os_mbuf m = { d, 16 };
        struct ble_gap_event e = { .type = BLE_GAP_EVENT_NOTIFY_RX, .notify_rx = { .om = &m, .attr_handle = 34 } };
        last_report = now;
        gap(&e, 0);
    }
}
SemaphoreHandle_t xSemaphoreCreateBinary(void) { return calloc(1, sizeof(int)); }
void xSemaphoreGive(SemaphoreHandle_t s) { *s = 1; }
int xSemaphoreTake(SemaphoreHandle_t s, uint32_t ms)
{
    for (unsigned t0 = now; !*s && now - t0 < ms * 1000; ) { now += 1000; radio(); }
    if (!*s) return 0;
    *s = 0;
    return 1;
}
int ble_store_util_status_rr(void) { return 0; }
int ble_store_util_delete_peer(const ble_addr_t *a) { return 0; }
void ble_store_config_init(void) { }
int ble_hs_util_ensure_addr(int p) { return 0; }
int ble_hs_id_infer_auto(int p, uint8_t *t) { *t = 0; return 0; }
int nimble_port_init(void) { return 0; }
void nimble_port_run(void) { }
void nimble_port_freertos_init(void (*task)(void *)) { ble_hs_cfg.sync_cb(); }
void nimble_port_freertos_deinit(void) { }
int ble_gap_disc(uint8_t own, int32_t ms, const struct ble_gap_disc_params *p, ble_gap_event_fn *cb, void *arg)
{
    if (p->itvl && (p->window > p->itvl || p->window < 4)) { printf("bad search\n"); exit(1); }
    if (joined && (!p->itvl || p->window * 2 > p->itvl)) { printf("greedy search\n"); exit(1); }
    gap = cb; scanning = 1; adv = 0; return 0;
}
int ble_gap_disc_active(void) { return scanning; }
int ble_gap_disc_cancel(void) { scanning = 0; return 0; }
int ble_gap_connect(uint8_t own, const ble_addr_t *a, int32_t ms, const struct ble_gap_conn_params *p, ble_gap_event_fn *cb, void *arg)
{
    if (scanning || connected || memcmp(a->val, pad_addr.val, 6)) { printf("bad connect\n"); exit(1); }
    connecting = cb; connect_arg = arg; connect_at = now; return 0;
}
int ble_gap_conn_active(void) { return connecting != 0; }
int ble_gap_conn_cancel(void) { connecting = 0; return 0; }
int ble_gap_conn_find(uint16_t h, struct ble_gap_conn_desc *d)
{
    if (h || !connected) return BLE_HS_ENOTCONN;
    memset(d, 0, sizeof(*d));
    d->sec_state.encrypted = encrypted; d->sec_state.bonded = bonded; d->conn_itvl = (uint16_t)(interval / 1250);
    d->supervision_timeout = 400; d->peer_id_addr = pad_addr;
    return 0;
}
int ble_gap_conn_find_by_addr(const ble_addr_t *a, struct ble_gap_conn_desc *d) { return ble_gap_conn_find(0, d); }
int ble_gap_conn_rssi(uint16_t h, int8_t *rssi) { *rssi = -50; return 0; }
static void job_drop(void) { drop(dropped); }
int ble_gap_terminate(uint16_t h, uint8_t reason) { dropped = reason; job = job_drop; return h || !connected ? BLE_HS_ENOTCONN : 0; }
int ble_gap_update_params(uint16_t h, const struct ble_gap_upd_params *p) { interval = p->itvl_max * 1250u; return h || !connected; }
static void job_pair(void)
{
    struct ble_gap_event e = { .type = BLE_GAP_EVENT_ENC_CHANGE };
    if (!connected) return;
    if (cfg.needs & (ble_hs_cfg.sm_sc ? 2 : 1)) { encrypted = bonded = 1; gap(&e, 0); }
    else { e.enc_change.status = 5; gap(&e, 0); drop(5); }
}
int ble_gap_security_initiate(uint16_t h) { job = job_pair; return h || !connected ? BLE_HS_ENOTCONN : 0; }
uint16_t ble_att_mtu(uint16_t h) { return 23; }

#define START(j) do { if (h || !connected) return BLE_HS_ENOTCONN; if (!cfg.slow) job = j; job_arg = arg; return 0; } while (0)
static void job_svc(void)
{
    struct ble_gatt_svc s = { .start_handle = 20, .end_handle = 60 };
    if (job_uuid == 0x1812) svc_cb(0, &good, &s, job_arg);
    svc_cb(0, &over, 0, job_arg);
}
int ble_gattc_disc_svc_by_uuid(uint16_t h, const ble_uuid_t *u, ble_gatt_disc_svc_fn *cb, void *arg)
{ svc_cb = cb; job_uuid = ble_uuid_u16(u); START(job_svc); }
static void job_chr(void)
{
    static const struct { uint16_t uuid; struct ble_gatt_chr c; } all[] = {
        { 0x2A4B, { 24, 25, 2, { { 0 } } } }, { 0x2A4D, { 30, 31, 8, { { 0 } } } }, { 0x2A4D, { 33, 34, 0x12, { { 0 } } } } };
    for (int i = 0; i < 3; i++)
        if (all[i].uuid == job_uuid && all[i].c.def_handle >= job_from) chr_cb(0, &good, &all[i].c, job_arg);
    chr_cb(0, &over, 0, job_arg);
}
int ble_gattc_disc_chrs_by_uuid(uint16_t h, uint16_t from, uint16_t to, const ble_uuid_t *u, ble_gatt_chr_fn *cb, void *arg)
{ chr_cb = cb; job_from = from; job_uuid = ble_uuid_u16(u); START(job_chr); }
static void job_dsc(void)
{
    struct ble_gatt_dsc d = { .handle = 35, .uuid.u16 = BLE_UUID16_INIT(0x2902) }, e = { .handle = 36, .uuid.u16 = BLE_UUID16_INIT(0x2908) };
    dsc_cb(0, &good, 34, &d, job_arg); dsc_cb(0, &good, 34, &e, job_arg); dsc_cb(0, &over, 34, 0, job_arg);
}
int ble_gattc_disc_all_dscs(uint16_t h, uint16_t from, uint16_t to, ble_gatt_dsc_fn *cb, void *arg)
{ if (from != 34) { printf("bad descriptor search\n"); exit(1); } dsc_cb = cb; START(job_dsc); }
static const uint8_t map[283] = { 5, 1 };
static void job_read(void)
{
    struct os_mbuf m = { map, 16 }; struct ble_gatt_attr v = { .om = &m };
    attr_cb(0, &good, &v, job_arg);
}
int ble_gattc_read(uint16_t h, uint16_t attr, ble_gatt_attr_fn *cb, void *arg) { attr_cb = cb; START(job_read); }
static void job_long(void)
{
    for (int at = 0; at < 283; at += 22) {
        struct os_mbuf m = { map + at, 283 - at < 22 ? 283 - at : 22 }; struct ble_gatt_attr v = { .offset = (uint16_t)at, .om = &m };
        attr_cb(0, &good, &v, job_arg);
    }
    described |= job_attr == 25;
    attr_cb(0, &over, 0, job_arg);
}
int ble_gattc_read_long(uint16_t h, uint16_t attr, uint16_t at, ble_gatt_attr_fn *cb, void *arg)
{ attr_cb = cb; job_attr = attr; START(job_long); }
static void job_write(void) { on = described && encrypted && job_attr == 35; attr_cb(0, &good, 0, job_arg); }
int ble_gattc_write_flat(uint16_t h, uint16_t attr, const void *d, uint16_t n, ble_gatt_attr_fn *cb, void *arg)
{ attr_cb = cb; job_attr = attr; START(job_write); }

/* ------------------------------------------------------------------- scenes */
static int fails, checks;
#define CHECK(x) do { checks++; if (!(x)) { fails++; printf("FAIL: %s\n", #x); } } while (0)
#define SCENE(name, want, ...) do { memset(&cfg, 0, sizeof(cfg)); typeof(cfg) c_ = { __VA_ARGS__ }; cfg = c_; \
    printf("\n--- %s\n", name); clp_restart(); ble_reset(); radio(); net_reset(); now = last_adv = last_report = 0; next_word = 0x20000000; \
    bonded = 0; int r_ = run_test(); if (r_ != want) printf("result %d, not %d\n", r_, want); CHECK(r_ == want); } while (0)

static uint32_t say(const uint32_t *w, int n) { uint32_t a = 0; for (int i = 0; i < n; i++) a = clp_word_in(w[i]); return a; }

int main(void)
{
    char a[] = "wifi_ssid=My net=1 \r\n", b[] = "wifi_pass=CHISPASS:3b38397b\n", c[] = "# wifi_ssid=x\n", d[] = "wifi_power_save = false\n",
         e[] = "wifi_pass=plain #1\r\n";
    conf_line(a); conf_line(b); conf_line(c); conf_line(d);
    CHECK(!strcmp(conf.ssid, "My net=1 ")); CHECK(!strcmp(conf.pass, "abc!")); CHECK(!conf.saving);
    conf_line(e); CHECK(!strcmp(conf.pass, "plain #1"));
    strcpy(conf.ssid, "Home"); conf.there = true;

    /* noise before a command, one that is too long, one broken off, and a new one within an answer */
    uint32_t hello[] = { 0x21000102, 0, 7u << 16 | 0x10, 0 }, big[] = { 0x2104050B, 1600, 8u << 16, 0 }, nop = 0x20000000;
    CHECK(clp_word_in(0xffffffff) == nop); CHECK(clp_word_in(0) == nop); CHECK(clp_word_in(12345) == nop);
    CHECK(say(hello, 4) == 0x22000100); CHECK(clp_word_in(nop) == 16); CHECK(clp_word_in(nop) == 7u << 16);
    CHECK(clp_word_in(nop) == 0); CHECK(clp_word_in(nop) & CLP_CAP_BLE);
    CHECK(say(hello, 4) == 0x22000100); CHECK(clp_busy());
    CHECK(say(hello, 2) == nop); clp_restart(); CHECK(!clp_busy()); CHECK(say(hello, 4) == 0x22000100);
    say(big, 4); uint32_t w = 0; for (int i = 0; i < 400; i++) w = clp_word_in(0x21000102);
    CHECK(w == 0x27040503);
    big[1] = 0xfffffff0; say(big, 4); CHECK(!clp_busy());

    server_fd = serve(0x7F000003, 27910); router_fd = serve(0x7F000002, 53);
    SCENE("all well", 0, .needs = 3);
    SCENE("the Wi-Fi takes 9 s", 0, .needs = 3, .late_wifi = 1);
    SCENE("only simple pairing", 0, .needs = 1);
    SCENE("refuses to pair", 5);
    SCENE("no Wi-Fi", 3, .needs = 3, .no_wifi = 1);
    SCENE("no controller", 4, .nopad = 1);
    SCENE("hangs up", 6, .needs = 3, .hangup = 1);
    SCENE("no server", 7, .needs = 3, .noserver = 1);
    SCENE("the controller never answers a question", 5, .needs = 3, .slow = 1);
    CHECK(bluetooth);
    printf("=== Results: %d checks, %d failed ===\n", checks, fails);
    return fails != 0;
}
