//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* A ChisLink that does two things for a console at the same time: UDP over Wi-Fi, and Bluetooth LE controllers. */
#include "driver/gpio.h"
#include "driver/usb_serial_jtag.h"
#include "esp_log.h"
#include "esp_system.h"
#include "nvs_flash.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "pocketlink.h"

static void link_task(void *arg) { link_run(); }

void app_main(void)
{
    esp_reset_reason_t why = esp_reset_reason();

    /* After a crash the USB port stays there for a while, so that a computer can write another firmware. */
    if (why == ESP_RST_PANIC || why == ESP_RST_INT_WDT || why == ESP_RST_TASK_WDT || why == ESP_RST_WDT) {
        ESP_LOGE("main", "crashed before, reason %d", why);
        vTaskDelay(pdMS_TO_TICKS(5000));
    }
    /* The maker's firmware does this at every start; what the pin is for is not known. */
    gpio_reset_pin(GPIO_NUM_8);
    gpio_set_direction(GPIO_NUM_8, GPIO_MODE_OUTPUT);
    gpio_set_level(GPIO_NUM_8, 0);
    /* The maker's firmware keeps things there too: never erase it. Without it only pairings are forgotten. */
    esp_err_t err = nvs_flash_init();
    if (err) ESP_LOGE("main", "nvs: %s", esp_err_to_name(err));
    conf_read_card();
    /* Above the main task, below Wi-Fi, Bluetooth and lwIP. */
    xTaskCreate(net_listen, "listen", 3072, 0, 11, 0);
    xTaskCreate(push_worker, "commands", 5120, 0, 9, 0);
    xTaskCreate(link_task, "link", 5120, 0, 10, 0);
    xTaskCreate(ble_search, "search", 3072, 0, 8, 0);
    wifi_start();
    vTaskDelay(pdMS_TO_TICKS(10000));
    if (!clp_heard() && usb_serial_jtag_is_connected()) ble_check();
}
