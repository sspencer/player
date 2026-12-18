# Player terminal remote

Control Music on your Mac from a terminal on another computer. The client
subscribes to the server’s `/events` stream and sends HTTP commands. Music
keeps playing through the Mac when you quit the remote.

## Run

Start [player](../README.md#quick-start) on the Mac. On the remote computer,
use Go 1.26 or newer to build the standalone client from this directory.
Replace the example hostname with your Mac’s LAN hostname or IP address.

```sh
go build -o player-tui .
./player-tui http://mac-mini.local:8888
```

The URL argument overrides `PLAYER_URL`. The default is
`http://127.0.0.1:8888`. To reuse an address in fish for the current session, run
`set -gx PLAYER_URL http://mac-mini.local:8888`.

If the Mac requires [authentication](../README.md#optional-authentication),
set `PLAYER_TOKEN` in the client’s environment. In fish, use
`read --silent --export --global PLAYER_TOKEN` to enter it without putting it
in your command history. Plain HTTP exposes tokens on the network. Use a
trusted HTTPS proxy or SSH tunnel for an encrypted connection.

## Controls

| Key | Action |
| --- | --- |
| Space | Play or pause |
| ← / → or P / N | Previous or next track |
| [ / ] | Seek back or ahead 10 seconds when duration is known |
| ↑ / ↓ or + / − | Raise or lower the Mac’s system volume by 5 points |
| M | Mute or unmute |
| S | Toggle shuffle |
| R | Cycle repeat mode |
| Q or Ctrl+C | Quit the remote |

Use lowercase letters. The layout adapts down to 34 columns by 10 rows.
Set `NO_COLOR=1` for monochrome output. If the Mac goes offline the client
keeps the last track visible and retries automatically. Commands are disabled
while disconnected.

## Development

The interface uses Bubble Tea and Lip Gloss. Run `go test ./...` from this
directory. The tests use a simulated server and leave Music untouched.
