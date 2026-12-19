#!/usr/bin/env bash
# Automated integration test for alfred/workflow/player.sh against a local mock server.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "$0")/.." && pwd)
PLAYER_SH="$ROOT_DIR/alfred/workflow/player.sh"

tmp=$(mktemp -d)
pid=""
cleanup() {
  if [[ -n $pid ]]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

port_file="$tmp/port"
now_file="$tmp/now.json"
artwork_hits="$tmp/artwork_hits"
cache_dir="$tmp/cache"
mkdir -p "$cache_dir"
: >"$artwork_hits"

python3 - "$port_file" "$now_file" "$artwork_hits" <<'PY' &
import base64
import http.server
import json
import os
import sys
import urllib.parse

port_file, now_file, artwork_hits = sys.argv[1], sys.argv[2], sys.argv[3]
TOKEN = "test-secret"
# Valid 1x1 transparent PNG
PNG_BYTES = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
)

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def _authorized(self):
        return self.headers.get("Authorization") == f"Bearer {TOKEN}"

    def _send_json(self, code, payload):
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if not self._authorized():
            self._send_json(401, {"error": "Unauthorized"})
            return
        path = urllib.parse.urlparse(self.path).path
        if path == "/now":
            with open(now_file, "rb") as f:
                raw = f.read()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
        elif path == "/artwork":
            with open(artwork_hits, "a", encoding="utf-8") as f:
                f.write("hit\n")
            self.send_response(200)
            self.send_header("Content-Type", "image/png")
            self.send_header("Content-Length", str(len(PNG_BYTES)))
            self.end_headers()
            self.wfile.write(PNG_BYTES)
        else:
            self._send_json(404, {"error": "Not found"})

    def do_POST(self):
        if not self._authorized():
            self._send_json(401, {"error": "Unauthorized"})
            return
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/toggle":
            self._send_json(200, {
                "state": "paused",
                "position": 65,
                "track": {
                    "name": "So What",
                    "artist": "Miles Davis",
                    "album": "Kind of Blue",
                    "duration": 562,
                },
            })
        elif parsed.path == "/volume/up":
            qs = urllib.parse.parse_qs(parsed.query)
            amount = int(qs.get("amount", ["5"])[0])
            self._send_json(200, {"volume": 50 + amount, "muted": False})
        else:
            self._send_json(404, {"error": "Not found"})

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
port = server.server_address[1]
with open(port_file + ".tmp", "w", encoding="utf-8") as f:
    f.write(str(port))
os.replace(port_file + ".tmp", port_file)
server.serve_forever()
PY
pid=$!

for _ in $(seq 1 50); do
  kill -0 "$pid" 2>/dev/null || { echo "Mock server exited early" >&2; exit 1; }
  [[ -s $port_file ]] && break
  sleep 0.1
done
[[ -s $port_file ]] || { echo "Timed out waiting for mock server port" >&2; exit 1; }
port=$(cat "$port_file")

export player_url="http://127.0.0.1:$port"
export player_token="test-secret"
export alfred_workflow_cache="$cache_dir"
export volume_step=5
export NO_PROXY="127.0.0.1"
unset player_ca PLAYER_CA

fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. `now` with normal track (title, artist, album, cover fetched & cached)
cat >"$now_file" <<'JSON'
{
  "state": "playing",
  "position": 65,
  "track": {
    "name": "So What",
    "artist": "Miles Davis",
    "album": "Kind of Blue",
    "duration": 562
  }
}
JSON

out=$("$PLAYER_SH" now)
[[ $(jq -r '.items | length' <<<"$out") == "1" ]] || fail "now should return 1 item"
[[ $(jq -r '.items[0].title' <<<"$out") == "So What" ]] || fail "unexpected title: $out"
[[ $(jq -r '.items[0].subtitle' <<<"$out") == "Miles Davis — Kind of Blue  ·  Playing · 1:05 / 9:22" ]] || fail "unexpected subtitle: $(jq -r '.items[0].subtitle' <<<"$out")"
icon_path=$(jq -r '.items[0].icon.path' <<<"$out")
[[ $icon_path == "$cache_dir"/cover-*.png && -f $icon_path ]] || fail "expected cached cover png, got: $icon_path"
[[ $(wc -l <"$artwork_hits" | tr -d ' ') == "1" ]] || fail "expected 1 artwork fetch"

# Second `now` call for the same track should reuse cached cover without fetching /artwork again
out2=$("$PLAYER_SH" now)
[[ $(jq -r '.items[0].icon.path' <<<"$out2") == "$icon_path" ]] || fail "cached cover path changed"
[[ $(wc -l <"$artwork_hits" | tr -d ' ') == "1" ]] || fail "expected cover to be cached without extra /artwork fetch"

# 2. `now` with empty artist and album (subtitle must have NO leading "  ·  ")
cat >"$now_file" <<'JSON'
{
  "state": "playing",
  "position": 12,
  "track": {
    "name": "Untitled Track",
    "artist": "",
    "album": "",
    "duration": 180
  }
}
JSON

out_empty=$("$PLAYER_SH" now)
subtitle_empty=$(jq -r '.items[0].subtitle' <<<"$out_empty")
[[ $subtitle_empty == "Playing · 0:12 / 3:00" ]] || fail "expected clean subtitle without leading separator, got: '$subtitle_empty'"
[[ $subtitle_empty != "  ·  "* ]] || fail "subtitle starts with leading separator: '$subtitle_empty'"

# 3. `filter` output has `items` with Now Playing + controls
cat >"$now_file" <<'JSON'
{
  "state": "playing",
  "position": 65,
  "track": {
    "name": "So What",
    "artist": "Miles Davis",
    "album": "Kind of Blue",
    "duration": 562
  }
}
JSON

out_filter=$("$PLAYER_SH" filter)
[[ $(jq -r '.skipknowledge' <<<"$out_filter") == "true" ]] || fail "expected skipknowledge=true"
[[ $(jq -r '.items | length' <<<"$out_filter") == "10" ]] || fail "expected 10 items (now + 9 controls)"
[[ $(jq -r '.items[0].title' <<<"$out_filter") == "So What" ]] || fail "first filter item should be Now Playing"
[[ $(jq -r '.items[1].title' <<<"$out_filter") == "Pause" ]] || fail "second filter item should be Pause when playing"
[[ $(jq -r '.items[1].arg' <<<"$out_filter") == "toggle" ]] || fail "expected toggle control arg"
jq -e '[.items[1:][].arg] == ["toggle","next","previous","volume-up","volume-down","mute","shuffle","repeat","open"]' <<<"$out_filter" >/dev/null \
  || fail "unexpected control args in filter output"

# 4. `run toggle` and `run volume-up`
toggle_out=$("$PLAYER_SH" run toggle)
[[ $toggle_out == "⏸ Paused · So What — Miles Davis" ]] || fail "unexpected toggle output: $toggle_out"

vol_out=$("$PLAYER_SH" run volume-up)
[[ $vol_out == "🔊 Volume 55%" ]] || fail "unexpected volume-up output: $vol_out"

# 5. `401` rejected token message
out_401=$(player_token="wrong-token" "$PLAYER_SH" now)
[[ $(jq -r '.items[0].title' <<<"$out_401") == "Player error" ]] || fail "expected Player error title on 401"
[[ $(jq -r '.items[0].valid' <<<"$out_401") == "false" ]] || fail "expected valid=false on 401"
[[ $(jq -r '.items[0].subtitle' <<<"$out_401") == "The player rejected the token. Check the workflow configuration." ]] \
  || fail "unexpected 401 subtitle: $(jq -r '.items[0].subtitle' <<<"$out_401")"

set +e
run_401=$(player_token="wrong-token" "$PLAYER_SH" run toggle)
rc_401=$?
set -e
[[ $rc_401 -ne 0 ]] || fail "expected non-zero exit code on 401 run"
[[ $run_401 == "The player rejected the token. Check the workflow configuration." ]] \
  || fail "unexpected 401 run output: $run_401"

echo "Alfred workflow test passed."
