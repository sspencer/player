.DELETE_ON_ERROR:

OS := $(shell uname -s)
ifeq ($(OS),Darwin)
APP = Jukebox.app
BINARY = $(APP)/Contents/MacOS/jukebox
OBJC = clang
OBJCFLAGS ?= -Wall -Wextra -Werror -O2 -std=c23 -fobjc-arc

$(BINARY): main.m config.c config.h Info.plist ../web/icon-512.png Makefile
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	$(OBJC) $(OBJCFLAGS) main.m config.c -framework Cocoa -framework WebKit -framework IOKit -o "$@"
	cp Info.plist "$(APP)/Contents/"
	# Remove web resources from an older bundle when rebuilding in place.
	cd "$(APP)/Contents/Resources" && rm -f artwork.css setup.js cover.js
	mkdir -p Player.iconset
	for size in 16 32 128 256 512; do \
		sips -z $$size $$size ../web/icon-512.png --out "Player.iconset/icon_$${size}x$${size}.png" >/dev/null || exit 1; \
	done
	for size in 16 32 128 256; do \
		sips -z $$((size*2)) $$((size*2)) ../web/icon-512.png --out "Player.iconset/icon_$${size}x$${size}@2x.png" >/dev/null || exit 1; \
	done
	iconutil -c icns Player.iconset -o "$(APP)/Contents/Resources/Player.icns"
	rm -rf Player.iconset
	codesign --force --sign - "$(APP)"

install: $(BINARY)
	install -d "$(DESTDIR)$(HOME)/Applications"
	ditto "$(APP)" "$(DESTDIR)$(HOME)/Applications/$(APP)"

clean:
	rm -rf "$(APP)" Player.iconset
else
BINARY = jukebox
PREFIX ?= $(HOME)/.local
DATA_HOME = $(if $(XDG_DATA_HOME),$(XDG_DATA_HOME),$(HOME)/.local/share)
PKGS = gtk+-3.0 webkit2gtk-4.1
CFLAGS ?= -O2 -g
CPPFLAGS += $(shell pkg-config --cflags $(PKGS))
LDLIBS += $(shell pkg-config --libs $(PKGS))

$(BINARY): main.c config.c config.h Makefile
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c23 -Wall -Wextra $< config.c $(LDFLAGS) $(LDLIBS) -o $@

install: $(BINARY)
	install -Dm755 $(BINARY) "$(DESTDIR)$(PREFIX)/bin/$(BINARY)"
	install -Dm644 ../web/icon-512.png "$(DESTDIR)$(DATA_HOME)/icons/hicolor/512x512/apps/jukebox.png"
	install -d "$(DESTDIR)$(DATA_HOME)/applications"
	sed 's|@BINDIR@|$(PREFIX)/bin|g' jukebox.desktop.in > "$(DESTDIR)$(DATA_HOME)/applications/jukebox.desktop"

clean:
	$(RM) $(BINARY) player-client player-remote player
endif

.PHONY: clean test install
test: $(BINARY)
	sh ../tests/client.sh "./$<"
