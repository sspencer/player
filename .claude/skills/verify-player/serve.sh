#!/bin/sh
# Build the working tree, run the HTTPS test, and (re)start the result on
# 127.0.0.1:18888. Leaves ./player and the live server alone.
# Usage: sh serve.sh [stop]
set -eu
cd "$(dirname "$0")/../../.."
run=/tmp/player-verify-$(id -u)
mkdir -p "$run/home"
pkill -f "^$run/player " || :
if [ "${1:-}" = stop ]; then exit 0; fi

if ! make test-https >"$run/build.log" 2>&1; then
    tail -40 "$run/build.log" >&2
    exit 1
fi
mv player_https_test "$run/player"
# An empty HOME skips the user's config.ini, which can turn on TLS or a token.
env -u PLAYER_TOKEN -u PLAYER_TLS HOME="$run/home" \
    nohup "$run/player" -b 127.0.0.1 -p 18888 >"$run/server.log" 2>&1 </dev/null &
pid=$!
for _ in $(seq 1 50); do
    if ! kill -0 "$pid" 2>/dev/null; then cat "$run/server.log" >&2; exit 1; fi
    if grep -q '^Listening' "$run/server.log"; then
        echo "http://127.0.0.1:18888 pid=$pid log=$run/server.log"
        exit 0
    fi
    sleep 0.1
done
echo "Server did not start. See $run/server.log" >&2
exit 1
