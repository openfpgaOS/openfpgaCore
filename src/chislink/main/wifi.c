//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* Joins the network from the card's settings at power-up, and again whenever it was lost. */
#include "esp_event.h"
#include "esp_log.h"
#include "esp_netif.h"
#include "esp_timer.h"
#include "esp_wifi.h"
#include "private/esp_coexist_internal.h"
#include "pocketlink.h"

#define AGAIN_US 1000000
#define SCAN_MAX 20

static volatile bool up, on, bluetooth, scanning;
static volatile uint32_t ip, gateway, attempts;
static volatile int error;
static esp_timer_handle_t again;

/* In 0.25 dBm. The maker's firmware sends with 14 dBm and wifi_max_power_adjust. At Espressif's 20 dBm the access point
 * did not answer the login on a real ChisLink. If it does not answer at 14 either, less may help: 11, 8.5, and again. */
static const int8_t powers[] = { 56, 44, 34 };
static unsigned power;

static void set_power(void)
{
    int p = powers[power] + (int)conf.power;

    esp_wifi_set_max_tx_power(p < 8 ? 8 : p > 80 ? 80 : p);
}

static void join(void *arg)
{
    if (on || scanning) return;
    attempts++;
    set_power();
    esp_wifi_connect();
}

static void event(void *arg, esp_event_base_t base, int32_t id, void *data)
{
    if (base == WIFI_EVENT && id == WIFI_EVENT_STA_START) {
        join(0);
    } else if (base == WIFI_EVENT && id == WIFI_EVENT_STA_DISCONNECTED) {
        wifi_event_sta_disconnected_t *off = data;
        error = off->reason;
        ESP_LOGW("wifi", "off, reason %d, signal %d, power %d", error, off->rssi, powers[power] + (int)conf.power);
        if (!on) power = (power + 1) % (sizeof(powers) / sizeof(*powers));
        on = false;
        ip = gateway = 0;
        esp_timer_stop(again);
        esp_timer_start_once(again, AGAIN_US);
    } else if (base == IP_EVENT && id == IP_EVENT_STA_GOT_IP) {
        ip_event_got_ip_t *got = data;
        ip = esp_netif_htonl(got->ip_info.ip.addr);
        gateway = esp_netif_htonl(got->ip_info.gw.addr);
        error = 0;
        on = true;
        ESP_LOGI("wifi", "on, power %d, %u bytes free, largest block %u", powers[power] + (int)conf.power, (unsigned)esp_get_free_heap_size(),
                 (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_8BIT));
    }
}

void wifi_start(void)
{
    wifi_init_config_t init = WIFI_INIT_CONFIG_DEFAULT();
    wifi_config_t c = { .sta = { .scan_method = WIFI_ALL_CHANNEL_SCAN, .sort_method = WIFI_CONNECT_AP_BY_SIGNAL,
                                 .pmf_cfg = { .capable = true } } };
    esp_timer_create_args_t timer = { .callback = join, .name = "join" };

    if (up || conf.disable || !conf.there) return;
    up = true;
    esp_timer_create(&timer, &again);
    esp_netif_init();
    esp_event_loop_create_default();
    esp_netif_create_default_wifi_sta();
    ESP_ERROR_CHECK(esp_wifi_init(&init));
    esp_wifi_set_storage(WIFI_STORAGE_RAM);     /* the password stays on the card */
    esp_event_handler_register(WIFI_EVENT, ESP_EVENT_ANY_ID, event, 0);
    esp_event_handler_register(IP_EVENT, IP_EVENT_STA_GOT_IP, event, 0);
    esp_wifi_set_mode(WIFI_MODE_STA);
    memcpy(c.sta.ssid, conf.ssid, strnlen(conf.ssid, sizeof(c.sta.ssid)));
    memcpy(c.sta.password, conf.pass, strnlen(conf.pass, sizeof(c.sta.password)));
    c.sta.threshold.authmode = conf.pass[0] ? WIFI_AUTH_WPA_PSK : WIFI_AUTH_OPEN;
    esp_wifi_set_config(WIFI_IF_STA, &c);
    esp_wifi_set_ps(bluetooth ? WIFI_PS_MIN_MODEM : WIFI_PS_NONE);
    ESP_ERROR_CHECK(esp_wifi_start());
}

/* Who has the radio while the Wi-Fi is on and Bluetooth does anything. Espressif's libcoexist gives each half of the time
 * between two beacons, 50 ms, so packets came in bunches, ten times a second. A controller that is set up needs about 1 ms
 * at a time and gets it during the Wi-Fi's turn too, every 30 ms. To connect, pair and be read it needs its half.
 * The table in the library is a weak constant, and this one replaces it: number of turns, length of all in beacons, then for
 * each turn its share in % and what Wi-Fi, BLE and BT do.
 * Measured with a controller and 60 packets a second each way: a packet and its answer took 11 ms instead of 53 to 75. */
extern uint8_t coex_schm_ble_default_bt_idle_wifi_conn[];
uint8_t coex_schm_ble_default_bt_idle_wifi_conn[] = { 2, 1, 50, 3, 0, 0, 50, 0, 0, 0 };

void wifi_mostly(bool yes)
{
    static const uint8_t half[] = { 50, 3, 0, 0, 50 }, most[] = { 85, 2, 0, 0, 15 };
    static bool now;

    if (yes == now) return;
    now = yes;
    memcpy(coex_schm_ble_default_bt_idle_wifi_conn + 2, yes ? most : half, sizeof(half));
    if (up) coex_schm_process_restart();
}

/* Bluetooth gets the radio while the Wi-Fi sleeps. Alone, the Wi-Fi is quicker when it never does. */
void wifi_bluetooth_on(bool yes)
{
    bluetooth = yes;
    if (up) esp_wifi_set_ps(yes ? WIFI_PS_MIN_MODEM : WIFI_PS_NONE);
}

bool wifi_on(void) { return on; }

/* It is on, or tries to be: then a search for controllers must leave it time. */
bool wifi_wanted(void) { return up; }

void wifi_state(wifi_state_t *s)
{
    int rssi = 0;

    if (on) esp_wifi_sta_get_rssi(&rssi);
    *s = (wifi_state_t){ .started = up, .on = on, .ip = ip, .gateway = gateway, .attempts = attempts, .rssi = rssi, .error = error };
}

/* The first page listens, the others tell what it heard. */
int wifi_scan(uint32_t first, uint32_t max, cmd_t *c)
{
    static wifi_ap_record_t aps[SCAN_MAX];
    static uint16_t n;
    uint32_t count;

    if (!up) return CLP_STATUS_BUSY;
    if (!first) {
        wifi_scan_config_t how = { 0 };
        esp_err_t err;

        n = SCAN_MAX;
        scanning = true;
        if (!on) esp_wifi_disconnect();
        err = esp_wifi_scan_start(&how, true);
        if (!err) err = esp_wifi_scan_get_ap_records(&n, aps);
        scanning = false;
        if (!on) { esp_timer_stop(again); esp_timer_start_once(again, AGAIN_US); }
        if (err) { n = 0; return CLP_STATUS_IO_ERROR; }
    }
    count = first < n ? n - first : 0;
    if (count > max) count = max;
    if (count > CLP_NET_SCAN_MAX_RESPONSE_APS) count = CLP_NET_SCAN_MAX_RESPONSE_APS;
    put32(c, n);
    put32(c, count);
    for (uint32_t i = first; i < first + count; i++) {
        put32(c, (uint32_t)aps[i].rssi);
        put32(c, aps[i].authmode);
        put32(c, aps[i].primary);
        memset(c->out + c->out_len, 0, CLP_NET_CONFIG_SSID_BYTES);
        memcpy(c->out + c->out_len, aps[i].ssid, strnlen((char *)aps[i].ssid, CLP_NET_CONFIG_SSID_BYTES - 1));
        c->out_len += CLP_NET_CONFIG_SSID_BYTES;
    }
    return CLP_STATUS_OK;
}
