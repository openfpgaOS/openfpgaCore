idf_component_register(SRCS main.c clp.c push.c link.c conf.c wifi.c net.c ble.c
                       INCLUDE_DIRS . ../../firmware/os/shared
                       PRIV_REQUIRES bt nvs_flash esp_wifi esp_coex esp_netif esp_event esp_timer lwip fatfs sdmmc
                                     esp_driver_spi esp_driver_sdspi esp_driver_gpio esp_driver_usb_serial_jtag esp_app_format)
target_compile_options(${COMPONENT_LIB} PRIVATE -Wall -Wextra -Wno-unused-parameter)
