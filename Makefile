CC ?= cc
CFLAGS ?= -Wall -Wextra -Werror -O2 -std=c11

player: player.c index_html.h
	$(CC) $(CFLAGS) -o player player.c

index_html.h: index.html
	xxd -i index.html > $@

test: player.c index_html.h
	$(CC) $(CFLAGS) -DPLAYER_TEST -o player_test player.c
	./player_test
	rm -f player_test

clean:
	rm -f player player_test index_html.h

.PHONY: test clean
