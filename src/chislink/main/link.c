//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* The link to the console: words of 32 bits both ways at once, and we make the clock. The console's data line is low
 * before a word when it is ready for one, high when it is not (link_gba.v on the other side). */
#include "driver/gpio.h"
#include "driver/spi_master.h"
#include "esp_attr.h"
#include "esp_rom_sys.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "hal/gpio_ll.h"
#include "pocketlink.h"

#define PIN_CLOCK 0
#define PIN_IN    1                     /* data from the console, and "ready" */
#define PIN_OUT   2
#define CLOCK_HZ  2000000
#define SPIN_US   30                    /* the next word mostly comes at once */
#define SILENT_MS 1000                  /* within a command: the console is gone */

static TaskHandle_t task;
static spi_device_handle_t link;

static bool ready(void) { return !gpio_ll_get_level(&GPIO, PIN_IN); }

static void IRAM_ATTR is_ready(void *arg)
{
    BaseType_t switch_now = pdFALSE;
    gpio_ll_intr_disable(&GPIO, PIN_IN);
    vTaskNotifyGiveFromISR(task, &switch_now);
    portYIELD_FROM_ISR(switch_now);
}

static bool wait_ready(TickType_t ticks)
{
    int64_t end = esp_timer_get_time() + SPIN_US;

    while (esp_timer_get_time() < end) if (ready()) return true;
    ulTaskNotifyTake(pdTRUE, 0);
    gpio_intr_enable(PIN_IN);
    if (!ulTaskNotifyTake(pdTRUE, ticks)) gpio_intr_disable(PIN_IN);
    return ready();
}

static uint32_t swap(uint32_t word)
{
    spi_transaction_t t = { .flags = SPI_TRANS_USE_TXDATA | SPI_TRANS_USE_RXDATA, .length = 32 };

    word = __builtin_bswap32(word);     /* the highest bit goes first */
    memcpy(t.tx_data, &word, 4);
    ESP_ERROR_CHECK(spi_device_polling_transmit(link, &t));
    memcpy(&word, t.rx_data, 4);
    return __builtin_bswap32(word);
}

void link_run(void)
{
    spi_bus_config_t bus = { .mosi_io_num = PIN_OUT, .miso_io_num = PIN_IN, .sclk_io_num = PIN_CLOCK,
                             .quadwp_io_num = -1, .quadhd_io_num = -1 };
    /* The clock rests high, bits change on its fall and count on its rise. */
    spi_device_interface_config_t dev = { .mode = 3, .clock_speed_hz = CLOCK_HZ, .spics_io_num = -1, .queue_size = 1 };
    const uint32_t nop = clp_make_word(CLP_TYPE_NOP, CLP_CH_CONTROL, CLP_CTRL_NOP, 0);
    uint32_t next = nop;

    task = xTaskGetCurrentTaskHandle();
    ESP_ERROR_CHECK(spi_bus_initialize(SPI2_HOST, &bus, SPI_DMA_DISABLED));
    ESP_ERROR_CHECK(spi_bus_add_device(SPI2_HOST, &dev, &link));
    ESP_ERROR_CHECK(spi_device_acquire_bus(link, portMAX_DELAY));
    gpio_set_pull_mode(PIN_IN, GPIO_PULLUP_ONLY);               /* nobody there: not ready */
    gpio_set_intr_type(PIN_IN, GPIO_INTR_LOW_LEVEL);
    ESP_ERROR_CHECK(gpio_install_isr_service(0));
    gpio_isr_handler_add(PIN_IN, is_ready, 0);
    gpio_intr_disable(PIN_IN);

    for (;;) {
        if (wait_ready(clp_busy() ? pdMS_TO_TICKS(SILENT_MS) : portMAX_DELAY)) {
            next = clp_word_in(swap(next));
            esp_rom_delay_us(1);        /* the console takes "ready" back behind the last bit */
        } else if (clp_busy()) {
            clp_restart();
            next = nop;
        }
    }
}
