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

#include "radio.h"



/* --------------------------------------------------------------------- link */
static uint32_t next_word, rxw;
static int ready;
static int server_fd = -1, router_fd = -1;
static void network(void);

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
bool joined;
static bool bluetooth;
void wifi_start(void) { }
void wifi_bluetooth_on(bool yes) { bluetooth = yes; }
bool wifi_on(void) { return joined = !cfg.no_wifi && now > (cfg.late_wifi ? 9000000u : 0); }
bool wifi_wanted(void) { return wifi_on(); }
bool wifi_most;
void wifi_mostly(bool yes) { wifi_most = yes; }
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

SemaphoreHandle_t xSemaphoreCreateBinary(void) { return calloc(1, sizeof(int)); }
void xSemaphoreGive(SemaphoreHandle_t s) { *s = 1; }
int xSemaphoreTake(SemaphoreHandle_t s, uint32_t ms)
{
    for (unsigned t0 = now; !*s && now - t0 < ms * 1000; ) { now += 1000; radio(); }
    if (!*s) return 0;
    *s = 0;
    return 1;
}

/* The test program speaks the old way: no other tasks. */
SemaphoreHandle_t xSemaphoreCreateMutex(void) { SemaphoreHandle_t s = xSemaphoreCreateBinary(); *s = 1; return s; }
void fake_critical(int more) { (void)more; }
TaskHandle_t xTaskGetCurrentTaskHandle(void) { return 0; }
uint32_t ulTaskNotifyTake(int clear, uint32_t ms) { return 0; }
void xTaskNotifyGive(TaskHandle_t t) { }
void vTaskDelay(uint32_t ms) { now += ms * 1000; }
void link_wake(void) { }

/* ------------------------------------------------------------------- scenes */
static int fails, checks;
#define CHECK(x) do { checks++; if (!(x)) { fails++; printf("FAIL: %s\n", #x); } } while (0)
#define SCENE(name, want, ...) do { memset(&cfg, 0, sizeof(cfg)); struct sim_cfg c_ = { __VA_ARGS__ }; cfg = c_; \
    printf("\n--- %s\n", name); clp_restart(); ble_reset(); radio(); net_reset(); now = 0; radio_restart(); next_word = 0x20000000; \
    int r_ = run_test(); if (r_ != want) printf("result %d, not %d\n", r_, want); CHECK(r_ == want); } while (0)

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
