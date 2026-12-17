CC ?= cc
CFLAGS ?= -Wall -Wextra -Werror -O2 -std=c11

player: player.c
	$(CC) $(CFLAGS) -o player player.c

test: player.c
	$(CC) $(CFLAGS) -DPLAYER_TEST -o player_test player.c
	./player_test
	rm -f player_test

clean:
	rm -f player player_test

.PHONY: test clean
