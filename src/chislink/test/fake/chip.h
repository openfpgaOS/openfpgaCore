// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
/* As much of the ESP32-C3 as main/link.c uses, for test/together.c. The names are Espressif's. */
#pragma once
#include "nimble.h"
#define IRAM_ATTR
#define CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ 160
#define ESP_ERROR_CHECK(x) ((void)(x))
enum { GPIO_MODE_INPUT, GPIO_MODE_OUTPUT, GPIO_PULLUP_ONLY, GPIO_INTR_LOW_LEVEL, GPIO_INTR_POSEDGE };
typedef struct { uint64_t pin_bit_mask; int mode; } gpio_config_t;
typedef int gpio_dev_t;
extern gpio_dev_t GPIO;
void gpio_ll_set_level(gpio_dev_t *g, int pin, uint32_t level);
int gpio_ll_get_level(gpio_dev_t *g, int pin);
void gpio_ll_intr_disable(gpio_dev_t *g, int pin);
void gpio_intr_enable(int pin);
void gpio_intr_disable(int pin);
void gpio_set_intr_type(int pin, int type);
void gpio_isr_handler_add(int pin, void (*isr)(void *), void *arg);
#define gpio_set_level(pin, level) gpio_ll_set_level(&GPIO, pin, level)
#define gpio_reset_pin(pin) ((void)0)
#define gpio_set_direction(pin, mode) ((void)0)
#define gpio_config(...) ((void)0)
#define gpio_set_pull_mode(pin, mode) ((void)0)
#define gpio_install_isr_service(flags) 0
int64_t esp_timer_get_time(void);
uint32_t esp_cpu_get_cycle_count(void);
void esp_rom_delay_us(uint32_t us);
