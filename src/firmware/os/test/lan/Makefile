# The link cable network (hal/lan.c, hal/cable.c) on this computer: two to four
# Pockets with link_gba.v, written again in C, on a cable.  make -C test/lan
CC = cc
CF = -DHOST_TEST -O1 -g -Wall -Wextra -fsanitize=undefined -fno-sanitize-recover=undefined -I. -I../../hal -I../../../api
test: test.c port.c ../../hal/netport.c host_test.h ../../hal/lan.c ../../hal/lan.h ../../hal/cable.c ../../hal/cable.h
	$(CC) $(CF) -shared -fPIC ../../hal/lan.c ../../hal/cable.c -o /tmp/lan_pocket.so
	$(CC) $(CF) -rdynamic test.c -ldl -o /tmp/lan_test
	$(CC) -O1 -g -Wall -Wextra -I../../hal -I../../../api port.c ../../hal/netport.c -o /tmp/lan_port
	/tmp/lan_port && /tmp/lan_port chislink
	/tmp/lan_test 1 1 1 & a=$$!; /tmp/lan_test 1 1 2 & b=$$!; /tmp/lan_test 1 1 4 & c=$$!; \
	wait $$a && wait $$b && wait $$c
.PHONY: test
