//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* The link to the console: words of 32 bits both ways at once, and we make the clock. The console's data line is low
 * before a word when it is ready for one, high when it is not (link_gba.v on the other side). */
#include "driver/gpio.h"
#include "esp_attr.h"
#include "esp_cpu.h"
#include "esp_rom_sys.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "hal/gpio_ll.h"
#include "pocketlink.h"

#define PIN_CLOCK 0
#define PIN_IN    1                     /* data from the console, and "ready" */
#define PIN_OUT   2
#define HALF_CYCLES (CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ / 4)    /* 0.25 us: 2 MHz */
#define SPIN_US   30                    /* the next word mostly comes at once */
#define SILENT_MS 1000                  /* within a command: the console is gone */
#define PUSH_SILENT_MS 300              /* within a frame */

static TaskHandle_t task;

static volatile bool edge, called;      /* the interrupt is for a call, not for "ready"; and there was one */

static bool ready(void) { return !gpio_ll_get_level(&GPIO, PIN_IN); }

static void IRAM_ATTR is_ready(void *arg)
{
    BaseType_t switch_now = pdFALSE;
    gpio_ll_intr_disable(&GPIO, PIN_IN);
    if (edge) called = true;
    vTaskNotifyGiveFromISR(task, &switch_now);
    portYIELD_FROM_ISR(switch_now);
}

void link_wake(void)
{
    if (task) xTaskNotifyGive(task);
}

static bool wait_ready(TickType_t ticks)
{
    int64_t end = esp_timer_get_time() + SPIN_US;

    while (esp_timer_get_time() < end) if (ready()) return true;
    ulTaskNotifyTake(pdTRUE, 0);
    do gpio_intr_enable(PIN_IN);
    while (!ready() && ulTaskNotifyTake(pdTRUE, ticks) && !ready());    /* link_wake() ends a wait too */
    gpio_intr_disable(PIN_IN);
    return ready();
}

static inline __attribute__((always_inline)) void half(void)
{
    uint32_t from = esp_cpu_get_cycle_count();
    while (esp_cpu_get_cycle_count() - from < HALF_CYCLES) { }
}

#define CLOCK(level) gpio_ll_set_level(&GPIO, PIN_CLOCK, level)
#define OUT(level)   gpio_ll_set_level(&GPIO, PIN_OUT, level)
#define IN()         gpio_ll_get_level(&GPIO, PIN_IN)
#define HALF()       half()
#include "bits.h"

static IRAM_ATTR uint32_t swap(uint32_t word) { return exchange(word); }

/* The console may be taking its word back just now. Then it waits PUSH_KICK_US, and this has to be over by that time. */
static IRAM_ATTR bool swap_alone(uint32_t word, uint32_t *in)
{
    static portMUX_TYPE lock = portMUX_INITIALIZER_UNLOCKED;
    bool there;

    portENTER_CRITICAL(&lock);
    there = ready();
    if (there) *in = exchange(word);
    portEXIT_CRITICAL(&lock);
    return there;
}

/* Quiet: until there is something to send, the console calls, or it is time to show that we are there. */
static void rest(void)
{
    if (!wait_ready(pdMS_TO_TICKS(PUSH_ALIVE_MS))) return;      /* its idle word is not there yet */
    called = false;
    edge = true;
    gpio_set_intr_type(PIN_IN, GPIO_INTR_POSEDGE);
    gpio_intr_enable(PIN_IN);
    if (!ready()) called = true;
    while (!called && !push_pending())
        if (!ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(net_waiting() ? 2 : PUSH_ALIVE_MS))) break;
    gpio_intr_disable(PIN_IN);
    edge = false;
    gpio_set_intr_type(PIN_IN, GPIO_INTR_LOW_LEVEL);
}

/* The push protocol, see chislink/push.h. Returns the first word of a command of the old one. */
static uint32_t push_run(void)
{
    uint32_t out = PUSH_IDLE, in;
    unsigned odd = 0;
    bool quiet = true;

    for (;;) {
        if (quiet && out == PUSH_IDLE && !odd) {
            rest();
            out = push_out();
        }
        if (!wait_ready(pdMS_TO_TICKS(PUSH_SILENT_MS))) { push_forget_in(); continue; }
        if (!quiet) in = swap(out);
        else if (!swap_alone(out, &in)) continue;
        esp_rom_delay_us(1);
        switch (push_in(in)) {
        case PUSH_WORD_OLD:
            push_end();
            return in;
        case PUSH_WORD_ODD:             /* it called: it has not heard our word */
            if (quiet && ++odd < 8) continue;
            odd = 0;
            push_bad();
            break;
        case PUSH_WORD_IDLE:
            quiet = out == PUSH_IDLE;
            odd = 0;
            break;
        case PUSH_WORD_DATA:
            quiet = false;
            odd = 0;
            break;
        }
        out = push_out();
    }
}

void link_run(void)
{
    const uint32_t nop = clp_make_word(CLP_TYPE_NOP, CLP_CH_CONTROL, CLP_CTRL_NOP, 0);
    uint32_t next = nop;
    bool push = false, fresh = false;

    task = xTaskGetCurrentTaskHandle();
    gpio_set_level(PIN_CLOCK, 1);
    gpio_set_level(PIN_OUT, 1);
    gpio_reset_pin(PIN_IN);
    gpio_set_direction(PIN_IN, GPIO_MODE_INPUT);
    gpio_config(&(gpio_config_t){ .pin_bit_mask = 1u << PIN_CLOCK | 1u << PIN_OUT, .mode = GPIO_MODE_OUTPUT });
    gpio_set_pull_mode(PIN_IN, GPIO_PULLUP_ONLY);               /* nobody there: not ready */
    gpio_set_intr_type(PIN_IN, GPIO_INTR_LOW_LEVEL);
    ESP_ERROR_CHECK(gpio_install_isr_service(0));
    gpio_isr_handler_add(PIN_IN, is_ready, 0);
    gpio_intr_disable(PIN_IN);

    for (;;) {
        if (wait_ready(clp_busy() ? pdMS_TO_TICKS(SILENT_MS) : portMAX_DELAY)) {
            next = clp_word_in(swap(next));
            esp_rom_delay_us(1);        /* the console takes "ready" back behind the last bit */
            if (clp_push(&fresh)) push = true;
            else if (push) {            /* that was the answer's last word */
                push = false;
                if (clp_busy()) continue;       /* it has started over */
                push_begin(fresh);
                next = clp_word_in(push_run());
            }
        } else if (clp_busy()) {
            clp_restart();
            next = nop;
        }
    }
}
