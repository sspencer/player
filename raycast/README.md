# Player for Raycast

A Raycast extension that controls Music on your Mac through the
[player](../README.md) server. It can run on the Mac itself or on any computer
that can reach the server.

## Commands

| Command | What it does |
| --- | --- |
| **Now Playing** | Shows the cover, song, artist, album, time, shuffle and repeat, Mac volume, and what's next. It follows `/events`, so it updates as soon as Music changes. |
| **Now Playing in Menu Bar** | Shows the song in the menu bar with playback and volume controls. Refreshes every 30 seconds and after each action. |
| **Search Music Library** | Searches songs, albums, and artists. Play a song, play its album in order from that song, or open the album. |
| **Play Playlist** | Lists the Mac's playlists and starts one. |
| **Play or Pause**, **Next Track**, **Previous Track** | Playback controls that confirm with a HUD. |
| **Raise Volume**, **Lower Volume**, **Mute or Unmute** | Change the Mac's output volume by the configured step. |

Assign hotkeys to the controls in Raycast's settings to use them from
anywhere.

In **Now Playing**, use ⌘P to play or pause, ⌘← and ⌘→ to skip, ⌘↑ and ⌘↓ for
volume, ⌘⇧M to mute, ⌥S for shuffle, and ⌥R for repeat.

## Install

You need Node.js and Raycast. From this directory, run the following.

```sh
npm install
npm run dev
```

`npm run dev` imports the extension into Raycast and keeps it updated while
you edit. You can stop it once Raycast lists the commands. The extension stays
installed.

## Preferences

Raycast asks for these the first time you open a command.

| Preference | Purpose |
| --- | --- |
| **Server URL** | The player address, such as `http://mac-mini.local:8888`. Defaults to `http://127.0.0.1:8888`. |
| **Token** | The server's bearer token, if it has one. |
| **CA Certificate** | Only for HTTPS with a private CA such as mkcert. Choose `rootCA.pem` from the folder that `mkcert -CAROOT` prints. Node doesn't read the macOS keychain, so this is needed even when the browser already trusts the certificate. |
| **Volume Step** | How far Raise Volume and Lower Volume move the Mac's volume. Defaults to 5 points. |

## Development

```sh
npm run build      # type-check and bundle
npm run lint       # ESLint, Prettier, and manifest checks
```

`ray lint` checks that `author` in `package.json` is a Raycast Store username.
Change it to yours before publishing. Local use doesn't need it.

`src/api.ts` talks to the server with Node's `http` and `https` modules so it
can trust a private CA. Covers are saved in the extension's support folder,
which keeps the 20 most recent.
