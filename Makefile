CC ?= cc
CFLAGS ?= -Wall -Wextra -Werror -O2 -std=c23

player: player.c index.html
	$(CC) $(CFLAGS) -o player player.c

test: player.c index.html
	$(CC) $(CFLAGS) -DPLAYER_TEST -o player_test player.c
	./player_test
	rm -f player_test

clean:
	rm -f player player_test

.PHONY: test clean
