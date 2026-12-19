OBJC = clang
OBJCFLAGS ?= -Wall -Wextra -Werror -O2 -std=c23 -fobjc-arc
SOURCES = Settings.m Music.m Server.m
INPUTS = main.m Player.h $(SOURCES) index.html scripts/* web/*
# Stable across restarts and identical builds, including uncommitted edits.
BUILD_ID = $(word 1,$(shell cat $(INPUTS) | shasum -a 256))
VERSION_FLAG = -DPLAYER_BUILD_ID='"$(BUILD_ID)"'

player: $(INPUTS) Makefile
	$(OBJC) $(OBJCFLAGS) $(VERSION_FLAG) main.m $(SOURCES) -framework Foundation -o $@.tmp && mv $@.tmp $@

watch: player
	watchexec -r -d 200ms --no-vcs-ignore -w ./player -- ./player

test: Tests.m $(INPUTS)
	$(OBJC) $(OBJCFLAGS) $(VERSION_FLAG) Tests.m $(SOURCES) -framework Foundation -o player_test
	./player_test

clean:
	rm -f player player.tmp player_test

.PHONY: watch test clean
