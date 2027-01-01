// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
/* As much of NimBLE and FreeRTOS as the firmware uses, for the test on a computer. The names and types are theirs. */
#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <string.h>
#define ESP_LOGI(...) ((void)0)
#define MALLOC_CAP_8BIT 0
#define esp_get_free_heap_size() 0
#define heap_caps_get_largest_free_block(x) 0
typedef int portMUX_TYPE, SemaphoreHandle_t_;
typedef SemaphoreHandle_t_ *SemaphoreHandle_t;
#define portMUX_INITIALIZER_UNLOCKED 0
void fake_critical(int more);
#define portENTER_CRITICAL(l) ((void)(l), fake_critical(1))
#define portEXIT_CRITICAL(l) ((void)(l), fake_critical(-1))
#define portMAX_DELAY 0xffffffffu
#define portYIELD_FROM_ISR(x) ((void)(x))
#define pdTRUE 1
#define pdFALSE 0
typedef int BaseType_t;
typedef uint32_t TickType_t;
typedef struct fake_task *TaskHandle_t;
TaskHandle_t xTaskGetCurrentTaskHandle(void);
uint32_t ulTaskNotifyTake(int clear, uint32_t ms);
void xTaskNotifyGive(TaskHandle_t t);
#define vTaskNotifyGiveFromISR(t, s) ((void)(s), xTaskNotifyGive(t))
void vTaskDelay(uint32_t ms);
SemaphoreHandle_t xSemaphoreCreateMutex(void);
#define pdMS_TO_TICKS(ms) (ms)
SemaphoreHandle_t xSemaphoreCreateBinary(void);
int xSemaphoreTake(SemaphoreHandle_t s, uint32_t ms);   /* lets the pretend radio work meanwhile */
void xSemaphoreGive(SemaphoreHandle_t s);
enum { BLE_HS_EALREADY = 2, BLE_HS_ENOTCONN = 7, BLE_HS_EDONE = 14, BLE_HS_EBUSY = 15, BLE_HS_IO_NO_INPUT_OUTPUT = 3,
       BLE_ERR_REM_USER_CONN_TERM = 0x13, BLE_SM_PAIR_KEY_DIST_ENC = 1, BLE_SM_PAIR_KEY_DIST_ID = 2,
       BLE_HCI_ADV_RPT_EVTYPE_ADV_IND = 0, BLE_HCI_ADV_RPT_EVTYPE_DIR_IND = 1, BLE_GAP_REPEAT_PAIRING_RETRY = 1,
       BLE_GAP_EVENT_CONNECT = 0, BLE_GAP_EVENT_DISCONNECT = 1, BLE_GAP_EVENT_DISC = 7, BLE_GAP_EVENT_DISC_COMPLETE = 8,
       BLE_GAP_EVENT_ENC_CHANGE = 10, BLE_GAP_EVENT_NOTIFY_RX = 12, BLE_GAP_EVENT_REPEAT_PAIRING = 17 };
#define BLE_HS_FOREVER 0x7fffffff
typedef struct { uint8_t type, val[6]; } ble_addr_t;
typedef struct { uint8_t type; } ble_uuid_t;
typedef struct { ble_uuid_t u; uint16_t value; } ble_uuid16_t;
typedef union { ble_uuid_t u; ble_uuid16_t u16; } ble_uuid_any_t;
#define BLE_UUID16_INIT(v) { .u = { 16 }, .value = (v) }
static inline uint16_t ble_uuid_u16(const ble_uuid_t *u) { return ((const ble_uuid16_t *)u)->value; }
struct os_mbuf { const uint8_t *data; int len; };
#define OS_MBUF_PKTLEN(m) ((m)->len)
static inline int os_mbuf_copydata(const struct os_mbuf *m, int at, int n, void *to) { memcpy(to, m->data + at, (size_t)n); return 0; }
struct ble_gap_conn_desc {
    struct { unsigned encrypted : 1, authenticated : 1, bonded : 1; } sec_state;
    ble_addr_t peer_id_addr;
    uint16_t conn_handle, conn_itvl, conn_latency, supervision_timeout;
};
struct ble_gap_event {
    uint8_t type;
    union {
        struct { uint8_t event_type, length_data; ble_addr_t addr; int8_t rssi; const uint8_t *data; } disc;
        struct { int status; uint16_t conn_handle; } connect;
        struct { int reason; struct ble_gap_conn_desc conn; } disconnect;
        struct { int status; uint16_t conn_handle; } enc_change;
        struct { uint16_t conn_handle; } repeat_pairing;
        struct { struct os_mbuf *om; uint16_t attr_handle, conn_handle; uint8_t indication; } notify_rx;
    };
};
typedef int ble_gap_event_fn(struct ble_gap_event *e, void *arg);
struct ble_gap_disc_params { uint16_t itvl, window; uint8_t filter_policy, limited : 1, passive : 1, filter_duplicates : 1; };
struct ble_gap_conn_params { uint16_t scan_itvl, scan_window, itvl_min, itvl_max, latency, supervision_timeout, min_ce_len, max_ce_len; };
struct ble_gap_upd_params { uint16_t itvl_min, itvl_max, latency, supervision_timeout, min_ce_len, max_ce_len; };
struct ble_gatt_error { uint16_t status, att_handle; };
struct ble_gatt_svc { uint16_t start_handle, end_handle; ble_uuid_any_t uuid; };
struct ble_gatt_chr { uint16_t def_handle, val_handle; uint8_t properties; ble_uuid_any_t uuid; };
struct ble_gatt_dsc { uint16_t handle; ble_uuid_any_t uuid; };
struct ble_gatt_attr { uint16_t handle, offset; struct os_mbuf *om; };
typedef int ble_gatt_disc_svc_fn(uint16_t, const struct ble_gatt_error *, const struct ble_gatt_svc *, void *);
typedef int ble_gatt_chr_fn(uint16_t, const struct ble_gatt_error *, const struct ble_gatt_chr *, void *);
typedef int ble_gatt_dsc_fn(uint16_t, const struct ble_gatt_error *, uint16_t, const struct ble_gatt_dsc *, void *);
typedef int ble_gatt_attr_fn(uint16_t, const struct ble_gatt_error *, struct ble_gatt_attr *, void *);
struct ble_hs_cfg { void (*sync_cb)(void); void (*reset_cb)(int); int (*store_status_cb)(void);
    unsigned sm_io_cap, sm_bonding, sm_mitm, sm_sc, sm_our_key_dist, sm_their_key_dist; };
extern struct ble_hs_cfg ble_hs_cfg;
int ble_store_util_status_rr(void);
int ble_store_util_delete_peer(const ble_addr_t *a);
int ble_hs_util_ensure_addr(int privacy);
int ble_hs_id_infer_auto(int privacy, uint8_t *type);
int nimble_port_init(void);
void nimble_port_run(void);
void nimble_port_freertos_init(void (*task)(void *));
void nimble_port_freertos_deinit(void);
int ble_gap_disc(uint8_t own, int32_t ms, const struct ble_gap_disc_params *p, ble_gap_event_fn *cb, void *arg);
int ble_gap_disc_active(void);
int ble_gap_disc_cancel(void);
int ble_gap_connect(uint8_t own, const ble_addr_t *a, int32_t ms, const struct ble_gap_conn_params *p, ble_gap_event_fn *cb, void *arg);
int ble_gap_conn_active(void);
int ble_gap_conn_cancel(void);
int ble_gap_conn_find(uint16_t h, struct ble_gap_conn_desc *d);
int ble_gap_conn_find_by_addr(const ble_addr_t *a, struct ble_gap_conn_desc *d);
int ble_gap_conn_rssi(uint16_t h, int8_t *rssi);
int ble_gap_terminate(uint16_t h, uint8_t reason);
int ble_gap_update_params(uint16_t h, const struct ble_gap_upd_params *p);
int ble_gap_security_initiate(uint16_t h);
uint16_t ble_att_mtu(uint16_t h);
int ble_gattc_disc_svc_by_uuid(uint16_t h, const ble_uuid_t *u, ble_gatt_disc_svc_fn *cb, void *arg);
int ble_gattc_disc_chrs_by_uuid(uint16_t h, uint16_t from, uint16_t to, const ble_uuid_t *u, ble_gatt_chr_fn *cb, void *arg);
int ble_gattc_disc_all_dscs(uint16_t h, uint16_t from, uint16_t to, ble_gatt_dsc_fn *cb, void *arg);
int ble_gattc_read(uint16_t h, uint16_t attr, ble_gatt_attr_fn *cb, void *arg);
int ble_gattc_read_long(uint16_t h, uint16_t attr, uint16_t at, ble_gatt_attr_fn *cb, void *arg);
int ble_gattc_write_flat(uint16_t h, uint16_t attr, const void *d, uint16_t n, ble_gatt_attr_fn *cb, void *arg);
