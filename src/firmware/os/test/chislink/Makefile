# The ChisLink driver (hal/chislink.c) on this computer against a pretend
# ChisLink with a controller and an echo server: make -C test/chislink
CC = cc
test: test.c host_test.h ../../hal/chislink.c ../../hal/chislink.h
	$(CC) -DHOST_TEST -O1 -g -Wall -Wextra -fsanitize=address,undefined -fno-sanitize-recover=undefined \
	  -I. -I../../hal -I../../shared -I../../../api test.c ../../hal/chislink.c -o /tmp/chislink_test
	/tmp/chislink_test
.PHONY: test
