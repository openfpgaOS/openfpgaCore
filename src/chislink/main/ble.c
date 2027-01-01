//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* Bluetooth LE for the console: finds, connects and pairs devices, reads and writes their values, and keeps their
 * reports until the console asks. Commands that take a while wait for NimBLE's own task to say how it went. */
#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "host/ble_gap.h"
#include "host/ble_gatt.h"
#include "host/ble_hs.h"
#include "host/ble_store.h"
#include "host/util/util.h"
#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "pocketlink.h"

#if !defined(HOST_TEST) && !defined(CONFIG_BT_NIMBLE_GATT_SERVER)
#error "Without its GATT server NimBLE knows no notifications, never frees them, and Bluetooth hangs after 24 of them."
#endif

#define EVENTS        16
#define EVENT_DATA    CLP_BLE_SCAN_DATA_MAX_BYTES
/* In 0.625 ms. A search beside the Wi-Fi listens 10 ms of every 60. With 30 ms of every 100, almost the time between two
 * beacons (102.4 ms), it covered a dozen beacons in a row, and the Wi-Fi was lost after seconds. */
#define SCAN_EVERY    96
#define SCAN_FOR      16
#define FIND_EVERY    160               /* to connect to one that was heard: 50 ms of every 100 beside the Wi-Fi */
#define FIND_FOR      80
#define SETTLE_MS     1500              /* from the last command that sets a device up until the Wi-Fi gets most of the radio */
/* While a game plays over the network, even a gentle search makes its packets uneven. Then it listens only for this long,
 * without a pause, about once a second. A gamepad that is switched on speaks many times a second. */
#define PEEK_MS       50
#define PEEK_EVERY_MS 1000              /* and a little more, never the same: not in step with the gamepad */
#define GONE_MS       10000             /* a gamepad that went away may come right back: no peeking for so long */
#define CONNECT_MS    8000
#define ANSWER_MS     5000

void ble_store_config_init(void);

typedef struct { uint8_t type, rssi, addr_type, len, addr[6], flags, data[EVENT_DATA]; } event_t;

static event_t events[EVENTS];
static unsigned count;
static portMUX_TYPE lock = portMUX_INITIALIZER_UNLOCKED;
static SemaphoreHandle_t synced, answered;
static bool up, begun;
static uint8_t own_addr;
static volatile uint16_t push_value;     /* its notifications are the controller's reports: push them */
#ifndef HOST_TEST
static volatile bool checking;
static void check_heard(const struct ble_gap_event *g);
#endif

/* The one thing that a command waits for. An answer that comes too late carries an old number. */
static struct {
    volatile uint32_t number;
    int status;
    uint16_t conn;
    uint32_t a, b, uuid;
    uint8_t *to;
    uint32_t got, max;
    bool found;
} op;

/* A full queue loses the oldest entry of its own kind, so a crowd of advertisements never costs a report, or a
 * disconnect that the console must hear of. */
static void keep(const event_t *e)
{
    unsigned i = 0;

    portENTER_CRITICAL(&lock);
    if (count == EVENTS) {
        while (i < count && events[i].type != CLP_BLE_EVENT_SCAN_RESULT) i++;
        if (i == count && e->type == CLP_BLE_EVENT_SCAN_RESULT) goto out;
        if (i == count) for (i = 0; i < count && events[i].type != CLP_BLE_EVENT_GATT_DATA; i++) { }
        if (i == count) i = 0;
        memmove(&events[i], &events[i + 1], (--count - i) * sizeof(events[0]));
    }
    events[count++] = *e;
out:
    portEXIT_CRITICAL(&lock);
}

/* The search that the console wants until it says stop: "since" is when the last start or stop was. */
static struct {
    struct ble_gap_disc_params p;
    volatile bool wanted, was_gone;
    volatile uint32_t gone;
    bool peek;
    uint32_t since, pause;
} search;
static SemaphoreHandle_t searching;     /* who has it may start and stop a search */

static volatile uint32_t set_up_at;     /* the last command that connects, pairs, reads or sets something */

static uint32_t now_ms(void) { return (uint32_t)(esp_timer_get_time() / 1000); }

static void setting_up(void)
{
    xSemaphoreTake(searching, portMAX_DELAY);
    set_up_at = now_ms();
    wifi_mostly(false);
    xSemaphoreGive(searching);
}

static void stop_search(void)
{
    xSemaphoreTake(searching, portMAX_DELAY);
    search.wanted = false;
    if (ble_gap_disc_active()) ble_gap_disc_cancel();
    xSemaphoreGive(searching);
}

/* What a search heard is of no use any more once a connection begins. */
static void forget_scan(void)
{
    unsigned n = 0;

    portENTER_CRITICAL(&lock);
    for (unsigned i = 0; i < count; i++) if (events[i].type != CLP_BLE_EVENT_SCAN_RESULT) events[n++] = events[i];
    count = n;
    portEXIT_CRITICAL(&lock);
}

static int next_event(cmd_t *c)
{
    uint32_t max = get32(c->in);
    event_t e = { 0 };

    if (c->in_len != 4 || max > EVENT_DATA) return CLP_STATUS_BAD_PACKET;
    portENTER_CRITICAL(&lock);
    if (count) {
        e = events[0];
        memmove(events, events + 1, --count * sizeof(events[0]));
    }
    portEXIT_CRITICAL(&lock);
    if (e.len > max) e.len = (uint8_t)max;
    memcpy(c->out, (uint8_t[]){ e.type, e.rssi, e.addr_type, e.len }, 4);
    memcpy(c->out + 4, e.addr, 6);
    c->out[10] = e.flags;
    c->out[11] = 0;
    memcpy(c->out + CLP_BLE_EVENT_HEADER_BYTES, e.data, e.len);
    c->out_len = CLP_BLE_EVENT_HEADER_BYTES + e.len;
    return CLP_STATUS_OK;
}

/* ------------------------------------------------------------------ waiting */

static void *begin(void)
{
    op.number++;
    op.status = CLP_STATUS_TIMEOUT;
    op.got = op.a = op.b = 0;
    op.found = false;
    xSemaphoreTake(answered, 0);
    return (void *)op.number;
}

static bool current(void *arg) { return (uint32_t)arg == op.number; }

static void end(int status)
{
    op.status = status;
    xSemaphoreGive(answered);
}

static int wait_for(int rc, uint32_t ms)
{
    if (rc) {
        op.number++;
        return rc == BLE_HS_ENOTCONN ? CLP_STATUS_NOT_FOUND : rc == BLE_HS_EBUSY || rc == BLE_HS_EALREADY ? CLP_STATUS_BUSY : CLP_STATUS_IO_ERROR;
    }
    xSemaphoreTake(answered, pdMS_TO_TICKS(ms));
    op.number++;
    return op.status;
}

/* ------------------------------------------------------------- what happens */

static int gap_event(struct ble_gap_event *g, void *arg)
{
    event_t e = { 0 };
    struct ble_gap_conn_desc d;

    switch (g->type) {
    case BLE_GAP_EVENT_DISC:
#ifndef HOST_TEST
        if (checking) check_heard(g);
#endif
        e.type = CLP_BLE_EVENT_SCAN_RESULT;
        e.rssi = (uint8_t)g->disc.rssi;
        e.addr_type = g->disc.addr.type;
        memcpy(e.addr, g->disc.addr.val, 6);
        e.flags = g->disc.event_type == BLE_HCI_ADV_RPT_EVTYPE_ADV_IND ||
                  g->disc.event_type == BLE_HCI_ADV_RPT_EVTYPE_DIR_IND ? CLP_BLE_EVENT_FLAG_CONNECTABLE : 0;
        e.len = g->disc.length_data > EVENT_DATA ? EVENT_DATA : g->disc.length_data;
        memcpy(e.data, g->disc.data, e.len);
        keep(&e);
        return 0;
    case BLE_GAP_EVENT_DISC_COMPLETE:                   /* it ended by itself; not after a cancel */
        search.wanted = false;
        e.type = CLP_BLE_EVENT_SCAN_COMPLETE;
        keep(&e);
        return 0;
    case BLE_GAP_EVENT_CONNECT:
        if (current(arg)) {
            op.conn = g->connect.conn_handle;
            end(g->connect.status ? CLP_STATUS_TIMEOUT : CLP_STATUS_OK);
        } else if (!g->connect.status) {
            ble_gap_terminate(g->connect.conn_handle, BLE_ERR_REM_USER_CONN_TERM);      /* nobody waits for it any more */
        }
        return 0;
    case BLE_GAP_EVENT_DISCONNECT:
        ESP_LOGI("ble", "disconnected, reason %d", g->disconnect.reason);
        search.gone = now_ms();
        search.was_gone = true;
        if (push_on() && push_value) { push_value = 0; push_gone(); return 0; }
        e.type = CLP_BLE_EVENT_DISCONNECT;
        e.addr[0] = (uint8_t)(g->disconnect.conn.conn_handle + 1);
        e.len = 1;
        e.data[0] = (uint8_t)g->disconnect.reason;
        keep(&e);
        return 0;
    case BLE_GAP_EVENT_ENC_CHANGE:
        ESP_LOGI("ble", "pairing: %d", g->enc_change.status);
        e.type = CLP_BLE_EVENT_PAIR_COMPLETE;
        e.addr[0] = (uint8_t)(g->enc_change.conn_handle + 1);
        e.len = 1;
        e.data[0] = (uint8_t)g->enc_change.status;
        keep(&e);
        return 0;
    case BLE_GAP_EVENT_REPEAT_PAIRING:          /* it forgot us: forget it too and begin anew */
        if (!ble_gap_conn_find(g->repeat_pairing.conn_handle, &d)) ble_store_util_delete_peer(&d.peer_id_addr);
        return BLE_GAP_REPEAT_PAIRING_RETRY;
    case BLE_GAP_EVENT_NOTIFY_RX:
        if (push_on() && push_value && g->notify_rx.attr_handle == push_value) {
            uint32_t n = OS_MBUF_PKTLEN(g->notify_rx.om) > EVENT_DATA ? EVENT_DATA : OS_MBUF_PKTLEN(g->notify_rx.om);
            os_mbuf_copydata(g->notify_rx.om, 0, (int)n, e.data);
            push_pad(e.data, n);
            return 0;
        }
        e.type = CLP_BLE_EVENT_GATT_DATA;
        e.addr[0] = (uint8_t)g->notify_rx.attr_handle;
        e.addr[1] = (uint8_t)(g->notify_rx.attr_handle >> 8);
        e.flags = g->notify_rx.indication ? CLP_BLE_EVENT_FLAG_INDICATION : 0;
        e.len = OS_MBUF_PKTLEN(g->notify_rx.om) > EVENT_DATA ? EVENT_DATA : OS_MBUF_PKTLEN(g->notify_rx.om);
        os_mbuf_copydata(g->notify_rx.om, 0, e.len, e.data);
        keep(&e);
        return 0;
    }
    return 0;
}

static int found_service(uint16_t conn, const struct ble_gatt_error *err, const struct ble_gatt_svc *s, void *arg)
{
    if (!current(arg)) return BLE_HS_EDONE;
    if (!err->status && !op.found) { op.found = true; op.a = s->start_handle | (uint32_t)s->end_handle << 16; }
    if (err->status) end(op.found ? CLP_STATUS_OK : err->status == BLE_HS_EDONE ? CLP_STATUS_NOT_FOUND : CLP_STATUS_IO_ERROR);
    return 0;
}

static int found_chr(uint16_t conn, const struct ble_gatt_error *err, const struct ble_gatt_chr *v, void *arg)
{
    if (!current(arg)) return BLE_HS_EDONE;
    if (!err->status && !op.found) { op.found = true; op.a = v->def_handle | (uint32_t)v->val_handle << 16; op.b = v->properties; }
    if (err->status) end(op.found ? CLP_STATUS_OK : err->status == BLE_HS_EDONE ? CLP_STATUS_NOT_FOUND : CLP_STATUS_IO_ERROR);
    return 0;
}

static int found_dsc(uint16_t conn, const struct ble_gatt_error *err, uint16_t chr, const struct ble_gatt_dsc *v, void *arg)
{
    if (!current(arg)) return BLE_HS_EDONE;
    if (!err->status && !op.found && ble_uuid_u16(&v->uuid.u) == op.uuid) { op.found = true; op.a = v->handle; }
    if (err->status) end(op.found ? CLP_STATUS_OK : err->status == BLE_HS_EDONE ? CLP_STATUS_NOT_FOUND : CLP_STATUS_IO_ERROR);
    return 0;
}

/* Of a short value there is one piece, of a long one several and then "done". */
static int value_read(uint16_t conn, const struct ble_gatt_error *err, struct ble_gatt_attr *v, void *arg)
{
    if (!current(arg)) return BLE_HS_EDONE;
    if (!err->status && v) {
        uint32_t n = OS_MBUF_PKTLEN(v->om);
        if (n > op.max - op.got) n = op.max - op.got;
        os_mbuf_copydata(v->om, 0, (int)n, op.to + op.got);
        op.got += n;
        if (op.uuid) return 0;                  /* a long one */
    }
    end(!err->status || err->status == BLE_HS_EDONE ? CLP_STATUS_OK : CLP_STATUS_IO_ERROR);
    return 0;
}

static int value_written(uint16_t conn, const struct ble_gatt_error *err, struct ble_gatt_attr *v, void *arg)
{
    if (current(arg)) end(err->status ? CLP_STATUS_IO_ERROR : CLP_STATUS_OK);
    return 0;
}

/* --------------------------------------------------------------- on and off */

static void on_sync(void)
{
    ble_hs_util_ensure_addr(0);
    ble_hs_id_infer_auto(0, &own_addr);
    xSemaphoreGive(synced);
}

static void host_task(void *arg)
{
    nimble_port_run();
    nimble_port_freertos_deinit();
}

static void on_reset(int reason) { ESP_LOGE("ble", "host reset, reason %d", reason); }

static bool start(void)
{
    int err;

    if (up) return true;
    if (begun) return up = xSemaphoreTake(synced, 0);           /* it was slow; is it there now? */
    if (!synced) { synced = xSemaphoreCreateBinary(); answered = xSemaphoreCreateBinary();
    searching = xSemaphoreCreateMutex(); }
    wifi_bluetooth_on(true);
    if ((err = nimble_port_init())) {
        ESP_LOGE("ble", "start: %d, %u bytes free, largest block %u", err, (unsigned)esp_get_free_heap_size(),
                 (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_8BIT));
        return false;
    }
    begun = true;
    ble_hs_cfg.reset_cb = on_reset;
    ble_hs_cfg.sync_cb = on_sync;
    ble_hs_cfg.store_status_cb = ble_store_util_status_rr;
    ble_hs_cfg.sm_io_cap = BLE_HS_IO_NO_INPUT_OUTPUT;
    ble_hs_cfg.sm_bonding = 1;
    ble_hs_cfg.sm_sc = 1;
    ble_hs_cfg.sm_our_key_dist = ble_hs_cfg.sm_their_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;
    ble_store_config_init();
    nimble_port_freertos_init(host_task);
    up = xSemaphoreTake(synced, pdMS_TO_TICKS(3000));
    ESP_LOGI("ble", "%s, %u bytes free, largest block %u", up ? "on" : "FAILED", (unsigned)esp_get_free_heap_size(),
             (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_8BIT));
    return up;
}

void ble_push(void) { push_value = 0; }

void ble_reset(void)
{
    struct ble_gap_conn_desc d;

    push_value = 0;
    if (!up) return;
    stop_search();
    for (uint16_t h = 0; h < 8; h++) if (!ble_gap_conn_find(h, &d)) ble_gap_terminate(h, BLE_ERR_REM_USER_CONN_TERM);
    portENTER_CRITICAL(&lock);
    count = 0;
    portEXIT_CRITICAL(&lock);
}

#ifndef HOST_TEST
/* For the log on a computer, without a console: does Bluetooth start beside the Wi-Fi, and does a search hear anything?
 * Counts only, no names or addresses. */
static unsigned heard, gamepads;
static int8_t loudest, pad_loudest;
static ble_addr_t pad_addr;

static void check_heard(const struct ble_gap_event *g)
{
    const uint8_t *d = g->disc.data;
    bool is_pad = false;

    heard++;
    if (g->disc.rssi > loudest) loudest = g->disc.rssi;
    for (unsigned i = 0; i + 1 < g->disc.length_data && d[i] && i + 1 + d[i] <= g->disc.length_data; i += d[i] + 1u) {
        if (d[i + 1] == 0x19 && d[i] == 3 && (d[i + 2] | d[i + 3] << 8) == 0x03C4) is_pad = true;
        if (d[i + 1] == 2 || d[i + 1] == 3)
            for (unsigned k = 0; k + 2 < d[i]; k += 2) if ((d[i + 2 + k] | d[i + 3 + k] << 8) == 0x1812) is_pad = true;
    }
    if (!is_pad) return;
    gamepads++;
    pad_addr = g->disc.addr;
    if (g->disc.rssi > pad_loudest) pad_loudest = g->disc.rssi;
}

#endif

/* ----------------------------------------------------------------- commands */

/* Makes a search give way to a game, and go on fully after it. Returns how long to wait until the next look. */
static uint32_t search_step(void)
{
    struct ble_gap_disc_params p = search.p;
    bool peek, active = ble_gap_disc_active();
    uint32_t t = now_ms() - search.since;

    if (search.was_gone && now_ms() - search.gone > GONE_MS) search.was_gone = false;
    peek = net_busy() && !search.was_gone;
    if (active && (peek != search.peek || (peek && t >= PEEK_MS))) {
        ble_gap_disc_cancel();
        search.since = now_ms();
        search.pause = PEEK_EVERY_MS + (uint32_t)esp_timer_get_time() % 128;
        search.peek = peek;
        if (peek) return 20;
        active = false;
    }
    if (active) return peek ? PEEK_MS - t : 100;
    if (peek && search.peek && t < search.pause) return 20;
    if (peek) p.itvl = p.window = PEEK_MS * 8 / 5;
    search.peek = peek;
    search.since = now_ms();
    ble_gap_disc(own_addr, BLE_HS_FOREVER, &p, gap_event, 0);
    return peek ? PEEK_MS : 100;
}

void ble_search(void *arg)
{
    for (;;) {
        uint32_t wait = 100;

        if (up) {
            xSemaphoreTake(searching, portMAX_DELAY);
            wifi_mostly(now_ms() - set_up_at > SETTLE_MS);
            if (search.wanted) wait = search_step();
            xSemaphoreGive(searching);
        }
        vTaskDelay(pdMS_TO_TICKS(wait) + 1);
    }
}

static int scan(cmd_t *c)
{
    struct ble_gap_disc_params p = { 0 };
    uint32_t ms = get32(c->in), flags = c->in_len == 16 ? get32(c->in + 12) : 0;
    int rc;

    if (c->in_len != 4 && c->in_len != 16) return CLP_STATUS_BAD_PACKET;
    if (c->in_len == 16) { p.itvl = (uint16_t)get32(c->in + 4); p.window = (uint16_t)get32(c->in + 8); }
    if (!p.itvl || p.itvl > 0x4000 || p.window > p.itvl || (p.window && p.window < 4)) p.itvl = p.window = 0;
    if (wifi_wanted()) { p.itvl = SCAN_EVERY; p.window = SCAN_FOR; }       /* whatever the console asks for */
    p.passive = !(flags & CLP_BLE_SCAN_FLAG_ACTIVE);
    p.filter_duplicates = (flags & CLP_BLE_SCAN_FLAG_FILTER_DUP) != 0;
    stop_search();
    xSemaphoreTake(searching, portMAX_DELAY);
    rc = ble_gap_disc(own_addr, ms ? (int32_t)ms : BLE_HS_FOREVER, &p, gap_event, 0);
    search.p = p;
    search.peek = false;
    search.since = now_ms();
    search.wanted = !rc && !ms;
    xSemaphoreGive(searching);
    return rc ? CLP_STATUS_IO_ERROR : CLP_STATUS_OK;
}

static int connect_to(cmd_t *c)
{
    struct ble_gap_conn_params p = { .scan_itvl = FIND_EVERY, .scan_window = wifi_wanted() ? FIND_FOR : FIND_EVERY,
                                     .itvl_min = 24, .itvl_max = 40, .supervision_timeout = 400 };
    struct ble_gap_conn_desc d;
    ble_addr_t to;
    int status;

    if (c->in_len != 8) return CLP_STATUS_BAD_PACKET;
    memcpy(to.val, c->in, 6);
    to.type = c->in[6];
    stop_search();
    forget_scan();
    if (!ble_gap_conn_find_by_addr(&to, &d)) {          /* it is there already */
        put32(c, d.conn_handle + 1u);
        return CLP_STATUS_OK;
    }
    setting_up();
    void *number = begin();
    status = wait_for(ble_gap_connect(own_addr, &to, CONNECT_MS, &p, gap_event, number), CONNECT_MS + 1000);
    if (status == CLP_STATUS_OK) put32(c, op.conn + 1u);
    else if (ble_gap_conn_active()) ble_gap_conn_cancel();
    return status;
}

static int info(cmd_t *c, uint16_t conn)
{
    struct ble_gap_conn_desc d;
    int8_t rssi = 0;

    memset(c->out, 0, CLP_BLE_CONN_INFO_RESPONSE_BYTES);
    c->out_len = 0;
    if (!ble_gap_conn_find(conn, &d)) {
        if (!d.sec_state.encrypted) setting_up();       /* it pairs */
        ble_gap_conn_rssi(conn, &rssi);
        put32(c, CLP_BLE_CONN_FLAG_CONNECTED | (d.sec_state.encrypted ? CLP_BLE_CONN_FLAG_ENCRYPTED : 0) |
                 (d.sec_state.authenticated ? CLP_BLE_CONN_FLAG_AUTHENTICATED : 0) |
                 (d.sec_state.bonded ? CLP_BLE_CONN_FLAG_BONDED : 0));
        put32(c, ble_att_mtu(conn));
        put32(c, d.conn_itvl * 1250u);
        put32(c, d.conn_latency);
        put32(c, d.supervision_timeout * 10000u);
        put32(c, (uint32_t)(int32_t)rssi);
        c->out[24] = d.peer_id_addr.type;
        memcpy(c->out + 25, d.peer_id_addr.val, 6);
    }
    c->out_len = CLP_BLE_CONN_INFO_RESPONSE_BYTES;
    return CLP_STATUS_OK;
}

static int security(cmd_t *c)
{
    if (c->in_len != 8) return CLP_STATUS_BAD_PACKET;
    ble_hs_cfg.sm_io_cap = c->in[0] <= 4 ? c->in[0] : BLE_HS_IO_NO_INPUT_OUTPUT;
    ble_hs_cfg.sm_bonding = (c->in[1] & CLP_BLE_SECURITY_BOND) != 0;
    ble_hs_cfg.sm_mitm = (c->in[1] & CLP_BLE_SECURITY_MITM) != 0;
    ble_hs_cfg.sm_sc = (c->in[1] & CLP_BLE_SECURITY_SC) != 0;
    ble_hs_cfg.sm_our_key_dist = c->in[2] & 3;
    ble_hs_cfg.sm_their_key_dist = c->in[3] & 3;
    return CLP_STATUS_OK;
}

static int update(cmd_t *c, uint16_t conn)
{
    struct ble_gap_upd_params p = { .itvl_min = (uint16_t)get16(c->in + 4), .itvl_max = (uint16_t)get16(c->in + 6),
                                    .latency = (uint16_t)get16(c->in + 8), .supervision_timeout = (uint16_t)get16(c->in + 10) };
    return c->in_len != 12 ? CLP_STATUS_BAD_PACKET : ble_gap_update_params(conn, &p) ? CLP_STATUS_IO_ERROR : CLP_STATUS_OK;
}

static int find(cmd_t *c, uint16_t conn)
{
    uint16_t from = (uint16_t)get16(c->in + 4), to = (uint16_t)get16(c->in + 6);
    ble_uuid16_t uuid = BLE_UUID16_INIT((uint16_t)get32(c->in + 8));
    int status;

    if (c->in_len != 12) return CLP_STATUS_BAD_PACKET;
    void *number = begin();
    op.uuid = uuid.value;
    if (c->opcode == CLP_BLE_GATT_FIND_SERVICE)
        status = wait_for(ble_gattc_disc_svc_by_uuid(conn, &uuid.u, found_service, number), ANSWER_MS);
    else if (c->opcode == CLP_BLE_GATT_FIND_DESC)
        status = wait_for(ble_gattc_disc_all_dscs(conn, from, to, found_dsc, number), ANSWER_MS);
    else
        status = wait_for(ble_gattc_disc_chrs_by_uuid(conn, from, to, &uuid.u, found_chr, number), ANSWER_MS);
    if (status != CLP_STATUS_OK) return status;
    put32(c, op.a);
    if (c->opcode == CLP_BLE_GATT_FIND_CHR || c->opcode == CLP_BLE_GATT_FIND_CHR16) put32(c, op.b);
    if (c->opcode != CLP_BLE_GATT_FIND_CHR16) put32(c, uuid.value);
    return CLP_STATUS_OK;
}

static int read_value(cmd_t *c, uint16_t conn)
{
    uint32_t max = get32(c->in + 8);
    bool is_long = c->opcode == CLP_BLE_GATT_READ_LONG;
    uint16_t attr = (uint16_t)get16(c->in + 4), at = (uint16_t)get16(c->in + 6);
    int status;

    if (c->in_len != 12) return CLP_STATUS_BAD_PACKET;
    void *number = begin();
    op.to = c->out;
    op.max = max > DATA_MAX ? DATA_MAX : max;
    op.uuid = is_long;
    status = wait_for(is_long ? ble_gattc_read_long(conn, attr, at, value_read, number)
                              : ble_gattc_read(conn, attr, value_read, number), ANSWER_MS);
    if (status == CLP_STATUS_OK) c->out_len = op.got;
    return status;
}

static int write_value(cmd_t *c, uint16_t conn)
{
    uint32_t n = c->in_len - CLP_BLE_GATT_WRITE_DATA_OFFSET;
    int status;

    if (c->in_len < CLP_BLE_GATT_WRITE_DATA_OFFSET || n > CLP_BLE_GATTS_VALUE_MAX_BYTES) return CLP_STATUS_BAD_PACKET;
    void *number = begin();
    status = wait_for(ble_gattc_write_flat(conn, (uint16_t)get32(c->in + 4), c->in + CLP_BLE_GATT_WRITE_DATA_OFFSET,
                                           (uint16_t)n, value_written, number), ANSWER_MS);
    if (status == CLP_STATUS_OK) put32(c, n);
    return status;
}

int ble_command(cmd_t *c)
{
    uint16_t conn = (uint16_t)(get32(c->in) - 1);       /* the console counts connections from 1 */
    int rc;

    if (!start()) return CLP_STATUS_IO_ERROR;
    switch (c->opcode) {
    case CLP_BLE_EVENT_NEXT:        return next_event(c);
    case CLP_BLE_SCAN_START:        return scan(c);
    case CLP_BLE_SCAN_STOP:
        stop_search();
        return CLP_STATUS_OK;
    case CLP_BLE_CONNECT:           return connect_to(c);
    case CLP_BLE_SECURITY_CONFIG:   return security(c);
    }
    if (c->in_len < 4 || !get32(c->in)) return CLP_STATUS_BAD_PACKET;
    if (c->opcode != CLP_BLE_CONN_INFO && c->opcode != CLP_BLE_DISCONNECT) setting_up();
    switch (c->opcode) {
    case CLP_BLE_DISCONNECT:
        ble_gap_terminate(conn, BLE_ERR_REM_USER_CONN_TERM);
        return CLP_STATUS_OK;
    case CLP_BLE_CONN_INFO:         return info(c, conn);
    case CLP_BLE_CONN_UPDATE:       return update(c, conn);
    case CLP_BLE_PAIR:
        rc = ble_gap_security_initiate(conn);
        return !rc || rc == BLE_HS_EALREADY ? CLP_STATUS_OK : CLP_STATUS_IO_ERROR;
    case CLP_BLE_GATT_FIND_SERVICE:
    case CLP_BLE_GATT_FIND_CHR16:
    case CLP_BLE_GATT_FIND_CHR:
    case CLP_BLE_GATT_FIND_DESC:    return find(c, conn);
    case CLP_BLE_GATT_READ:
    case CLP_BLE_GATT_READ_LONG:    return read_value(c, conn);
    case CLP_BLE_GATT_WRITE:        return write_value(c, conn);
    case CLP_BLE_GATT_NOTIFY:                                   /* every report is kept anyway, or pushed */
        push_value = get32(c->in + 8) & CLP_BLE_NOTIFY_ENABLE ? (uint16_t)get32(c->in + 4) : 0;
        return CLP_STATUS_OK;
    }
    return CLP_STATUS_UNSUPPORTED;
}

#ifndef HOST_TEST
/* The way of a game to its controller, command by command as the console gives them, with the times in the log. */
static uint8_t check_in[32], check_out[DATA_MAX + 4];
static uint32_t check_len;

static int tell(const char *what, uint32_t opcode, const void *in, uint32_t len)
{
    cmd_t c = { .opcode = opcode, .in = check_in, .in_len = len, .out = check_out };
    int64_t from = esp_timer_get_time();
    int status;

    memset(check_in, 0, sizeof(check_in));
    memcpy(check_in, in, len);
    status = ble_command(&c);
    check_len = c.out_len;
    ESP_LOGI("check", "%s: status %d, %u bytes, %u ms", what, status, (unsigned)c.out_len, (unsigned)((esp_timer_get_time() - from) / 1000));
    return status;
}

static void count_reports(const char *what, uint16_t conn)
{
    unsigned n = 0, gone = 0, other = 0;
    int64_t from = esp_timer_get_time(), last = from, gap = 0;
    struct ble_gap_conn_desc d = { 0 };

    ble_gap_conn_find(conn, &d);
    ESP_LOGI("check", "speaks every %u.%02u ms", d.conn_itvl * 125u / 100, d.conn_itvl * 125u % 100);
    while (esp_timer_get_time() - from < 8000000 && !gone) {
        cmd_t c = { .opcode = CLP_BLE_EVENT_NEXT, .in = check_in, .in_len = 4, .out = check_out };
        memcpy(check_in, &(uint32_t){ EVENT_DATA }, 4);
        ble_command(&c);
        if (check_out[0] == CLP_BLE_EVENT_GATT_DATA) {
            int64_t now = esp_timer_get_time();
            if (n++ && now - last > gap) gap = now - last;
            last = now;
        } else if (check_out[0] == CLP_BLE_EVENT_DISCONNECT) gone = 1;
        else if (check_out[0]) other++;
        else vTaskDelay(pdMS_TO_TICKS(2));
    }
    ESP_LOGI("check", "%s: %u reports, longest pause %u ms, %u other events%s, Wi-Fi %s, %u bytes free, largest block %u", what, n,
             (unsigned)(gap / 1000), other, gone ? ", HUNG UP" : "", wifi_on() ? "on" : "off", (unsigned)esp_get_free_heap_size(),
             (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_8BIT));
}

static void check_pad(void)
{
    struct ble_gap_conn_desc d = { 0 };
    uint32_t conn, from, to, chr;
    uint8_t in[16];

    memcpy(in, pad_addr.val, 6); in[6] = pad_addr.type; in[7] = 0;
    if (tell("connect", CLP_BLE_CONNECT, in, 8)) return;
    conn = get32(check_out);
    if (!tell("pair", CLP_BLE_PAIR, (uint32_t[]){ conn, 0 }, 8)) {
        int i = 0;
        for (; i < 200 && !ble_gap_conn_find((uint16_t)(conn - 1), &d) && !d.sec_state.encrypted; i++) vTaskDelay(pdMS_TO_TICKS(50));
        ESP_LOGI("check", "paired: encrypted %d, bonded %d, interval %u, after %d ms", d.sec_state.encrypted, d.sec_state.bonded, d.conn_itvl, i * 50);
    }
    if (tell("find HID", CLP_BLE_GATT_FIND_SERVICE, (uint32_t[]){ conn, 0xffff0001u, 0x1812 }, 12)) goto done;
    from = get16(check_out); to = get16(check_out + 2);
    if (tell("find description", CLP_BLE_GATT_FIND_CHR, (uint32_t[]){ conn, to << 16 | from, 0x2A4B }, 12)) goto done;
    if (tell("read description", CLP_BLE_GATT_READ_LONG, (uint32_t[]){ conn, get16(check_out + 2), 512 }, 12)) goto done;
    for (int i = 0; i < 8 && from < to; i++, from = chr + 1) {
        if (tell("find report", CLP_BLE_GATT_FIND_CHR, (uint32_t[]){ conn, to << 16 | from, 0x2A4D }, 12)) goto done;
        chr = get16(check_out + 2);
        if (!(get32(check_out + 4) & BLE_GATT_CHR_PROP_NOTIFY)) continue;
        tell("read report", CLP_BLE_GATT_READ, (uint32_t[]){ conn, chr, 32 }, 12);
        if (tell("find switch", CLP_BLE_GATT_FIND_DESC, (uint32_t[]){ conn, to << 16 | chr, 0x2902 }, 12)) goto done;
        tell("switch on", CLP_BLE_GATT_WRITE, (uint32_t[]){ conn, get16(check_out), 1 }, 10);
        count_reports("reports", (uint16_t)(conn - 1));
        tell("11 ms", CLP_BLE_CONN_UPDATE, (uint32_t[]){ conn, 9u << 16 | 9, 400u << 16 }, 12);
        vTaskDelay(pdMS_TO_TICKS(500));
        count_reports("reports at 11 ms", (uint16_t)(conn - 1));
        tell("30 ms", CLP_BLE_CONN_UPDATE, (uint32_t[]){ conn, 24u << 16 | 24, 400u << 16 }, 12);
        vTaskDelay(pdMS_TO_TICKS(500));
        count_reports("reports at 30 ms", (uint16_t)(conn - 1));
        break;
    }
done:
    tell("disconnect", CLP_BLE_DISCONNECT, &conn, 4);
}

void ble_check(void)
{
    struct ble_gap_disc_params p = { .itvl = SCAN_EVERY, .window = SCAN_FOR };
    int rc;

    ESP_LOGI("check", "Bluetooth: %s", start() ? "started" : "NOT STARTED");
    if (!up) return;
    heard = gamepads = 0;
    loudest = pad_loudest = -128;
    checking = true;
    rc = ble_gap_disc(own_addr, BLE_HS_FOREVER, &p, gap_event, 0);
    for (int i = 0; i < 600 && !gamepads; i++) vTaskDelay(pdMS_TO_TICKS(100));
    checking = false;
    ESP_LOGI("check", "search: start %d, heard %u (best %d dBm), gamepads %u (%d dBm), Wi-Fi %s", rc, heard, loudest, gamepads,
             pad_loudest, wifi_on() ? "on" : "off");
    if (ble_gap_disc_active()) ble_gap_disc_cancel();
    if (gamepads) check_pad();
    ble_reset();
}
#endif
