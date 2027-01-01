// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
#include <stdio.h>
#include <stdlib.h>
#include "nimble.h"
#include "radio.h"

struct sim_cfg cfg;
unsigned now;
unsigned char report_buttons;
unsigned report_at, reports;
struct ble_hs_cfg ble_hs_cfg;
static ble_gap_event_fn *gap;
static ble_gap_event_fn *connecting;
static void *connect_arg;
static unsigned connect_at;
static int scanning, connected, encrypted, described, on, dropped, adv, bonded;
static unsigned last_adv, last_report, interval, scan_at, scan_every, scan_for, next_pad;
unsigned heard_us, longest_us;
/* When a real gamepad speaks (cfg.adv_ms, with the 0 to 10 ms at random of the standard), and cfg.lost in 100 are not heard. */
static bool pad_speaks(void)
{
    if (cfg.nopad || (int)(now - next_pad) < 0) return false;
    next_pad = now + (unsigned)cfg.adv_ms * 1000 + (unsigned)rand() % 10000;
    return (now - scan_at) % scan_every < scan_for && rand() % 100 >= cfg.lost;
}
static void scan_ended(void)
{
    unsigned t = now - scan_at, run = scan_every == scan_for ? t : scan_for;
    if (!scanning) return;
    scanning = 0;
    heard_us += (unsigned)((unsigned long long)t * scan_for / scan_every);
    if (run > longest_us) longest_us = run;
}
bool radio_connected(void) { return connected; }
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
void radio(void)
{
    static const uint8_t other[] = { 2, 1, 6, 5, 9, 'T', 'V', '1', '2' };
    static const uint8_t mine[] = { 2, 1, 6, 3, 0x19, 0xC4, 3, 6, 0xFF, 6, 0, 3, 0, 0x80, 3, 3, 0x12, 0x18 };
    if (cfg.adv_ms ? scanning && pad_speaks() : scanning && now - last_adv > 20000) {
        struct ble_gap_event e = { .type = BLE_GAP_EVENT_DISC };
        int pad = cfg.adv_ms || (!cfg.nopad && ++adv % 5 == 0 && adv > 30);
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
        d[13] = report_buttons;
        struct os_mbuf m = { d, 16 };
        struct ble_gap_event e = { .type = BLE_GAP_EVENT_NOTIFY_RX, .notify_rx = { .om = &m, .attr_handle = 34 } };
        last_report = report_at = now;
        reports++;
        gap(&e, 0);
    }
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
    if (joined && !net_busy() && (!p->itvl || p->window * 2 > p->itvl)) { printf("greedy search\n"); exit(1); }
    if (scanning) { printf("two searches\n"); exit(1); }
    scan_at = now; scan_every = p->itvl ? p->itvl * 625u : 1; scan_for = p->itvl ? p->window * 625u : 1;
    gap = cb; scanning = 1; adv = 0; return 0;
}
int ble_gap_disc_active(void) { return scanning; }
int ble_gap_disc_cancel(void) { scan_ended(); return 0; }
int ble_gap_connect(uint8_t own, const ble_addr_t *a, int32_t ms, const struct ble_gap_conn_params *p, ble_gap_event_fn *cb, void *arg)
{
    if (wifi_most || scanning || connected || memcmp(a->val, pad_addr.val, 6)) { printf("bad connect\n"); exit(1); }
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
int ble_gap_security_initiate(uint16_t h) { if (wifi_most) { printf("pairs without its half\n"); exit(1); } job = job_pair; return h || !connected ? BLE_HS_ENOTCONN : 0; }
uint16_t ble_att_mtu(uint16_t h) { return 23; }

#define START(j) do { if (wifi_most) { printf("no half of the radio\n"); exit(1); } if (h || !connected) return BLE_HS_ENOTCONN; if (!cfg.slow) job = j; job_arg = arg; return 0; } while (0)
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


void radio_restart(void) { last_adv = last_report = 0; bonded = 0; }
void radio_hang_up(void) { drop(8); }
