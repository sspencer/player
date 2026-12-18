ZIG ?= zig
OPTIMIZE ?= ReleaseSmall

player: *.zig index.html scripts/*
	$(ZIG) build-exe player.zig -lc -O $(OPTIMIZE) -femit-bin=$@

test:
	$(ZIG) test player.zig -lc

clean:
	rm -f player

.PHONY: test clean
