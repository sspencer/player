.PHONY: player test clean

player:
	go build -o player .

test:
	go test -race -v ./...

clean:
	rm -f player
