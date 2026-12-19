#!/bin/bash
# Alfred workflow helper for the player server.
#
#   player.sh filter [QUERY]   Script Filter JSON: now playing plus controls
#   player.sh now              Script Filter JSON: now playing only
#   player.sh run COMMAND      Run a control and print a notification line
#
# Alfred passes the workflow configuration as environment variables:
# player_url, player_token, player_ca, and volume_step. Outside Alfred, the
# script also reads PLAYER_URL, PLAYER_TOKEN, and PLAYER_CA. It needs curl
# and jq, which ship with macOS 15 and later.
set -uo pipefail

url="${player_url:-${PLAYER_URL:-http://127.0.0.1:8888}}"
url="${url%/}"
token="${player_token:-${PLAYER_TOKEN:-}}"
ca="${player_ca:-${PLAYER_CA:-}}"
ca="${ca/#\~/$HOME}"
step="${volume_step:-5}"
[[ $step =~ ^[0-9]+$ ]] && ((step >= 1 && step <= 100)) || step=5
cache="${alfred_workflow_cache:-${TMPDIR:-/tmp}/player-alfred}"
mkdir -p "$cache"

status="" type="" body="" problem=""
cleanup() { [[ -n $body ]] && rm -f "$body"; }
trap cleanup EXIT

# request METHOD PATH: fetch into $body and set $status and $type. Returns 1
# with $problem set when the server can't be reached. The token goes to curl
# on stdin so it never shows up in the process list.
request() {
  cleanup
  body=$(mktemp "$cache/response.XXXXXX")
  local args=(--silent --show-error --max-time 10 --request "$1" --output "$body"
    --write-out '%{http_code} %{content_type}' --config -)
  [[ -n $ca ]] && args+=(--cacert "$ca")
  local result
  if ! result=$(printf '%s\n' ${token:+"header = \"Authorization: Bearer $token\""} |
    curl "${args[@]}" "$url$2" 2>"$cache/curl.log"); then
    problem="Can't reach the player at $url. $(sed -E 's/^curl: \([0-9]+\) //' "$cache/curl.log" | head -1)"
    return 1
  fi
  status=${result%% *}
  type=${result#* }
}

# Describe a failed response, preferring the server's JSON message.
failure() {
  if [[ $status == 401 ]]; then
    echo "The player rejected the token. Check the workflow configuration."
    return
  fi
  local message
  message=$(jq -r '.error // empty' "$body" 2>/dev/null)
  echo "${message:-The player returned HTTP $status.}"
}

# call METHOD PATH: request and require HTTP 200. Prints a problem on failure.
call() {
  request "$@" || { echo "$problem"; return 1; }
  [[ $status == 200 ]] || { failure; return 1; }
}

field() { jq -r "$1 // empty" "$body"; }

clock() {
  local seconds=${1%.*}
  [[ $seconds =~ ^[0-9]+$ ]] || { echo "–:––"; return; }
  printf '%d:%02d' $((seconds / 60)) $((seconds % 60))
}

# Save the cover once per song so Alfred shows the right icon. Prints the path.
cover() {
  local key=$1 file="" candidate
  for candidate in "$cache/cover-$key".*; do
    [[ -e $candidate ]] && { file=$candidate; break; }
  done
  if [[ -z $file ]]; then
    request GET /artwork || { cleanup; return 1; }
    case $status/$type in
      200/image/jpeg) file="$cache/cover-$key.jpg" ;;
      200/image/png) file="$cache/cover-$key.png" ;;
      200/image/gif) file="$cache/cover-$key.gif" ;;
      200/image/webp) file="$cache/cover-$key.webp" ;;
      *) cleanup; return 1 ;;
    esac
    mv "$body" "$file"
    body=""
    # Keep the ten most recent covers. The names are hex digests.
    # shellcheck disable=SC2012
    ls -t "$cache"/cover-* 2>/dev/null | tail -n +11 | while IFS= read -r old; do rm -f "$old"; done
  fi
  echo "$file"
}

html() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'; }

# A small card for Quick Look. Press Shift or ⌘Y on the Now Playing result.
card() {
  local name=$1 artist=$2 album=$3 detail=$4 art=$5 image=""
  if [[ -n $art ]]; then
    local mime
    mime=$(file --brief --mime-type "$art")
    image="<img src=\"data:$mime;base64,$(base64 -i "$art")\" alt=\"\">"
  fi
  cat >"$cache/now-playing.html" <<EOF
<!doctype html>
<html><head><meta charset="utf-8"><title>Now Playing</title>
<style>
:root{color-scheme:light dark}
body{margin:0;font:15px -apple-system,BlinkMacSystemFont,sans-serif;display:grid;place-items:center;min-height:100vh;background:#16141a;color:#f4f1ea}
main{width:min(88vw,420px);text-align:center}
img{width:100%;aspect-ratio:1;object-fit:cover;border-radius:14px;box-shadow:0 18px 48px #000a}
h1{font:600 26px/1.2 Georgia,serif;margin:22px 0 6px}
p{margin:4px 0;color:#c9c2d4}
small{display:block;margin-top:12px;color:#8f879b;letter-spacing:.04em;text-transform:uppercase;font-size:12px}
</style></head>
<body><main>$image
<h1>$(html <<<"$name")</h1><p>$(html <<<"$artist")</p><p><em>$(html <<<"$album")</em></p>
<small>$(html <<<"$detail")</small></main></body></html>
EOF
  echo "$cache/now-playing.html"
}

# Build the Now Playing result as JSON. Sets $state for the control list.
state=""
now_item() {
  if ! request GET /now; then
    jq -n --arg title "Can't reach the player" --arg subtitle "$problem" \
      '{title:$title, subtitle:$subtitle, valid:false, icon:{path:"icon.png"}}'
    return
  fi
  if [[ $status != 200 ]]; then
    jq -n --arg subtitle "$(failure)" '{title:"Player error", subtitle:$subtitle, valid:false}'
    return
  fi
  state=$(field .state)
  local name artist album position duration
  name=$(field .track.name)
  artist=$(field .track.artist)
  album=$(field .track.album)
  position=$(field .position)
  duration=$(field .track.duration)
  if [[ -z $name ]]; then
    jq -n --arg state "$state" '{title:"Nothing playing", subtitle:"Music is \($state). Press Enter to play.",
      arg:"toggle", match:"now playing nothing", icon:{path:"icon.png"},
      mods:{cmd:{arg:"open", subtitle:"Open the web player"}}}'
    return
  fi
  local label=Paused
  [[ $state == playing ]] && label=Playing
  [[ $state == stopped ]] && label=Stopped
  local detail
  detail="$label · $(clock "$position") / $(clock "$duration")"
  local key art="" page
  key=$(printf '%s|%s|%s' "$name" "$artist" "$album" | shasum | cut -c1-16)
  art=$(cover "$key") || art=""
  page=$(card "$name" "$artist" "$album" "$detail" "$art")
  jq -n --arg name "$name" --arg artist "$artist" --arg album "$album" --arg detail "$detail" \
    --arg art "${art:-icon.png}" --arg page "$page" '{
      title: $name,
      subtitle: ([[$artist, $album] | map(select(length > 0)) | join(" — "), $detail] | map(select(length > 0)) | join("  ·  ")),
      arg: "toggle",
      match: "now playing \($name) \($artist) \($album)",
      icon: {path: $art},
      quicklookurl: $page,
      text: {copy: ([$name, $artist] | map(select(length > 0)) | join(" — ")), largetype: "\($name)\n\($artist)\n\($album)"},
      mods: {cmd: {arg: "open", subtitle: "Open the web player"}}
    }'
}

controls() {
  local toggle=Play
  [[ $state == playing ]] && toggle=Pause
  jq -n --arg toggle "$toggle" --arg step "$step" '[
    {title:$toggle, subtitle:"Play or pause Music", arg:"toggle", match:"play pause toggle resume"},
    {title:"Next Track", subtitle:"Skip to the next track", arg:"next", match:"next skip forward track"},
    {title:"Previous Track", subtitle:"Go back one track", arg:"previous", match:"previous back rewind track"},
    {title:"Volume Up", subtitle:"Raise the Mac'"'"'s volume by \($step)", arg:"volume-up", match:"volume up louder raise"},
    {title:"Volume Down", subtitle:"Lower the Mac'"'"'s volume by \($step)", arg:"volume-down", match:"volume down quieter lower"},
    {title:"Mute or Unmute", subtitle:"Toggle the Mac'"'"'s output mute", arg:"mute", match:"mute unmute silence volume"},
    {title:"Shuffle", subtitle:"Turn shuffle on or off", arg:"shuffle", match:"shuffle random"},
    {title:"Repeat", subtitle:"Cycle repeat off, all, and one", arg:"repeat", match:"repeat loop"},
    {title:"Open Web Player", subtitle:"Open the player in your browser", arg:"open", match:"open web player browser"}
  ] | map(. + {icon:{path:"icon.png"}})'
}

# Run now_item in this shell, not a subshell, so it can set $state.
filter() {
  local item
  item=$(mktemp "$cache/item.XXXXXX")
  now_item >"$item"
  jq -n --slurpfile now "$item" --argjson list "$(controls)" '{skipknowledge:true, items:($now + $list)}'
  rm -f "$item"
}

now() {
  local item
  item=$(mktemp "$cache/item.XXXXXX")
  now_item >"$item"
  jq -n --slurpfile now "$item" '{items:$now}'
  rm -f "$item"
}

playback() {
  local name artist
  name=$(field .track.name)
  artist=$(field .track.artist)
  if [[ -z $name ]]; then echo "$1 Nothing playing"; return; fi
  echo "$1 $name${artist:+ — $artist}"
}

volume() {
  if [[ $(field .muted) == true ]]; then echo "🔇 Muted ($(field .volume)%)"; else echo "🔊 Volume $(field .volume)%"; fi
}

run() {
  case ${1:-} in
    toggle)
      call POST /toggle || return
      if [[ $(field .state) == playing ]]; then playback "▶"; else playback "⏸ Paused ·"; fi
      ;;
    next) call POST /next && playback "⏭" ;;
    previous) call POST /previous && playback "⏮" ;;
    volume-up) call POST "/volume/up?amount=$step" && volume ;;
    volume-down) call POST "/volume/down?amount=$step" && volume ;;
    mute) call POST /mute && volume ;;
    shuffle) call POST /shuffle && echo "🔀 Shuffle $([[ $(jq -r .shuffle "$body") == true ]] && echo on || echo off)" ;;
    repeat) call POST /repeat && echo "🔁 Repeat $(field .repeat)" ;;
    open) open "$url/" ;;
    *) echo "Unknown command: ${1:-}" ;;
  esac
}

case ${1:-} in
  filter) filter ;;
  now) now ;;
  run) run "${2:-}" ;;
  *) echo "usage: player.sh filter|now|run COMMAND" >&2; exit 2 ;;
esac
