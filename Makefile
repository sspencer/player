OS := $(shell uname -s)
PREFIX ?= $(HOME)/.local

all: client
install: install-client
ifeq ($(OS),Darwin)
all: server
server: player
install-server: player
	install -d "$(DESTDIR)$(PREFIX)/bin"
	install -m 755 player "$(DESTDIR)$(PREFIX)/bin/player"
else
server install-server:
	@echo "The Player server requires macOS." >&2
	@exit 1
endif

ifeq ($(SERVER),1)
install: install-server
endif

install-client:
	$(MAKE) -C client install

.PHONY: all server install install-client install-server

OBJC = clang
OBJCFLAGS ?= -Wall -Wextra -Werror -O2 -std=c23 -fobjc-arc
FRAMEWORKS = -framework Foundation -framework Network -framework Security -framework CoreAudio -framework CoreGraphics -framework ImageIO
SOURCES = Artwork.m AudioOutput.m Settings.m Music.m Server.m Connection.m
INPUTS = main.m Player.h $(SOURCES) index.html scripts/* web/*
# Stable across restarts and identical builds, including uncommitted edits.
BUILD_ID = $(word 1,$(shell cat $(INPUTS) | shasum -a 256))
VERSION_FLAG = -DPLAYER_BUILD_ID='"$(BUILD_ID)"'

player: $(INPUTS) Makefile
	$(OBJC) $(OBJCFLAGS) $(VERSION_FLAG) main.m $(SOURCES) $(FRAMEWORKS) -o $@.tmp && mv $@.tmp $@

RUN_PLAYER = ./player --tls "$(HOME)/.config/player/player.p12"

run: player
	$(RUN_PLAYER)

watch: player
	watchexec -r -d 200ms --no-vcs-ignore -w ./player -- $(RUN_PLAYER)

test: Tests.m $(INPUTS)
	$(OBJC) $(OBJCFLAGS) $(VERSION_FLAG) Tests.m $(SOURCES) $(FRAMEWORKS) -o player_test
	./player_test

client:
	$(MAKE) -C client

clean:
	$(MAKE) -C client clean
	rm -f player player.tmp player_test player_https_test Player.alfredworkflow

# Package the Alfred workflow. Open the result to install it in Alfred.
alfred: Player.alfredworkflow

Player.alfredworkflow: alfred/workflow/*
	rm -f $@
	cd alfred/workflow && zip -q -X -r ../../$@ info.plist icon.png player.sh

test-https: $(INPUTS)
	$(OBJC) $(OBJCFLAGS) $(VERSION_FLAG) main.m $(SOURCES) $(FRAMEWORKS) -o player_https_test
	sh tests/https.sh ./player_https_test

.PHONY: client run watch test test-https clean alfred
