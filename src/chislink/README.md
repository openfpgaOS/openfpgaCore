# pocketlink

A small firmware for the ChisLink (ESP32-C3), for games on the Pocket: UDP over Wi-Fi and one Xbox Wireless Controller
over Bluetooth LE at the same time. It answers the same commands as the maker's firmware (ChisLink 1.1.4) for those two,
and nothing else: no file manager, web server or GBA functions.

* The Wi-Fi comes from `.chislink/chislink.conf` on the ChisLink's card, which is only read. It joins at power-up.
* Pairings go to the `nvs` partition. Nothing is ever erased or formatted.
* After a crash it waits 5 s before it starts again, so that a computer can reach it over USB.

`./build.sh` builds `build/pocketlink.bin` (needs Docker). `make -C test check` runs its code against the controller test
of the SDK (`PAD=` path to `chislinkpad`), with a pretend radio.

## Writing it, and going back

Only the program area, 0x10000 to 0x20ffff. Never `idf.py flash`, `erase-flash` or a merged image: bootloader, partition
table, `nvs`, `storage` and `identify` stay the maker's. Make a backup first (`read-flash 0 0x400000 backup.bin`).

    esptool --chip esp32c3 write-flash 0x10000 pocketlink.bin        # this firmware
    esptool --chip esp32c3 write-flash 0x10000 chislink-mcu.bin      # back to the maker's
