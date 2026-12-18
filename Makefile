OBJC = clang
OBJCFLAGS ?= -Wall -Wextra -Werror -O2 -std=c23 -fobjc-arc
SOURCES = Settings.m Music.m Server.m
INPUTS = Player.h $(SOURCES) index.html scripts/* web/*

player: main.m $(INPUTS)
	$(OBJC) $(OBJCFLAGS) main.m $(SOURCES) -framework Foundation -o $@.tmp && mv $@.tmp $@

watch: player
	watchexec -r -d 200ms --no-vcs-ignore -w ./player -- ./player

test: Tests.m $(INPUTS)
	$(OBJC) $(OBJCFLAGS) Tests.m $(SOURCES) -framework Foundation -o player_test
	./player_test

clean:
	rm -f player player.tmp player_test

.PHONY: watch test clean
