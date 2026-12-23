# player

[![Tests](https://github.com/sspencer/player/actions/workflows/test.yml/badge.svg)](https://github.com/sspencer/player/actions/workflows/test.yml)

`player` is a small web remote and HTTP API for the macOS Music app. Open it
on a phone or computer to see what's playing, skip tracks, or adjust the
Mac's system volume. Audio plays through the Mac's selected output.

![The turntable with marbled vinyl and the built-in sunset cover](docs/screenshot.jpg)

## Why

I wanted my Mac mini to act as a headless music player. My work laptop often
drives my monitor, and I don't want my personal Apple account signed in on a
work machine. So Music stays on the Mac mini, with my library and Apple Music
subscription, and `player` puts it in a browser tab on whatever computer or
phone is in front of me.

**Run it only on a trusted network.** By default the server listens on all IPv4
interfaces (`0.0.0.0`). Anyone who can reach the port can read track and
server details, search your Music library, view artwork, control playback,
and change the system volume. You can
[require a shared token](#optional-authentication) for live updates, artwork,
and controls.

## Quick start

The server is written in Objective-C. You'll need macOS with
Music and the Command Line Tools, including Apple Clang with C23 `#embed`
support. The build embeds the web page and automation scripts in one
executable. The server uses Foundation, Grand Central Dispatch, and the
system's `/usr/bin/osascript`. There are no third-party dependencies.

Build and start the server from the repository root.

```sh
make server
./player
```

Open **[http://127.0.0.1:8888/](http://127.0.0.1:8888/)** on the Mac. From
another device on the same network, replace `127.0.0.1` with the Mac's LAN
address. If you configured a token, enter it when prompted.

You can also check the current track from another terminal.

```sh
curl http://127.0.0.1:8888/now
```

If macOS asks for permission to control Music, allow it to enable playback
commands. Press **Ctrl+C** in the server terminal to stop `player`.

Use `./player --version` to print the version or `./player --help` to list options.

## Jukebox desktop client

From the repository root, `make` builds Jukebox for the current OS and
also builds the Player server on macOS. Use `make client` for just Jukebox.
Run `make install` to build and install Jukebox for your account.

On macOS, `make install SERVER=1` installs both, and `make install-server`
installs only the server. Run `~/.local/bin/player` to start it.

The [Mac and Linux clients](client/) open in Artwork mode with the same
borderless layout, keyboard shortcuts, and cover handling. Both use WebKit to
load `/client` from the Player server. Audio stays on the server. The clients
keep the display awake during playback and retry failed connections.

In landscape windows the cover fills the right side and its colors set the
background and text, always with readable contrast. Titles use at most two
lines: they shrink to fit, then end with an ellipsis. The typeface is
[Figtree](https://github.com/erikdkennedy/figtree), served by Player under the
[SIL Open Font License](web/figtree-OFL.txt).

To upgrade from a version that bundled the desktop interface, update the
server first and rebuild each native client once. The apps append `/client` automatically. Future
interface changes only require rebuilding and restarting the server.

### Mac

Build with the macOS Command Line Tools from the repository root.

```sh
make install
open ~/Applications/Jukebox.app
```

To use a different server for one
launch, run `open ~/Applications/Jukebox.app --args https://mini.local:8888`.
Use **Option-drag** anywhere to move the window, **⌘M** to minimize,
**⌘W** to close, and **⌘Q** to quit.

Both clients accept `--size WIDTHxHEIGHT` to open at a given size, such as
`open -n ~/Applications/Jukebox.app --args --size 1920x720`.

### Linux

Install a C23 compiler with `#embed` support (GCC 15 or newer), Make,
pkg-config, and the development files for `gtk+-3.0` and `webkit2gtk-4.1`.
Replace the example address with your Mac's address.

```sh
make install
jukebox http://mac-mini.local:8888
```

Launch **Jukebox** from the application menu or run `~/.local/bin/jukebox`
from any directory. Add `~/.local/bin` to your `PATH` if needed. Existing
`player-client` users can keep their server settings.

### Server address and controls

Jukebox reads `~/.config/jukebox/config.ini` (or
`$XDG_CONFIG_HOME/jukebox/config.ini` when set). Use one `name = value`
per line. Blank lines, lines starting with `#` or `;`, and unknown settings
are ignored. Specify the URL at most once.

```ini
url = https://mini.local:8888
```

Both clients use the first available address in this order.

1. A positional URL or `--url URL` (also `-u URL`)
2. The `PLAYER_URL` environment variable
3. The `url` setting in Jukebox's config file
4. `http://127.0.0.1:8888`

When reading settings for the first time, if the new file is missing,
Jukebox converts the old address from `player/client.ini`, `player/client.cfg`,
or `player/client-url` (in that order) under the same configuration root.
It removes the source file after saving the new one. The Player server's
`player/config.ini` is separate.

Check the resolved address without opening a window.

```sh
# macOS
~/Applications/Jukebox.app/Contents/MacOS/jukebox --print-url
# Linux
jukebox --print-url
```

For HTTPS, the client computer must trust the certificate issuer.
If the server requires a token, enter it in the app each time you launch.
Use a trusted network or HTTPS.

Press **/** to search, **P** for playlists, **H** for shortcuts,
**F** or **F11** to toggle fullscreen, and **Ctrl+Q** to quit.

## Terminal remote

The [Go terminal client](terminal/) controls the same Mac from another
computer over the LAN. With Go 1.26 or newer, run these commands from the
repository root, substituting your Mac’s hostname or IP address.

```sh
cd terminal
go run . http://mac-mini.local:8888
```

The client is a separate Go module. Building the Mac server still requires
only the Apple tools.

## Raycast and Alfred

The [Raycast extension](raycast/) shows the current song with its cover and
live status, puts it in the menu bar, searches the library, starts playlists,
and adds commands for playback and volume that you can bind to hotkeys.
Install it with `npm install && npm run dev` in `raycast/`, then set the
server URL in its preferences.

The [Alfred workflow](alfred/) needs only `curl` and `jq`, which ship with
macOS. Run `make alfred` and open `Player.alfredworkflow`, then set the
player URL when Alfred asks. Type `music` for the current song and controls,
or `np` for the song alone, with a Quick Look card showing the cover.

Both read a token and, for HTTPS with mkcert, the CA certificate from their
settings.

## Web player

The timeline and Mac system volume sliders work the same way. Click or tap
the bar to jump to a value, or drag the handle to preview a value and release
to apply it. With a slider focused, the arrow keys adjust playback by one
second or volume by one percentage point. The slider controls the Mac’s
output. The separate Music readout shows the volume and mute setting
inside the Music app, which can change independently.

The buttons control playback, skipping, shuffle, repeat, mute, and full
screen where supported.

### Keyboard shortcuts

Press **?** or **H** to see the shortcuts in the player. They work whenever a
text field or slider doesn't have focus.

| Keys | Action |
| --- | --- |
| **Space** or **K** | Play or pause |
| **←** / **→** | Previous or next track |
| **Shift**+**←** / **→** | Back or ahead 10 seconds |
| **↑** / **↓** | Volume up or down 5% |
| **M** | Mute or unmute |
| **S** / **R** | Shuffle, repeat |
| **1**–**5** | Vinyl, Cassette, CD, Artwork, Cinema |
| **T** | Album track list |
| **L** | Lyrics, when the song has them |
| **/** | Search library |
| **P** | Playlists |
| **F** | Full screen |
| **Esc** | Close a panel |

### Media keys and lock screen

On the Mac running Music, the browser leaves media keys and Now Playing
to Music. This keeps the browser from taking over the artwork source,
even when you open the Mac's LAN address locally.

On remote devices the player uses the browser's Media Session API, so media keys,
headphone buttons, and lock-screen or Control Center controls can play,
pause, skip, and seek Music on the Mac. They also show the current song
and cover. Browsers send these controls only to a page that is playing
audio, so after your first tap or key press the page loops silent audio
while Music is playing and pauses it otherwise. On a phone this takes the
audio focus from other apps while Music plays.

### Display modes

Tap the mode button beside Search and Playlists to choose **Vinyl**, **Cassette**, **CD**,
**Artwork**, or **Cinema**. On narrow panels the buttons show icons only.
The dropdown stays open until you choose a mode,
tap outside it, tap the current mode again, or press **Esc**.
Keys **1**–**5** switch modes directly without interrupting playback.

Artwork shows a still cover and keeps the timeline
running. Cinema fills the background with the cover and puts the playback
controls below a large serif title. Tap the cover thumbnail or press **T**
to see the track list. In Vinyl and Cassette modes, tap the palette to
customize the deck. Each browser remembers your display mode and finishes.

Search and Playlists share a right-hand panel that fills the screen on
smaller devices. Where the panel hides the main controls, a mini player at
the bottom lets you pause, resume, or skip while browsing. Press **Esc** or
tap **×** to close the panel.

### Playlists

Choose **Playlists** beside the playback status to browse the Mac’s Music
library. Type part of a name to filter the list. Each row shows the duration
when available and identifies Smart Playlists. Select a row to start playback
on the Mac, or press **Esc** to close the list.

Opening Playlists launches Music if necessary and refreshes the list.
It includes visible user playlists and Smart Playlists, excluding folders
and special library views.

### Search the Music library

Choose **Search** beside **Playlists** and type a song, album, artist, or
playlist. The results come from the Mac’s Music library, followed by matches
from the Apple Music catalog. Library search ignores case and accents, so
“cafe” also finds “Café”, and each word can match a different field.

Each search sends its text from the Mac to Apple's iTunes search service. Your
browser loads the covers of catalog results directly from Apple. Selecting a
catalog song or artist opens it in Music on the Mac instead of playing it.

Select a song to play it immediately. Open an album to see its tracks in
disc and track order, or choose an artist to browse their albums and songs.
Selecting a song inside an album plays the album in order from that song,
with shuffle turned off. Music keeps a playlist's order only when it plays
the whole playlist, so the player fills a playlist named **Player Album**
with the rest of the album, starting at that song, and reuses it each time.
Previous on the first song restarts it rather than going back to earlier
tracks. It appears in Music's sidebar and syncs like any other
playlist if iCloud Music Library is on. The player's playlist browser hides it.

### Turntable

Choose a graphite, walnut, or brushed silver base. Marbled and solid colored
records pick up their color from the album cover. Classic black is also available.

The record spins at 33⅓ rpm while music plays. The needle follows the
timeline, including when you seek. It lifts when you pause and swings back
to the outer groove for each new song.

### Cassette

![Sunset cassette with a handwritten label, album sticker, and two reels](docs/cassette.jpg)

Choose Sunset, Lagoon, or Strawberry cream for the shell. The three label
stripes match the album artwork while the plastic keeps its selected color.
The label shows the artist and
album alongside a miniature cover. Tape winds from left to right as the track
plays. The smaller reel turns faster. Seeking moves the tape, and pausing
stops both reels. All three decks respect Reduce Motion.

### CD

![CD deck with an iridescent disc and green seven-segment display](docs/cd.jpg)

The disc spins while Music plays, with the album cover on the center label.
The display shows the album track number, elapsed time, playback state,
shuffle, and repeat. Dashes replace a missing track number. Drag the timeline
to preview a time on the display.

### On the back

Tap the sleeve, cassette, or CD deck to flip it over. Scroll through the album tracks
and durations, with the current song highlighted. Tap **×** or press **Esc**
to flip back. The list follows song changes while it's open.

When the current song has lyrics stored in Music, **Tracks** and **Lyrics**
tabs appear under the album title. Press **L** to open the lyrics directly.
The back remembers your choice and shows the track list for songs without
lyrics. Music stores lyrics with local and purchased songs. Apple Music
streams usually have none, because Music's scripting interface doesn't
expose its synced lyrics.

The server looks up tracks on demand. It matches local tracks in the Mac’s
Music library. For streams or incomplete albums, it can send the numeric
album ID from Now Playing to Apple's iTunes lookup service after checking
the song, artist, and album. Listings can be partial. If there's no match,
the back shows the current song when available.

### Artwork

The four original modes use a two-tone background drawn from the cover.
When one color dominates, the player uses lighter and darker shades of it.
The title, artist, and controls pick up the album colors in all five modes.
When the song changes, the player keeps the previous cover for up to four
seconds while checking for a new one. If no cover arrives, JavaScript draws
one locally, randomly pairing a scene (mountains, a sailboat, a ringed planet,
moonlit dunes, or waves) with one of six color palettes. The illustration
stays the same across consecutive tracks with the same artist and album.

For missing or unreadable artwork, the player retries after one second and
doubles the interval up to one minute. Switching tracks cancels the old
request and starts a fresh lookup.

For Apple Music streams, the server waits for macOS Now Playing to match
the song title and artist. If Now Playing supplies an Apple image URL, the
server downloads the cover from Apple. If it supplies a local artwork ID
instead, the album must also match before the server asks Music for the
image. No third-party artwork service is involved.

Music often keeps small covers for imported songs. When a cover is under 1000
pixels wide, the server sends the artist, album, and any catalog IDs from Now
Playing to Apple's iTunes search and lookup services, and uses a copy of up to
1200 pixels only if it shows the same picture. Otherwise it keeps the cover from
Music. It remembers the result while it runs, and after a failed connection it
waits a minute before searching again.

Music sometimes returns the previous album's image for a new song. For
images read directly from Music, the server compares image fingerprints
and rejects an unchanged cover when the album changes.

## Install as a web app

Open the remote in a browser and choose **Install** in a supported desktop
browser or **Share → Add to Home Screen** on iPhone or iPad. Choose **Open
as Web App** if offered.

For service worker support, use localhost on the Mac or trusted HTTPS on
other devices. See [Native HTTPS](#native-https) for setup. A plain HTTP
LAN address still works in a browser tab.

After the first successful load with the service worker, the interface can
reopen offline and will try to reconnect. Playback controls and live data
need a connection to the Mac. Only the page, manifest, and icons go into
the offline cache.

## Configuration

`player` reads these settings at startup. The optional config file is
`~/.config/player/config.ini`.

| Environment variable | Purpose | Command-line options | Config file | Default |
| --- | --- | --- | --- | --- |
| `PLAYER_BIND` | IPv4 address to listen on | `-b IP`, `--bind IP`, or `--bind=IP` | `bind = 127.0.0.1` | `0.0.0.0` |
| `PLAYER_PORT` | HTTP or HTTPS listening port (1–65535) | `-p 9000`, `--port 9000`, `--port=9000`, or `9000` | `port = 9000` | `8888` |
| `PLAYER_TOKEN` | Bearer token required on every API endpoint (1–1024 characters) | `-t TOKEN`, `--token TOKEN`, or `--token=TOKEN` | `token = TOKEN` | Unset (authentication off) |
| `PLAYER_TLS` | PKCS#12 certificate and private key | `--tls FILE.p12` | `tls = ~/.config/player/player.p12` | Unset (HTTP) |
| `PLAYER_TLS_PASSWORD` | Password for the PKCS#12 file | — | — | `changeit` |

For each setting, command-line options take precedence over environment
variables, then the config file, then the default. For example, running
`./player -p 9000` still uses the token from the environment or config file.

To save settings in `~/.config/player/config.ini`, replace the example
token below with one generated by `openssl rand -hex 32`.

```ini
port = 9000
token = replace-with-a-random-token
```

Keep the file private with `chmod 600 ~/.config/player/config.ini`. Command-line
tokens can appear in shell history and process listings. If a token starts
with a dash, use `--token=TOKEN` to pass it on the command line.

### Bind address

For access only from this Mac, use `./player --bind 127.0.0.1`. To listen
on one network interface, supply its local IPv4 address. Invalid addresses
or addresses unavailable on this Mac prevent startup.

### Port configuration

An empty `PLAYER_PORT` counts as unset. If the selected port is invalid,
`player` exits at startup.

For example, `./player -p 9000` and `PLAYER_PORT=9000 ./player` both use port
9000 for one run. To keep that port across runs, add `port = 9000` to the
config file.

### Native HTTPS

On macOS 15 or later, `--tls` serves the entire remote, API, and live events
over HTTPS on the configured port. The server loads the certificate and
private key into memory at startup. If import fails, the server exits.
It never accepts plain HTTP on the HTTPS port. Keep token authentication
enabled to restrict who can control Music.

If you have a PKCS#12 server identity for your Mac’s hostname, supply its
path with `--tls`. The password defaults to `changeit`, which matches mkcert.
Set `PLAYER_TLS_PASSWORD` to override it, including with an empty string
for a bundle with an empty password. Include
any intermediate certificates in the bundle. Restart after replacing it.

For a private LAN, [mkcert](https://github.com/FiloSottile/mkcert) can
generate the file. You only need mkcert for setup and renewal. Run these
commands on the Mac hosting Music, substituting the hostname your devices
use for `mac-mini.local` (check with `scutil --get LocalHostName`).

```sh
brew install mkcert
mkdir -p ~/.config/player
mkcert -pkcs12 -p12-file ~/.config/player/player.p12 mac-mini.local localhost 127.0.0.1
chmod 600 ~/.config/player/player.p12
./player --tls ~/.config/player/player.p12
```

The default mkcert bundle password is public. Protect the file as a private
key. If you access the Mac by LAN IP, include that IP when generating the
certificate. Open `https://mac-mini.local:8888/` using a name on the certificate.

Each client must trust the issuing CA. For mkcert, run `mkcert -CAROOT`
to locate **rootCA.pem**. Transfer only that public certificate securely
to devices you administer and install it as a trusted root. Never share
`rootCA-key.pem` or the server bundle. Trusting a root allows it to issue
certificates for other sites too. On a managed laptop where you cannot
install a root, use a certificate from a CA the device already trusts.

### Optional authentication

Configure a token to require an `Authorization: Bearer <token>` header on
every API endpoint, including `/events`, `/artwork`, `/album`, and `/info`.
Both pages (`/` and `/client`), the manifest, icons, and service worker
remain public so the app can open and ask for the token. `GET /health` is
public too, so scripts and monitors can check that the server is up. The
page keeps the token in memory until you reload or close it.

For example, generate a random token and start the server in the background
on port 8888.

```sh
export PLAYER_TOKEN="$(openssl rand -hex 32)"
./player -p 8888 &
player_pid=$!
```

In the same shell, send the token with each request.

```sh
curl -H "Authorization: Bearer $PLAYER_TOKEN" http://127.0.0.1:8888/info
curl -H "Authorization: Bearer $PLAYER_TOKEN" -X POST http://127.0.0.1:8888/play
```

Missing, incorrect, or duplicate credentials return HTTP 401. Tokens are
case-sensitive. An empty or invalid token from the selected source prevents startup. Use
1–1024 [bearer token characters](https://www.rfc-editor.org/rfc/rfc6750.html#section-2.1).
To stop this example, run `kill "$player_pid"`. To disable authentication,
run `unset PLAYER_TOKEN`, remove any `token` entry from the config file, and
restart without a token option.

**Plain HTTP exposes the token to anyone who can observe the traffic.**
Use [native HTTPS](#native-https) or an SSH tunnel when sending the token
over a network. See [bearer token security guidance](https://www.rfc-editor.org/rfc/rfc6750.html#section-5.3).

## HTTP API

Every endpoint accepts both `GET` and `POST`. The examples use `POST` for
commands that change playback or volume.

To try the API in Postman, import
[`postman/player.postman_collection.json`](postman/player.postman_collection.json).
It documents every endpoint with example responses and tests. Set the
collection variables `baseUrl` and, if authentication is on, `token`.
Searching the library or listing playlists stores the first ID for the
requests that play a track or playlist.

| Path | Action | Success response |
| --- | --- | --- |
| `/health` | Check that the server is up without contacting Music | Health JSON |
| `/now` | Read the current track without changing playback | Playback JSON |
| `/events` | Subscribe to live player updates | `text/event-stream` |
| `/artwork` | Get the current cover, or HTTP 404 if unavailable | JPEG, PNG, GIF, or WebP |
| `/album` | Read the current album’s track list | Album JSON |
| `/lyrics` | Read the current song’s lyrics, or `null` | Lyrics JSON |
| `/info` | Get server details, Music state, and the current track | JSON |
| `/search?q=midnight` | Find library songs and playlists across title, artist, album, and album artist | Tracks and playlists JSON |
| `/search?album=42` | Get the album containing track 42 | Tracks JSON |
| `/catalog/search?q=midnight` | Search the Apple Music catalog for songs, albums, and artists | Catalog JSON |
| `/catalog/search?album=1441164426` | List tracks in an Apple Music catalog album | Songs JSON |
| `/catalog/open?kind=song&id=1441164430` | Open an Apple Music song, album, or artist in Music on the Mac | Selected ID and kind |
| `/thumbnail?id=42` | Get a track’s cover thumbnail | JPEG or HTTP 404 |
| `/track/play?id=42` | Play a library track | Selected track ID and name |
| `/album/play?id=42` | Play track 42’s album in order, starting at track 42 | Track, album, and track count |
| `/playlists` | List the Mac’s Music playlists | Playlists JSON |
| `/playlist/play?id=42` | Start a playlist by numeric ID | Selected playlist ID and name |
| `/play` | Start or resume playback | Playback JSON |
| `/pause` | Pause playback | Playback JSON |
| `/resume` | Resume only if paused | Playback JSON |
| `/toggle` | Toggle between play and pause | Playback JSON |
| `/next` | Skip to the next track and return its summary | Playback JSON |
| `/previous` | Go back one track | Playback JSON |
| `/seek?position=42` | Jump to a position in whole seconds from the start | Playback JSON |
| `/shuffle` | Toggle shuffle | `{"shuffle":true}` |
| `/repeat` | Cycle repeat from off to all to one to off | `{"repeat":"all"}` |
| `/volume` | Read system output volume and mute status | Volume JSON |
| `/mute` | Toggle system mute | Volume JSON |
| `/volume/set?amount=50` | Set the output volume to an exact level (0–100) | Volume JSON |
| `/volume/up` | Raise the Mac's output volume | Volume JSON |
| `/volume/down` | Lower the Mac's output volume | Volume JSON |

```sh
curl -X POST http://127.0.0.1:8888/play
curl -X POST http://127.0.0.1:8888/next
curl -X POST 'http://127.0.0.1:8888/volume/down?amount=10'
```

`/volume/up` and `/volume/down` change the system output by **5 points**
by default. Set `amount` to an integer from 1 to 100 to change the step.
The result stays between 0 and 100. `/volume/set` requires an integer
`amount` from 0 to 100. Invalid or duplicate amounts return HTTP 400.

All volume endpoints, including `/mute`, return the Mac's current output level and mute status
after any changes. For example, a response might be `{"volume":42,"muted":false}`.

### Errors

Every error response is JSON with a readable `error` message and a stable
`code` that clients can test, for example
`{"error":"invalid volume amount","code":"invalid_amount"}`.

| Status | Codes |
| --- | --- |
| 400 | `bad_request`, `invalid_amount`, `invalid_position`, `invalid_id`, `missing_id`, `invalid_query`, `invalid_search`, `invalid_album`, `invalid_kind`, `catalog_failed`, `song_unavailable`, `album_unavailable`, `album_failed`, `playlist_unavailable`, `playlist_empty` |
| 401 | `unauthorized` |
| 403 | `forbidden` |
| 404 | `not_found`, `no_artwork` |
| 405 | `method_not_allowed` |
| 500 | `music_failed`, `music_unavailable`, `volume_failed`, `library_unavailable` |
| 503 | `stream_unavailable`, `busy`, `catalog_unavailable` |

### Health check

`/health` answers without contacting Music, so it is fast and never
launches the app. `GET /health` needs no token. It returns `status`,
`version`, `build` (the same fingerprint as `X-Player-Version`),
`started_at`, and `uptime_seconds`.

```sh
curl http://127.0.0.1:8888/health
```

### Library search

`/search` matches every whitespace-separated word (ignoring case and accents)
across `name`, `artist`, `album`, and `albumArtist`, and returns both `tracks`
(`id`, `name`, `artist`, `album`, `albumArtist`, `duration`, `disc`, `number`)
and matching `playlists`. The Mac caches the library index for one minute.
Use a returned track ID for playback, artwork, or album lookup. Album lookup
matches both the album title and album artist. `/catalog/search` and
`/catalog/open` search the Apple Music catalog and open results in Music.

```sh
curl -G --data-urlencode 'q=midnight' http://127.0.0.1:8888/search
curl 'http://127.0.0.1:8888/search?album=42'
curl -X POST 'http://127.0.0.1:8888/track/play?id=42'
curl -X POST 'http://127.0.0.1:8888/album/play?id=42'
```

`/album/play` returns `id`, `name`, `album`, and `tracks` (the album's track
count). It returns HTTP 400 with `song_unavailable` for an unknown track,
`album_unavailable` for a song without an album, or `album_failed` with
Music's reason if the queue can't be built. See the
[web player's album playback](#search-the-music-library) for how it keeps
the order.

`/lyrics` returns `name`, `artist`, `album`, and `lyrics` for the current
song. `lyrics` is `null` when Music has none. It never opens Music.

### Playlist commands

`/playlists` returns a `playlists` array. Each entry includes `id`, `name`,
`smart`, and `duration` in seconds. Use the ID from a fresh listing, since
names can repeat and Music’s numeric IDs can change between sessions.
Invalid, missing, and empty playlists return HTTP 400 when selected.

```sh
curl http://127.0.0.1:8888/playlists
curl -X POST 'http://127.0.0.1:8888/playlist/play?id=42'
```

### Live updates

`/events` sends a JSON snapshot in each server-sent event. The snapshot
includes the playback fields below, the track ID, shuffle and repeat modes,
and system volume and mute status when available. Up to 16 streams share
each snapshot. The server listens for track and playback changes from Music
and for volume, mute, and default output device changes from Core Audio.
It batches notifications for 150 ms. Player commands trigger an immediate
update.

While clients are connected, the server checks Music every 15 seconds
to catch missed notifications and changes Music may leave unannounced,
such as manual seeks, shuffle, repeat, and its own volume slider. Clients
advance the playback position locally between snapshots. A `: heartbeat`
comment every two seconds keeps the stream active without querying Music.
Both timers stop when the last client disconnects.

```sh
curl -N http://127.0.0.1:8888/events
```

The web player reads the stream with `fetch` so it can supply the bearer
header. Both desktop clients use the same connection logic. If the stream
ends or the first snapshot takes longer than six seconds, clients fetch the
same snapshot as JSON from `/events?once=1` every two seconds. After the
first snapshot, six seconds without a snapshot or heartbeat triggers
the same fallback. Returning to the page retries streaming.

`volume` and `muted` describe system output. `musicVolume` and
`musicMuted` describe Music’s own controls when available.

The `nextUp` field is either `null` or an object with `name`, `artist`, and
`source` (`queue`, `playlist`, or `repeat`). The clients do not display it.
`playlist` is the following entry in an unshuffled playlist, which manually
queued songs can precede. Reading it never advances playback.

### Update notification

The browser compares its build fingerprint with the `X-Player-Version`
response header on each connection to `/events` and with `uiVersion` in
each snapshot.

When the versions differ, the regular web player (`/`) shows an **Update**
button beside **Player**. On small screens, look for the refresh icon in
the upper left. Click it to reload the page.

The desktop interface (`/client`) reloads automatically on a version change.
Music keeps playing on the Mac. If authentication is enabled, enter your
token again after the refresh.

The Makefile fingerprints the server sources, automation scripts, and web
assets with SHA-256. Uncommitted edits count once the rebuilt server starts.
Restarting an unchanged build leaves the button hidden.

### Track details

Playback responses include the Music player `state`, elapsed `position`, and
a compact `track` summary. The `number` field is the album track number. Both `position` and `duration` are in seconds.
Unavailable values are `null`. When Music is closed, `/now` reports
`stopped` with a null position and track without opening Music.

```json
{
  "state": "playing",
  "position": 42.5,
  "track": {
    "name": "Take Five",
    "artist": "The Dave Brubeck Quartet",
    "album": "Time Out",
    "number": 3,
    "duration": 324
  }
}
```

`/album` returns `album`, `source`, and a `tracks` array, plus `current`
(song title) and `artist` when available. Each track can include `disc`,
`number`, `name`, and `duration` in seconds. An empty array means no listing
was available. See [On the back](#on-the-back) for data sources.

`/info` reports the current track without skipping. It returns three fields.

- `server` includes the version, hostname, bind address, port, process ID,
  start time, uptime, and endpoint list.
- `music` includes `running` and any available Music properties, such as `playerState`.
- `track` includes the same fields as `/next` when available, plus any other metadata Music provides.

Playback responses and `/info` return `"track": null` when no current track is available.
When Music is closed, `/info` also returns `music.running` as `false` without
opening the app.

## Development

See [Player ideas](IDEAS.md) for implemented features and future experiments.

The Makefile compiles the Objective-C sources with automatic reference
counting and links Foundation, Network, and Security.
`Connection.m` handles socket I/O and native TLS. `Settings.m` resolves startup options.
`Server.m` handles HTTP requests and uses one dispatch timer to publish
snapshots to all event streams. `main.m` keeps the main run loop free for
Music's change notifications and serves requests on another thread.

`Music.m` keeps up to four `osascript` processes running
[`scripts/worker.js`](scripts/worker.js), which answers requests from
`music.js`, `volume.js`, `artwork.js`, and `thumbnail.js` over pipes.
Reusing a process saves the startup time of a new interpreter on every
request. A worker retires after 200 requests, extra workers from a burst
retire once they have been idle for a minute, and a temporary worker handles
a request when all four are busy, so a slow album lookup never holds up a
skip. Because Apple Events still come from `osascript`, rebuilding never
asks again for permission to control Music. `Music.m` also checks artwork
against the requested track, and `Artwork.m` finds larger covers. Playback changes and volume changes each run in
order, separately from each other and from artwork downloads.

The server handles 32 requests at a time. At most 24 of them can wait for
Music, and further ones get `busy`, so the page and `/health` still answer
when Music hangs.

Run `make test` to check configuration, authentication, HTTP routing, SSE,
seeking, volume handling, slow clients, the worker pool, and change notifications.
The server builds both pages from `index.html`. For `/client`, it includes
`web/artwork.css`, `web/cover.js`, and `web/client.js` in the same response.
The native apps handle the window, fullscreen, connection retries, and
display sleep. Rebuild with `make` after editing the page, scripts, or assets
in `web/`.
The tests use stand-ins for macOS automation, so they leave playback and
volume unchanged. The worker tests run a small script that never contacts
Music. With mkcert installed, `make test-https` also checks a live
loopback server with a disposable certificate and reads the event stream.
Check interface changes at 1920×720, the main display size, by starting a
client with `--size 1920x720`.

Run `make -C client test` to build the desktop client and check URL resolution
on macOS or Linux. Use `make -C client clean` to remove the desktop build
and `make clean` to remove both builds.

[GitHub Actions](.github/workflows/test.yml) runs `make`, `make test`, and
`make test-https` on a macOS runner for every push to `master` and every pull
request. It also checks the terminal client with `gofmt`, `go vet`, and
`go test -race` on Linux.

## Why Objective-C?

I wanted to be able to skip a track even when the album cover was still
loading. Since `player` only runs on macOS, I could use Grand Central
Dispatch to handle those requests independently without adding any
third-party dependencies. The Objective-C version also built in under a
second on my Mac mini and packed the server, web page, and scripts into
one 115 KB executable.

## Other implementations

Active development continues in Objective-C on [`master`](https://github.com/sspencer/player/tree/master).
The tables compare the original experiments, which all served the same web
page. The [`c`](https://github.com/sspencer/player/tree/c) branch preserves
the original C server. The [`objc`](https://github.com/sspencer/player/tree/objc)
branch preserves the Objective-C version measured here so the comparison
stays consistent as `master` evolves.

### Size and build time

| Language | Branch | Files | Lines | Executable | Build time |
| --- | --- | ---: | ---: | ---: | ---: |
| C | [`c`](https://github.com/sspencer/player/tree/c) | 1 | 1,537 | 87 KB | ~0.2 s |
| Go | [`go`](https://github.com/sspencer/player/tree/go) | 7 | 1,962 | ~9,800 KB | 0.75 s |
| Objective-C | [`objc`](https://github.com/sspencer/player/tree/objc) | 9 | 1,038 | 115 KB | 0.95 s |
| Odin | [`odin`](https://github.com/sspencer/player/tree/odin) | 8 | 995 | 422 KB | 3.39 s |
| Rust | [`rust`](https://github.com/sspencer/player/tree/rust) | 10 | 1,245 | 771 KB | 3.20 s |
| Swift | [`swift`](https://github.com/sspencer/player/tree/swift) | 8 | 2,078 | 310 KB + bundle | ~24 s cold, ~4 s incremental |
| Zig | [`zig`](https://github.com/sspencer/player/tree/zig) | 7 | 977 | 237 KB | 1.81 s |

Executable sizes use decimal KB (1 KB = 1,000 bytes).
Counts include tests, automation scripts, and language-specific manifests.
They exclude the shared HTML, Makefiles, and documentation. Zig's total
includes 749 lines of Zig and 228 lines of JavaScript and AppleScript.

These are individual builds on the Mac mini. Cache state and optimization
settings varied, so timings are approximate. Go used `go build`, Odin used
`-o:speed`, and Zig used `ReleaseSmall`. Rust used the default release profile
after `cargo clean` with crates already downloaded. Its count includes
`Cargo.toml` and excludes the generated lockfile. Swift needs a resource
bundle beside the executable. The other versions ship as a single file.

### Implementation details

| Language | Web page | Request handling | Tests |
| --- | --- | --- | --- |
| C | C23 `#embed` | Single-threaded `poll` | Custom assertions with `-DPLAYER_TEST` |
| Go | `//go:embed index.html` | Concurrent `net/http` handlers | `go test -race -v ./...` (1.36 s) |
| Objective-C | C23 `#embed` | Grand Central Dispatch and a shared timer | C assertions with a simulated Music backend |
| Odin | `#load` | Single-threaded `poll` | `odin test . -vet` |
| Rust | `include_bytes!` | Fixed worker pool and shared event thread | `cargo test --locked` |
| Swift | Swift Package Manager `.copy` and `Bundle.module` | Single-threaded `poll` | Swift Testing with Command Line Tools framework flags |
| Zig | `@embedFile` | Single-threaded `poll` | `zig test player.zig -lc` |

The difference in request handling is easiest to notice when artwork loads
slowly. Go, Objective-C, and Rust can handle playback controls while the
cover downloads. The single-threaded servers finish the artwork request
before handling another command.
