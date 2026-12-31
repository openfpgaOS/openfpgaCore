# The network over a link cable or wireless adapters (hal/lan.c, cable.c, radio.c,
# netport.c) on this computer: two to four Pockets with link_gba.v, written again
# in C, on a cable or with adapters.  make -C test/lan
CC = cc
H  = ../../hal
CF = -DHOST_TEST -O1 -g -Wall -Wextra -fsanitize=undefined -fno-sanitize-recover=undefined -I. -I$(H) -I../../../api
SO = $(CC) $(CF) -shared -fPIC $(H)/lan.c
ALL = whole.c $(H)/cable.c $(H)/radio.c $(H)/netport.c
RUN = "/tmp/lan_test 1 1 1" "/tmp/lan_test 1 1 2" "/tmp/lan_test 1 1 4" "/tmp/radio_test 1 1 1" "/tmp/radio_test 1 1 2" "/tmp/radio_test 1 1 4" "/tmp/lan_unplug 1 1" "/tmp/radio_unplug 1 1" "/tmp/lan_boot 1 5" "/tmp/radio_boot 1 3"
test:
	$(SO) $(H)/cable.c -o /tmp/cable_pocket.so
	$(SO) $(H)/radio.c -o /tmp/radio_pocket.so
	$(SO) $(ALL) -o /tmp/whole_c_pocket.so
	$(SO) -DON_AIR $(ALL) -o /tmp/whole_r_pocket.so
	$(CC) $(CF) -rdynamic test.c -ldl -o /tmp/lan_test
	$(CC) $(CF) -DON_AIR -rdynamic test.c -ldl -o /tmp/radio_test
	$(CC) $(CF) -DMAIN='"unplug.h"' -rdynamic test.c -ldl -o /tmp/lan_unplug
	$(CC) $(CF) -DON_AIR -DMAIN='"unplug.h"' -rdynamic test.c -ldl -o /tmp/radio_unplug
	$(CC) $(CF) -DMAIN='"boot.h"' -rdynamic test.c -ldl -o /tmp/lan_boot
	$(CC) $(CF) -DON_AIR -DMAIN='"boot.h"' -rdynamic test.c -ldl -o /tmp/radio_boot
	$(CC) -O1 -g -Wall -Wextra -I$(H) -I../../../api port.c $(H)/netport.c -o /tmp/lan_port
	/tmp/lan_port && /tmp/lan_port chislink && /tmp/lan_port the choice && /tmp/lan_port at the boot
	printf '%s\n' $(RUN) | xargs -P 8 -I{} sh -c '{}'
.PHONY: test
