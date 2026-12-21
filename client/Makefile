.DELETE_ON_ERROR:

ifeq ($(shell uname -s),Darwin)
APP = Player Client.app
BINARY = Player\ Client.app/Contents/MacOS/player-client
OBJC = clang
OBJCFLAGS ?= -Wall -Wextra -Werror -O2 -std=c23 -fobjc-arc

$(BINARY): main.m Info.plist ../web/icon-512.png Makefile
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	$(OBJC) $(OBJCFLAGS) main.m -framework Cocoa -framework WebKit -framework IOKit -o "$@"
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

clean:
	rm -rf "$(APP)" Player.iconset
else
BINARY = player-client
PKGS = gtk+-3.0 webkit2gtk-4.1
CFLAGS ?= -O2 -g
CPPFLAGS += $(shell pkg-config --cflags $(PKGS))
LDLIBS += $(shell pkg-config --libs $(PKGS))

$(BINARY): main.c Makefile
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c23 -Wall -Wextra $< $(LDFLAGS) $(LDLIBS) -o $@

clean:
	$(RM) player-client player-remote player
endif

.PHONY: clean test
test: $(BINARY)
	sh ../tests/client.sh "./$<"
