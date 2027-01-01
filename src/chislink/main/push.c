//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* The push protocol (chislink/push.h), frames out and in. link.c takes and brings the words. News comes from other
 * tasks: controller reports from NimBLE's, packets from the one in net.c, answers from the one that does commands here,
 * so that the link goes on while a controller is being connected. */
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "pocketlink.h"

#define PACKETS   4
#define PADS      8
#define PAD_WORDS 8

static volatile bool on;
static portMUX_TYPE lock = portMUX_INITIALIZER_UNLOCKED;

/* out */
static uint32_t pads[PADS][PAD_WORDS], pad_now[PAD_WORDS];
static uint8_t pad_len[PADS];
static volatile unsigned pad_head, pad_tail;
static volatile bool gone, bad;
static struct { uint32_t words[2 + UDP_MAX / 4], bytes; int sock; } packets[PACKETS];   /* IP, port, data */
static volatile unsigned packet_head, packet_tail;
static uint32_t packet_at;                              /* bytes of the oldest one that are gone already */
static uint8_t given[PUSH_SOCKETS];                     /* packets, as the console counts what it took */
static volatile uint8_t taken[PUSH_SOCKETS];
static volatile int opened;                             /* the console counts this one from 0 once it has the answer */
static volatile unsigned session;
static unsigned room_session;
static const uint32_t *out;
static uint32_t out_left;

/* in */
#define IN_WORDS (2 + UDP_MAX / 4)
static uint32_t in[IN_WORDS], in_head, in_sum, in_got, in_left;

/* commands, by a task of their own */
static TaskHandle_t worker;
static uint32_t next_cmd[PUSH_COMMAND_MAX / 4 + 1], next_len;
static uint32_t cmd[PUSH_COMMAND_MAX / 4 + 9], answer[1 + DATA_MAX / 4 + 1], answer_len;
static volatile bool answer_ready;

bool push_on(void) { return on; }

/* ------------------------------------------------------------ from the tasks */

/* A report takes the place of the oldest one when the console does not listen. */
void push_pad(const void *data, uint32_t len)
{
    if (len > sizeof(pads[0])) len = sizeof(pads[0]);
    portENTER_CRITICAL(&lock);
    if (pad_head - pad_tail == PADS) pad_tail++;
    memset(pads[pad_head % PADS], 0, sizeof(pads[0]));
    memcpy(pads[pad_head % PADS], data, len);
    pad_len[pad_head % PADS] = (uint8_t)len;
    pad_head++;
    portEXIT_CRITICAL(&lock);
    link_wake();
}

void push_gone(void)
{
    gone = true;
    link_wake();
}

/* Where to put the next packet of a socket, address and port first; 0 while the console or we have no room. */
uint32_t *push_room(int sock)
{
    room_session = session;
    if (!on || sock < 1 || sock > PUSH_SOCKETS || packet_head - packet_tail == PACKETS ||
        (uint8_t)(given[sock - 1] - taken[sock - 1]) >= PUSH_WINDOW) return 0;
    return packets[packet_head % PACKETS].words;
}

void push_packet(int sock, uint32_t bytes)
{
    portENTER_CRITICAL(&lock);
    if (on && room_session == session) {
        packets[packet_head % PACKETS].bytes = bytes;
        packets[packet_head % PACKETS].sock = sock;
        given[sock - 1]++;
        packet_head++;
    }
    portEXIT_CRITICAL(&lock);
    link_wake();
}

/* Packets of a socket that are still here. The console will count them all. */
static uint8_t queued(int sock)
{
    uint8_t n = 0;
    for (unsigned i = packet_tail; i != packet_head; i++) n += packets[i % PACKETS].sock == sock;
    return n;
}

/* A new socket. Packets for the one before, with the same number, may be on their way: see push_out. */
void push_opened(int sock)
{
    if (sock >= 1 && sock <= PUSH_SOCKETS) opened = sock;
}

void push_worker(void *arg)
{
    worker = xTaskGetCurrentTaskHandle();
    for (;;) {
        cmd_t c = { .in = (const uint8_t *)(cmd + 1), .out = (uint8_t *)(answer + 1) };
        int status;

        ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(100));
        if (!next_len) continue;
        while (answer_ready) vTaskDelay(1);
        portENTER_CRITICAL(&lock);
        memset(cmd, 0, sizeof(cmd));            /* a handler may read a field that a short command left out */
        memcpy(cmd, next_cmd, next_len);
        c.in_len = next_len - 4;
        next_len = 0;
        portEXIT_CRITICAL(&lock);
        c.opcode = (uint8_t)(cmd[0] >> 16);
        status = clp_do(cmd[0] >> 24, &c);
        answer[0] = (cmd[0] & 0xffffffu) | (uint32_t)status << 24;
        answer_len = 4 + c.out_len;
        answer_ready = true;
        link_wake();
    }
}

/* ------------------------------------------------------------- from the link */

void push_begin(bool fresh)
{
    if (fresh) { ble_push(); net_reset(); }
    portENTER_CRITICAL(&lock);
    session++;
    pad_tail = pad_head;
    gone = bad = false;
    packet_at = 0;
    if (fresh) packet_tail = packet_head;
    opened = 0;
    for (int i = 0; i < PUSH_SOCKETS; i++) { given[i] = queued(i + 1); taken[i] = 0; }
    out_left = in_left = 0;
    next_len = 0;
    answer_ready = false;
    on = true;
    portEXIT_CRITICAL(&lock);
}

void push_end(void) { on = false; }

bool push_pending(void)
{
    return out_left || bad || gone || answer_ready || pad_head != pad_tail || packet_head != packet_tail;
}

static uint32_t frame(uint32_t type, uint32_t sock, const uint32_t *data, uint32_t bytes)
{
    uint32_t sum = 0;

    out = data;
    out_left = (bytes + 3) / 4;
    for (uint32_t i = 0; i < out_left; i++) sum = push_sum(sum, data[i]);
    return push_header(type, sock, bytes, sum);
}

/* The next word for the console. */
uint32_t push_out(void)
{
    static enum { OTHER, ANSWER, PACKET } what;

    if (out_left) {
        uint32_t w = *out++;
        if (--out_left) return w;
        if (what == ANSWER) answer_ready = false;
        if (what == PACKET) { packet_at = 0; packet_tail++; }
        return w;
    }
    what = OTHER;
    if (pad_head != pad_tail) {
        uint32_t len;
        portENTER_CRITICAL(&lock);
        len = pad_len[pad_tail % PADS];
        memcpy(pad_now, pads[pad_tail % PADS], sizeof(pad_now));
        pad_tail++;
        portEXIT_CRITICAL(&lock);
        return frame(PUSH_PAD, 0, pad_now, len);
    }
    if (bad) { bad = false; return frame(PUSH_BAD, 0, 0, 0); }
    if (gone) { gone = false; return frame(PUSH_GONE, 0, 0, 0); }
    if (answer_ready) {
        what = ANSWER;
        if (opened) {
            portENTER_CRITICAL(&lock);
            given[opened - 1] = queued(opened);
            taken[opened - 1] = 0;
            opened = 0;
            portEXIT_CRITICAL(&lock);
        }
        memset((uint8_t *)answer + answer_len, 0, -answer_len & 3);
        return frame(PUSH_ANSWER, 0, answer, answer_len);
    }
    if (packet_head != packet_tail) {
        unsigned i = packet_tail % PACKETS;
        const uint32_t *from = packets[i].words + packet_at / 4;
        uint32_t left = packets[i].bytes - packet_at;

        if (left > PUSH_PART) {
            packet_at += PUSH_PART;
            return frame(PUSH_PIECE, (uint32_t)packets[i].sock, from, PUSH_PART);
        }
        what = PACKET;
        return frame(PUSH_PACKET, (uint32_t)packets[i].sock, from, left);
    }
    return PUSH_IDLE;
}

static void frame_in(void)
{
    uint32_t bytes = PUSH_BYTES(in_head);

    if (!push_good(in_head, in_sum)) {
        bad = true;
    } else if (PUSH_TYPE(in_head) == PUSH_PACKET && bytes >= 8 && bytes <= sizeof(in)) {
        net_send(PUSH_SOCK(in_head), in, bytes - 8);
    } else if (PUSH_TYPE(in_head) == PUSH_COMMAND && bytes >= 4 && bytes <= sizeof(next_cmd)) {
        portENTER_CRITICAL(&lock);
        memcpy(next_cmd, in, bytes);
        next_len = bytes;
        portEXIT_CRITICAL(&lock);
        if (worker) xTaskNotifyGive(worker);
    } else {
        bad = true;
    }
}

/* A word from the console. */
push_word_t push_in(uint32_t w)
{
    if (in_left) {
        if (in_got < IN_WORDS) in[in_got] = w;
        in_got++;
        in_sum = push_sum(in_sum, w);
        if (!--in_left) frame_in();
        return PUSH_WORD_DATA;
    }
    if (push_is_idle(w)) {
        for (int i = 0; i < PUSH_SOCKETS; i++) taken[i] = PUSH_TAKEN(w, i + 1);
        return PUSH_WORD_IDLE;
    }
    if (PUSH_IS_HEADER(w)) {
        in_head = w;
        in_sum = in_got = 0;
        in_left = PUSH_WORDS(w);
        if (!in_left) frame_in();
        return PUSH_WORD_DATA;
    }
    return clp_word_version(w) == CLP_VERSION && clp_word_type(w) == CLP_TYPE_COMMAND ? PUSH_WORD_OLD : PUSH_WORD_ODD;
}

void push_bad(void) { bad = true; }

/* The console was silent within a frame: it has started over. */
void push_forget_in(void) { in_left = 0; }
