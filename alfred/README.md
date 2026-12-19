# Player for Alfred

An Alfred workflow that controls Music on your Mac through the
[player](../README.md) server. It uses `curl` and `jq`, which ship with macOS
15 and later, so there's nothing else to install.

## Install

From the repository root, package the workflow and open it.

```sh
make alfred
open Player.alfredworkflow
```

Alfred asks to import it, then shows **Configure Workflow**. Set the
**Player URL**, such as `http://mac-mini.local:8888`. Leave the other fields
empty unless you need them.

| Setting | Purpose |
| --- | --- |
| **Player URL** | The server address. Defaults to `http://127.0.0.1:8888`. |
| **Token** | The server's bearer token, if it has one. It isn't included when you export the workflow. |
| **CA certificate** | Only for HTTPS with a private CA such as mkcert. Use the path to `rootCA.pem` in the folder that `mkcert -CAROOT` prints. |
| **Volume step** | Points to raise or lower the Mac's volume. Defaults to 5. |

Alfred passes these settings to the script as `player_url`, `player_token`,
`player_ca`, and `volume_step`. Run outside Alfred, the script also reads
`PLAYER_URL`, `PLAYER_TOKEN`, and `PLAYER_CA`.

## Use

| Keyword | Result |
| --- | --- |
| `music` | The current song with its cover, followed by Play/Pause, Next Track, Previous Track, Volume Up, Volume Down, Mute or Unmute, Shuffle, Repeat, and Open Web Player. Type to filter, as in `music next` or `music vol`. |
| `np` | Only the current song. |

Press **Enter** on the current song to play or pause, or **⌘ Enter** to open
the web player. Press **Shift** or **⌘Y** on it for a Quick Look card with the
cover, song, artist, album, and time. Each command confirms with a
notification, such as "⏭ Take Five — The Dave Brubeck Quartet" or
"🔊 Volume 45%".

The workflow includes unassigned hotkeys for Play/Pause, Next Track, Previous
Track, Volume Up, and Volume Down. Double-click one in Alfred's workflow
editor to set it.

## How it works

[`workflow/player.sh`](workflow/player.sh) does everything.
`player.sh filter` and `player.sh now` print Script Filter JSON.
`player.sh run COMMAND` sends a `POST` to the matching endpoint and prints the
notification text. The token reaches `curl` on standard input, so it never
appears in the process list. Covers and the Quick Look card are cached in the
workflow's cache folder, which keeps the ten most recent covers.

`info.plist` is generated, but it's small enough to edit by hand. After you
change the workflow in Alfred, copy its `info.plist` back here to keep the two
in sync.
