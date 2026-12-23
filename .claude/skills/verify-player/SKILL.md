---
name: verify-player
description: Use when a change to this repository needs checking before calling it done - the Player server (*.m, scripts/), web player (index.html, web/), Jukebox desktop client (client/), terminal remote, Raycast extension or Alfred workflow - or when asked to run, screenshot, test or verify any of them.
---

# Verify Player changes

Run the component's checks, then look at the change working in the real app.
Passing tests alone don't show that a page renders or an endpoint answers.

The user is probably listening to music through this Mac, and a live server on
port 8888 is probably running under `watchexec`, which restarts it whenever
`./player` changes. So:

- Test on port 18888 with `serve.sh`. `make`, `make server`, `make run` and
  `make clean` all touch `./player`; run them only if the user asks to deploy.
- Both servers control the same Music app. Ask before sending a command that
  changes what is playing.

Run everything from the repository root, with `V=.claude/skills/verify-player` and
`OUT` set to a scratch directory outside the repository.

## Pick the checks

| Changed | Checks | Then look at |
| --- | --- | --- |
| `*.m`, `Player.h`, `scripts/` | `make test`, `sh $V/serve.sh` | The endpoint, and the pages that use it |
| `index.html`, `web/` | `make test`, `sh $V/serve.sh` | `/` and `/client` (`/client` is `index.html` plus `web/artwork.css`, `cover.js`, `client.js`), and the Jukebox window if `/client` changed |
| `client/` | `make -C client test` | Jukebox window |
| `terminal/` | `cd terminal && gofmt -l . && go vet ./... && go test -race ./...` | Terminal remote |
| `raycast/` | `cd raycast && npm test && npx tsc --noEmit && npx eslint src && npx prettier --check src` | Nothing: Raycast's UI can't be driven, so say so |
| `alfred/` | `bash tests/alfred.sh && shellcheck alfred/workflow/player.sh tests/alfred.sh` | `PLAYER_URL=http://127.0.0.1:18888 bash alfred/workflow/player.sh now` |

If an endpoint's JSON changed, also check its other readers:
`terminal/client.go`, `raycast/src/api.ts`, `alfred/workflow/player.sh`,
`postman/`, and the API section of `README.md`.

## Server

```sh
sh $V/serve.sh        # build the working tree and (re)start it; rerun after every edit
curl -s 'http://127.0.0.1:18888/events?once=1' | jq .
curl -sN --max-time 4 http://127.0.0.1:18888/events   # the stream; exit 28 is expected
sh $V/serve.sh stop   # when finished
```

Pages and scripts are embedded in the binary, so an edit shows only after
`serve.sh` runs again. It prints its request log's path. All checkouts share one
test server, so starting or stopping it affects other sessions using it.

Safe reads: `/health`, `/now`, `/events`, `/artwork`, `/album`, `/lyrics`,
`/info`, `/volume`, `/thumbnail`, `/catalog/search`. `/search` and
`/playlists` are safe while Music is open, but launch it if it's closed.

Every other endpoint changes something, with GET as well as POST. To test one
for real, prefer a call that changes nothing (`/volume/set` to the current
volume, `/seek` to the current position) or undo it (`/shuffle` twice), and
compare `/events?once=1` before and after. Ask first for the rest.

## Web pages

```sh
node $V/page.mjs http://127.0.0.1:18888/client 1280x720 "$OUT/client.png"
node $V/page.mjs http://127.0.0.1:18888/ 390x844 "$OUT/phone.png" "chooseDeck('cd')"
```

`page.mjs` loads the page in headless Chrome, runs the optional JavaScript,
prints its result as `RESULT`, and saves a screenshot. It exits 1 on any page
error. Open every screenshot with Read. Useful sizes: 1280x800 and 390x844 for
`/`, 1280x720 and 1920x720 for `/client`.

It logs each POST as `BLOCKED POST /next` and sends a read instead, so clicking
controls is safe and the log shows what a control sends. The page then shows
Music's real state again, replacing any snapshot you passed.

```js
document.getElementById('next').click()
document.body.dispatchEvent(new KeyboardEvent('keydown', {key:' ', bubbles:true}))
```

To show a state Music isn't in, pass a snapshot. The next live one replaces it
within 15 seconds:

```js
applySnapshot({state:"paused", position:12, id:"X", volume:50, muted:false, shuffle:true,
  repeat:"one", musicVolume:100, musicMuted:false, nextUp:null,
  track:{name:"A long title", artist:"Artist", album:"Album", number:1, duration:200}})
```

## Jukebox window

Run `serve.sh` first, then:

```sh
sh $V/jukebox.sh 1280x720 "$OUT/jukebox.png"
```

It takes focus for about six seconds. Exit 3 means the screen is locked and no
screenshot is possible: check `/client` with `page.mjs`, and report that the
native window wasn't seen. Jukebox uses WebKit and `page.mjs` uses Chrome, so
only this shows WebKit rendering. It shows Music's real state and can't take a
snapshot. `client/main.c` (Linux) doesn't build on
macOS. If it changed, say it wasn't compiled.

## Terminal remote

```sh
tmux -L verify new-session -d -x 100 -y 30 -c terminal 'go run . http://127.0.0.1:18888'
sleep 8; tmux -L verify capture-pane -p
tmux -L verify kill-server
```

Keys sent here reach Music. `go test` covers them with a simulated server.

## Report

State what you ran, what you saw in the output or screenshot, and what you
didn't check. If the server or a page changed, mention that the live server
still runs the old build until `make server`.
