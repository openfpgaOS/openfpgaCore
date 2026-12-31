# The firmware's own code against the console's test program, on this computer.
# PAD: src/apps/chislinkpad of the openfpgaOS SDK.
PAD ?= ../../../../openfpgaos/openfpgasdk/src/apps/chislinkpad
CC = gcc
check:
	$(CC) -O1 -g -Wall -fsanitize=undefined bits.c -o /tmp/pocketlink-bits
	/tmp/pocketlink-bits
	$(CC) -g -Wall -Wno-pointer-to-int-cast -Wno-int-to-pointer-cast -fsanitize=address,undefined -DHOST_TEST -DSERVER_IP=0x7F000003 -Ifake -I../main -I$(PAD)/chislink/include -I$(PAD) \
		sim.c ../main/clp.c ../main/conf.c ../main/net.c ../main/ble.c $(PAD)/main.c $(PAD)/chislink/*.c -o /tmp/pocketlink-sim
	/tmp/pocketlink-sim
.PHONY: check
