#!/bin/sh
# Generate a disposable CA. Never install it into the user's trust store.
set -eu
tmp=$(mktemp -d)
pid=
cleanup() {
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || :
        wait "$pid" 2>/dev/null || :
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
export CAROOT="$tmp/ca"
mkdir "$CAROOT"
mkcert -pkcs12 -p12-file "$tmp/test.p12" 127.0.0.1 >/dev/null 2>&1
port=${TEST_PORT:-19288}
url="https://127.0.0.1:$port"
export PLAYER_BIND=127.0.0.1 PLAYER_PORT="$port" PLAYER_TOKEN=test PLAYER_TLS="$tmp/test.p12"
export HOME="$tmp"
unset PLAYER_TLS_PASSWORD
"$1" >"$tmp/log" &
pid=$!
for _ in $(seq 1 50); do
    kill -0 "$pid" || exit 1
    if grep -q 'Listening on https://' "$tmp/log"; then break; fi
    sleep 0.1
done
grep -q 'Listening on https://' "$tmp/log"
request() {
    curl --noproxy '*' --max-time 5 --cacert "$CAROOT/rootCA.pem" -sS "$@"
}
request -f "$url/" >"$tmp/page"
sed -E 's/data-ui-version="[a-f0-9]{64}"/data-ui-version="__UI_VERSION__"/' "$tmp/page" | cmp - index.html
request -f "$url/client" >"$tmp/client"
grep -q 'setPlayerFullscreen' "$tmp/client"
grep -q 'function desktopArtwork' "$tmp/client"
# Desktop cover loading must retry /artwork rather than downgrading to /thumbnail.
if sed -n '/function desktopArtwork/,/^}/p' "$tmp/client" | grep -q '/thumbnail'; then
    echo 'Unexpected thumbnail fallback in desktopArtwork' >&2
    exit 1
fi
# Throttled TLS download of a multi-segment response must complete without truncation.
request -f --max-time 15 --limit-rate 50k "$url/client" | cmp - "$tmp/client"
request -f "$url/figtree.woff2" | cmp - web/figtree.woff2
test "$(request -o /dev/null -w '%{http_code}' "$url/events")" = 401
# The initial SSE comment arrives before Music supplies its first snapshot.
request -N -H 'Authorization: Bearer test' "$url/events" 2>/dev/null | head -n 1 >"$tmp/first"
grep -q '^: connected' "$tmp/first"
if request "http://127.0.0.1:$port/" >/dev/null 2>&1; then
    echo 'Unexpected plaintext response' >&2
    exit 1
fi
echo 'HTTPS integration test passed.'
