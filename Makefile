ODIN ?= odin
ODINFLAGS ?= -o:speed -vet

player: *.odin index.html scripts/*
	$(ODIN) build . $(ODINFLAGS) -out:$@

test:
	$(ODIN) test . -vet -out:player_test

clean:
	rm -f player player_test

.PHONY: test clean
