#!/bin/sh
# Build Jukebox.app, open it against the test server, print its window bounds,
# save a screenshot, and quit it. The window takes focus for about six seconds.
# Usage: sh jukebox.sh WIDTHxHEIGHT OUT.png
set -eu
size=$1 out=$2
cd "$(dirname "$0")/../../../client"
make >/dev/null
./Jukebox.app/Contents/MacOS/jukebox --size "$size" http://127.0.0.1:18888 &
pid=$!
trap 'kill "$pid" 2>/dev/null || :' EXIT
sleep 6
info=$(osascript -l JavaScript - "$pid" <<'JS'
ObjC.import("CoreGraphics");
function run(argv) {
  const read = (ref) => ObjC.deepUnwrap(ObjC.castRefToObject(ref));
  const window = read($.CGWindowListCopyWindowInfo(1, 0)).find((w) => w.kCGWindowOwnerPID == argv[0]);
  if (!window) return "";
  const {X, Y, Width, Height} = window.kCGWindowBounds;
  const locked = read($.CGSessionCopyCurrentDictionary()).CGSSessionScreenIsLocked ? "locked" : "unlocked";
  return [window.kCGWindowNumber, locked, Width + "x" + Height + "+" + X + "+" + Y].join(" ");
}
JS
)
if [ -z "$info" ]; then echo "Jukebox has no window" >&2; exit 1; fi
set -- $info
echo "Window $3"
if [ "$2" = locked ]; then
    echo "NO SCREENSHOT: the screen is locked, so macOS captures a blank window." >&2
    exit 3
fi
screencapture -x -o -l "$1" "$out"
echo "Saved $out"
