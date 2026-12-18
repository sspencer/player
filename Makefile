.PHONY: player test clean

player:
	cargo build --release --locked
	cp target/release/player ./player

test:
	cargo test --locked

clean:
	cargo clean
	rm -f player
