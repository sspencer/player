# player

`player` is a small HTTP server for macOS. Use it to check what's playing in
Music, toggle playback, skip to the next track, or adjust your Mac's system
volume from a script or another device.

**Run it only on a trusted network.** The server listens on all IPv4 interfaces
(`0.0.0.0`). By default, anyone who can reach the port can read track and
server details, control playback, and change the system volume. You can
[require a shared token](#optional-authentication) for all requests.

## Quick start

You'll need macOS with the Music app, `make`, and a C11 compiler. The Xcode
Command Line Tools provide the build tools. At runtime, `player` uses the
system's `/usr/bin/osascript`.

Build and start the server from the repository root.

```sh
make
./player
```

In another terminal, check the current track on the default port.

```sh
curl http://127.0.0.1:8888/info
```

If macOS asks for permission to control Music, allow it to enable playback
commands. Press **Ctrl+C** in the server terminal to stop `player`.

## Optional authentication

Set `PLAYER_TOKEN` before starting the server to require an
`Authorization: Bearer <token>` header on every endpoint, including `/info`.
For example, generate a random token and start the server in the background.

```sh
export PLAYER_TOKEN="$(openssl rand -hex 32)"
./player &
player_pid=$!
```

In the same shell, send the token with each request.

```sh
curl -H "Authorization: Bearer $PLAYER_TOKEN" http://127.0.0.1:8888/info
curl -H "Authorization: Bearer $PLAYER_TOKEN" -X POST http://127.0.0.1:8888/play
```

Missing, incorrect, or duplicate credentials return HTTP 401. Tokens are
case-sensitive. An empty or invalid `PLAYER_TOKEN` prevents startup. Use
1–1024 [bearer token characters](https://www.rfc-editor.org/rfc/rfc6750.html#section-2.1).
To stop this example, run `kill "$player_pid"`. Run `unset PLAYER_TOKEN`
before restarting to disable authentication.

**Plain HTTP exposes the token to anyone who can observe the traffic.**
Use an encrypted connection such as an SSH tunnel when sending the token
over a network. See [bearer token security guidance](https://www.rfc-editor.org/rfc/rfc6750.html#section-5.3).

## HTTP API

Every endpoint accepts both `GET` and `POST`. The examples use `POST` for
commands that change playback or volume.

| Path | Action | Success response |
| --- | --- | --- |
| `/info` | Get server details, Music state, and the current track | JSON |
| `/play` | Toggle between play and pause | Plain text `ok` |
| `/next` | Skip to the next track and return the updated state | JSON |
| `/volume/up` | Raise the Mac's output volume | Plain text `ok` |
| `/volume/down` | Lower the Mac's output volume | Plain text `ok` |

```sh
curl -X POST http://127.0.0.1:8888/play
curl -X POST http://127.0.0.1:8888/next
curl -X POST 'http://127.0.0.1:8888/volume/down?amount=10'
```

The volume endpoints change the system output by **5 points** by default.
Set `amount` to an integer from 1 to 100 to change the step. The resulting
volume stays between 0 and 100. An invalid `amount` returns HTTP 400.

`/info` and `/next` return three top-level JSON fields.

- `server` includes the hostname, port, process ID, start time, uptime, and endpoint list.
- `music` includes `running` and any available Music properties, such as `playerState`.
- `track` contains available track metadata, such as `name` and `artist`, or `null` if unavailable.

When Music is closed, `/info` returns `music.running` as `false` and `track`
as `null` without opening the app.

## Port configuration

`player` uses the first available setting in this order.

1. Command line — `./player -p 9000`, `./player --port 9000`, `./player --port=9000`, or `./player 9000`
2. Environment variable — `PLAYER_PORT=9000 ./player`
3. Config file — `~/.config/player/config.ini`
4. Default — `8888`

To keep a custom port across runs, add a line like this to the config file.

```ini
port = 9000
```

Valid ports range from 1 to 65535. An invalid value in the selected setting
stops the server at startup.

## Development

Run `make test` to check port configuration, authentication, HTTP routing, and volume handling.
The tests use stand-ins for macOS automation, so they leave playback and
volume unchanged. Run `make clean` to remove the compiled binaries.
