//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* The protocol: finds commands in the words from the console, has them done, and gives back the answer word by word.
 * While a command is done the link stands still, which the console takes as "wait". */
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "pocketlink.h"

#define HEADER_WORDS 4
#define LENGTH_MAX   32768              /* what the protocol allows; more is no command */

static uint32_t head[HEADER_WORDS], heads, body_got, body_len;
static uint32_t in[(DATA_MAX + 3) / 4 + 1], out[(DATA_MAX + 3) / 4 + 1];
static uint32_t answer[HEADER_WORDS + (DATA_MAX + 3) / 4], answer_len, answer_at;

static const uint32_t nop = (uint32_t)CLP_VERSION << CLP_WORD_VERSION_SHIFT;

void clp_restart(void)
{
    heads = body_got = body_len = answer_len = answer_at = 0;
}

static bool commands;

bool clp_heard(void) { return commands; }

bool clp_busy(void)
{
    return heads || answer_at < answer_len;
}

static bool wants_push, push_fresh;

bool clp_push(bool *fresh)
{
    if (!wants_push || clp_busy()) return false;
    wants_push = false;
    *fresh = push_fresh;
    return true;
}

static int control(cmd_t *c)
{
    if (c->opcode == PUSH_OPCODE) {
        if (c->in_len != 8 || get32(c->in) != PUSH_MAGIC) return CLP_STATUS_UNSUPPORTED;
        wants_push = true;
        push_fresh = get32(c->in + 4) != 0;
        put32(c, PUSH_MAGIC);
        return CLP_STATUS_OK;
    }
    if (c->opcode != CLP_CTRL_HELLO && c->opcode != CLP_CTRL_CAPS) return CLP_STATUS_OK;
    put32(c, CLP_CAP_NET | CLP_CAP_BLE | PUSH_CAP);
    put32(c, DATA_MAX);
    put32(c, CLP_DEFAULT_ALIGNMENT);
    put32(c, 0);
    return CLP_STATUS_OK;
}

static int manager(cmd_t *c)
{
    if (c->opcode != CLP_MANAGER_RESET_RUNTIME) return CLP_STATUS_UNSUPPORTED;
    ble_reset();
    net_reset();
    return CLP_STATUS_OK;
}

/* One at a time. A command of the task in push.c may still run when the console starts over in the old way. */
int clp_do(uint32_t channel, cmd_t *c)
{
    static SemaphoreHandle_t one;
    int status = CLP_STATUS_UNSUPPORTED;

    if (!one) one = xSemaphoreCreateMutex();
    if (channel == CLP_CH_CONTROL) return control(c);
    xSemaphoreTake(one, portMAX_DELAY);
    if (channel == CLP_CH_MANAGER) status = manager(c);
    else if (channel == CLP_CH_NET) status = net_command(c);
    else if (channel == CLP_CH_BLE) status = ble_command(c);
    xSemaphoreGive(one);
    if (status != CLP_STATUS_OK) c->out_len = 0;
    return status;
}

static void work(void)
{
    uint32_t len = head[1], channel = clp_word_channel(head[0]);
    cmd_t c = { .opcode = clp_word_opcode(head[0]), .in = (const uint8_t *)in, .in_len = len, .out = (uint8_t *)out };
    int status;

    wants_push = false;
    /* A handler may read a field that a short command left out. */
    if (len < DATA_MAX) memset((uint8_t *)in + len, 0, len + 32 < sizeof(in) ? 32 : sizeof(in) - len);
    if (len > DATA_MAX) status = CLP_STATUS_BAD_PACKET;
    else status = clp_do(channel, &c);

    answer_at = 0;
    answer_len = 1;
    if (!c.out_len) {
        answer[0] = clp_make_word(CLP_TYPE_ACK, channel, c.opcode, status);
        return;
    }
    answer[0] = clp_make_word(CLP_TYPE_RESPONSE, channel, c.opcode, status);
    answer[1] = c.out_len;
    answer[2] = head[2] & 0xffff0000u;  /* its number */
    answer[3] = 0;
    memset((uint8_t *)out + c.out_len, 0, -c.out_len & 3);
    memcpy(answer + HEADER_WORDS, out, (c.out_len + 3) & ~3u);
    answer_len = HEADER_WORDS + (c.out_len + 3) / 4;
}

uint32_t clp_word_in(uint32_t w)
{
    if (!heads) {
        if (clp_word_version(w) == CLP_VERSION && clp_word_type(w) == CLP_TYPE_COMMAND) {
            /* Also in the middle of an answer: then the console has given up on that one. */
            head[heads++] = w;
            commands = true;
            answer_at = answer_len = body_got = 0;
            return nop;
        }
        return answer_at < answer_len ? answer[answer_at++] : nop;
    }
    if (heads < HEADER_WORDS) {
        head[heads++] = w;
        if (heads < HEADER_WORDS) return nop;
        if (head[1] > LENGTH_MAX) { clp_restart(); return nop; }
        body_len = (head[1] + 3) / 4;
    } else {
        if (body_got < sizeof(in) / 4) in[body_got] = w;
        body_got++;
    }
    if (body_got < body_len) return nop;
    work();
    heads = 0;
    return answer[answer_at++];
}
