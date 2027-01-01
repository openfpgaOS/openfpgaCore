# The firmware's own code against the console's test program, on this computer.
# PAD: src/apps/chislinkpad of the openfpgaOS SDK.
PAD ?= ../../../../openfpgaos/openfpgasdk/src/apps/chislinkpad
CC = gcc
check:
	$(CC) -O1 -g -Wall -fsanitize=undefined bits.c -o /tmp/pocketlink-bits
	/tmp/pocketlink-bits
	$(CC) -g -Wall -Wno-pointer-to-int-cast -Wno-int-to-pointer-cast -fsanitize=address,undefined -DHOST_TEST -DSERVER_IP=0x7F000003 -Ifake -I../main -I../../firmware/os/shared -I$(PAD)/chislink/include -I$(PAD) \
		sim.c radio.c ../main/clp.c ../main/push.c ../main/conf.c ../main/net.c ../main/ble.c $(PAD)/main.c $(PAD)/chislink/*.c -o /tmp/pocketlink-sim
	/tmp/pocketlink-sim
# The OS's driver and this firmware on one wire: first as before, for the numbers, then pushing.
OS = ../../firmware/os
together:
	$(CC) -O2 -g -Wall -Wno-pointer-to-int-cast -Wno-int-to-pointer-cast -fsanitize=undefined -DHOST_TEST -Dselect=fake_select -c ../main/net.c -Ifake -I../main -I$(OS)/shared -o /tmp/pocketlink-net.o
	$(CC) -O2 -g -Wall -Wno-pointer-to-int-cast -Wno-int-to-pointer-cast -fsanitize=undefined -DHOST_TEST -Ifake -I../main -I$(OS)/test/chislink -I$(OS) -I$(OS)/hal -I$(OS)/shared -I$(OS)/../api \
		together.c radio.c ../main/clp.c ../main/push.c ../main/link.c ../main/ble.c $(OS)/hal/chislink.c /tmp/pocketlink-net.o -o /tmp/pocketlink-together
	/tmp/pocketlink-together old
	/tmp/pocketlink-together push
.PHONY: check together
