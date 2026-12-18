OBJC = clang
OBJCFLAGS ?= -Wall -Wextra -Werror -O2 -std=c23 -fobjc-arc
SOURCES = Settings.m Music.m Server.m
INPUTS = Player.h $(SOURCES) index.html scripts/* web/*

player: main.m $(INPUTS)
	$(OBJC) $(OBJCFLAGS) main.m $(SOURCES) -framework Foundation -o $@

test: Tests.m $(INPUTS)
	$(OBJC) $(OBJCFLAGS) Tests.m $(SOURCES) -framework Foundation -o player_test
	./player_test

clean:
	rm -f player player_test

.PHONY: test clean
