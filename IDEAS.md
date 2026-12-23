# Player ideas

Numbers stay fixed so ideas can be referenced by number.

## Performance

- [x] **1.** Push updates from Music's `com.apple.Music.playerInfo` notification
  and Core Audio volume, mute, and output device listeners. Interpolate position
  on clients, send lightweight heartbeats, and check for missed changes every
  15 seconds while streams are open.
- [x] **2.** Run scripts in-process with `OSAScript` or Scripting Bridge, or keep one
  `osascript` worker alive, instead of launching a process per request.
- [ ] **3.** Let browsers cache artwork and thumbnails with an `ETag` and a private
  cache policy instead of `Cache-Control: no-store`.

## Security and API

- [ ] **4.** Validate the `Host` header against the Mac's own names and addresses to
  block DNS rebinding when authentication is off.
- [ ] **5.** Require `POST` for commands that change playback or volume so link
  previews, prefetching, and crawlers cannot trigger them.
- [x] **6.** Return every error as JSON with a stable `code` field instead of mixing
  plain text and JSON.
- [x] **7.** Add a lightweight `/health` endpoint that reports version and uptime
  without querying Music.
- [ ] **8.** Listen on IPv6 or dual-stack in addition to IPv4.

## Web player

- [ ] **9.** Pair a device by scanning a QR code printed at startup, with the URL and
  token in the fragment. Optionally remember the token per device.
- [x] **10.** Show lyrics on the back of the sleeve for local tracks.
- [ ] **11.** Choose a Music EQ preset or turn the equalizer off from the remote.
- [x] **12.** Play an album in order starting from a selected track.

## Clients and integrations

- [ ] **13.** Add library search and playlists to the terminal remote.
- [x] **14.** Build a Raycast extension with now playing in the menu bar and commands
  for playback and search, plus an Alfred workflow with controls and now playing.
- [x] **16.** Build Mac and Linux desktop clients that share the Artwork view,
  controls, and server address format in `~/.config/jukebox/config.ini`.
- [x] **17.** Serve the desktop interface at `/client` and automatically refresh
  both clients when the server build changes.

## Project health

- [x] **15.** Run `make test` and `go test ./...` in GitHub Actions on a macOS runner.

## Archived

Earlier ideas, kept as written. Unchecked items can be promoted to a numbered
section above.

### Playback and library

- [x] Show the next song when Music exposes the queue or playlist order.
- [ ] Browse recently played tracks and replay a favorite.
- [ ] Mark a song as a favorite from the remote.
- [x] Browse and start playlists on the Mac.
- [ ] Set a sleep timer with an optional volume fade.
- [ ] Select AirPlay speakers and destinations.
- [x] Search the Music library and play a result.

### Decks and display

- [x] Show display modes in a vertical dropdown beside Search and Playlists.
- [x] Add Cinema mode with full-screen artwork and a large serif title.
- [x] Use two colors from the cover for the other modes, with matching text and controls.
- [x] Flip the sleeve to read the album track listing.
- [ ] Add illuminated analog VU meters. True levels would need audio capture.
- [x] Offer turntable finishes such as walnut, brushed silver, and graphite.
- [x] Press colored or marbled vinyl using the artwork palette.
- [ ] Hide controls after inactivity for an ambient display.
- [x] Switch to a cassette deck with interchangeable shells, a handwritten label,
  and reels whose speed and tape levels follow playback.
- [x] Add a CD deck with an iridescent disc and a retro digital display.

### Everyday use

- [ ] Advertise the remote on the local network using Bonjour.
- [ ] Add a LaunchAgent installer to start the server at login.
- [x] Integrate browser media keys through the Media Session API.
- [x] Make the remote installable as a progressive web app.
- [ ] Track listening time and most-played artists, albums, and songs.
- [x] Show a keyboard shortcut guide when the user presses `?`.
- [x] Control playback, volume, decks, and panels from the keyboard.
