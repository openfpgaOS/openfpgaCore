//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* The parts of the firmware. Commands come in as the public ChisLink protocol has them (chislink/proto.h); each
 * handler gets the request's data and fills the answer's, and returns a CLP_STATUS_*. One command runs after the other,
 * in the link's task, or in push.c's once the console and we push. All buffers are there from the start. */
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include "chislink/proto.h"
#include "chislink/push.h"

#define DATA_MAX   1536                 /* bytes of data in a command or an answer */
#define UDP_MAX    1400                 /* bytes in a packet that is pushed: OF_UDP_MAX of the OS */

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
bool clp_push(bool *fresh);             /* the word just given back ends the answer to "let us push" */
int clp_do(uint32_t channel, cmd_t *c); /* a command, from any task */

/* link.c */
void link_run(void);                    /* never returns */
void link_wake(void);                   /* there is something to push */

/* push.c, see chislink/push.h */
typedef enum { PUSH_WORD_IDLE, PUSH_WORD_DATA, PUSH_WORD_OLD, PUSH_WORD_ODD } push_word_t;
bool push_on(void);
void push_begin(bool fresh);
void push_end(void);
bool push_pending(void);
uint32_t push_out(void);
push_word_t push_in(uint32_t word);
void push_bad(void);
void push_forget_in(void);
void push_worker(void *arg);            /* a task */
void push_pad(const void *data, uint32_t len);
void push_gone(void);
uint32_t *push_room(int sock);
void push_packet(int sock, uint32_t bytes);
void push_opened(int sock);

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
bool wifi_wanted(void);
void wifi_mostly(bool yes);             /* its share of the radio: most, or half */
bool net_busy(void);                    /* a game plays */
void ble_search(void *arg);
void wifi_state(wifi_state_t *s);
int wifi_scan(uint32_t first, uint32_t max, cmd_t *c);

/* net.c, ble.c */
int net_command(cmd_t *c);
void net_reset(void);
void net_send(uint32_t sock, const uint32_t *ip_port_data, uint32_t len);
bool net_waiting(void);                 /* a packet is there, but no room for it */
void net_listen(void *arg);             /* a task: packets to push */
int net_open_sockets(void);
int ble_command(cmd_t *c);
void ble_reset(void);
void ble_push(void);                    /* the console starts anew: forget which value to push */
void ble_check(void);
