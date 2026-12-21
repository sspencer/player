PKGS = gtk+-3.0 webkit2gtk-4.1
CFLAGS ?= -O2 -g
CPPFLAGS += $(shell pkg-config --cflags $(PKGS))
LDLIBS += $(shell pkg-config --libs $(PKGS))

player-remote: main.c artwork.css cover.js
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c23 -Wall -Wextra $< $(LDFLAGS) $(LDLIBS) -o $@

.PHONY: clean
clean:
	$(RM) player-remote player
