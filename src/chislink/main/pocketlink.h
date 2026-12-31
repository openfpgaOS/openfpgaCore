//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* The parts of the firmware. Commands come in as the public ChisLink protocol has them (chislink/proto.h); each
 * handler gets the request's data and fills the answer's, and returns a CLP_STATUS_*. Everything runs in the link's
 * task, one command after the other, with buffers that are there from the start. */
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include "chislink/proto.h"

#define DATA_MAX   1536                 /* bytes of data in a command or an answer */

typedef struct {
    uint8_t opcode;
    const uint8_t *in;
    uint32_t in_len;
    uint8_t *out;
    uint32_t out_len;                   /* set by the handler */
} cmd_t;

static inline uint32_t get32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static inline uint32_t get16(const uint8_t *p) { return p[0] | (uint32_t)p[1] << 8; }
static inline void put32(cmd_t *c, uint32_t v)
{
    for (int i = 0; i < 4; i++) c->out[c->out_len++] = (uint8_t)(v >> (8 * i));
}

/* clp.c: one word came from the console, the next one for it. */
uint32_t clp_word_in(uint32_t word);
void clp_restart(void);                 /* the console was silent within a command */
bool clp_busy(void);
bool clp_heard(void);                   /* a console has sent a command since the start */

/* link.c */
void link_run(void);                    /* never returns */

/* conf.c */
typedef struct {
    char ssid[33], pass[65];
    bool disable, lazy, saving, web, there;
    int power;
} conf_t;
extern conf_t conf;
void conf_line(char *line);
void conf_read_card(void);

/* wifi.c */
typedef struct {
    bool started, on;
    uint32_t ip, gateway, attempts;     /* addresses in host order */
    int rssi, error;
} wifi_state_t;
void wifi_start(void);
void wifi_bluetooth_on(bool on);        /* the Wi-Fi must sleep now and then to let it have the radio */
bool wifi_on(void);
void wifi_state(wifi_state_t *s);
int wifi_scan(uint32_t first, uint32_t max, cmd_t *c);

/* net.c, ble.c */
int net_command(cmd_t *c);
void net_reset(void);
int net_open_sockets(void);
int ble_command(cmd_t *c);
void ble_reset(void);
void ble_check(void);
