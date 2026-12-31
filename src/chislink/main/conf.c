//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* The settings of the maker's firmware, .chislink/chislink.conf on the ChisLink's card. Only read, never written. */
#include <stdio.h>
#include <stdlib.h>
#include "pocketlink.h"

conf_t conf = { .lazy = true, .saving = true, .web = true };

static bool yes(const char *v) { return !strcmp(v, "true") || !strcmp(v, "TRUE") || !strcmp(v, "ON") || !strcmp(v, "YES") || !strcmp(v, "1") || !strcmp(v, "yes") || !strcmp(v, "on"); }

/* The maker's firmware writes the password as "CHISPASS:" and hex digits, each byte with 0x5A in it. */
static void password(const char *v)
{
    unsigned n = 0, b;

    if (strncmp(v, "CHISPASS:", 9)) { snprintf(conf.pass, sizeof(conf.pass), "%s", v); return; }
    for (v += 9; n < sizeof(conf.pass) - 1 && v[0] && v[1] && sscanf(v, "%2x", &b) == 1; v += 2) conf.pass[n++] = (char)(b ^ 0x5A);
    conf.pass[n] = 0;
}

void conf_line(char *s)
{
    char *v = strchr(s, '=');
    size_t n = strcspn(s, "\r\n");

    if (!v || *s == '#' || *s == ';') return;
    s[n] = 0;
    *v++ = 0;
    while (*s == ' ' || *s == '\t') s++;
    for (n = strlen(s); n && (s[n - 1] == ' ' || s[n - 1] == '\t'); ) s[--n] = 0;
    if (!strcmp(s, "wifi_ssid")) snprintf(conf.ssid, sizeof(conf.ssid), "%s", v);
    else if (!strcmp(s, "wifi_pass")) password(v);
    else {
        while (*v == ' ') v++;
        for (n = strlen(v); n && v[n - 1] == ' '; ) v[--n] = 0;
        if (!strcmp(s, "wifi_disable")) conf.disable = yes(v);
        else if (!strcmp(s, "wifi_lazy_connect")) conf.lazy = yes(v);
        else if (!strcmp(s, "wifi_power_save")) conf.saving = yes(v);
        else if (!strcmp(s, "wifi_web_server")) conf.web = yes(v);
        else if (!strcmp(s, "wifi_max_power_adjust")) conf.power = atoi(v);
    }
}

#ifndef HOST_TEST
#include "driver/sdspi_host.h"
#include "esp_log.h"
#include "esp_vfs_fat.h"
#include "sdmmc_cmd.h"

/* The card and the link share the chip's one SPI block: the card first, once. */
void conf_read_card(void)
{
    static char line[160];
    spi_bus_config_t bus = { .mosi_io_num = 6, .miso_io_num = 5, .sclk_io_num = 4, .quadwp_io_num = -1, .quadhd_io_num = -1 };
    sdspi_device_config_t slot = SDSPI_DEVICE_CONFIG_DEFAULT();
    sdmmc_host_t host = SDSPI_HOST_DEFAULT();
    esp_vfs_fat_mount_config_t mount = { .format_if_mount_failed = false, .max_files = 1 };
    sdmmc_card_t *card;
    esp_err_t err;
    FILE *f;

    host.max_freq_khz = 10000;
    slot.gpio_cs = 7;
    slot.host_id = SPI2_HOST;
    if ((err = spi_bus_initialize(SPI2_HOST, &bus, SPI_DMA_CH_AUTO))) { ESP_LOGE("conf", "bus: %s", esp_err_to_name(err)); return; }
    for (int i = 0; i < 3; i++)
        if (!(err = esp_vfs_fat_sdspi_mount("/sd", &host, &slot, &mount, &card))) break;
    if (err) ESP_LOGE("conf", "card: %s", esp_err_to_name(err));
    else {
        if ((f = fopen("/sd/.chislink/chislink.conf", "r"))) {
            while (fgets(line, sizeof(line), f)) conf_line(line);
            fclose(f);
            conf.there = conf.ssid[0] != 0;
        }
        memset(line, 0, sizeof(line));
        ESP_LOGI("conf", "file %s, network name %s", f ? "read" : "missing", conf.there ? "set" : "missing");
        esp_vfs_fat_sdcard_unmount("/sd", card);
    }
    spi_bus_free(SPI2_HOST);
}
#endif
