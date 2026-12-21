#!/bin/sh
# Exercise both native clients without a display or a running Music server.
set -eu
bin=$1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export XDG_CONFIG_HOME="$tmp"
unset PLAYER_URL
mkdir "$tmp/player"
cfg="$tmp/player/client.cfg"

check() {
    expected=$1
    shift
    actual=$("$bin" --print-url "$@")
    if [ "$actual" != "$expected" ]; then
        echo "Expected $expected, got $actual" >&2
        exit 1
    fi
}
invalid() {
    if "$bin" --print-url "$@" >/dev/null 2>&1; then
        echo "Unexpected success for $*" >&2
        exit 1
    else
        test "$?" = 2
    fi
}

"$bin" --help | grep -q 'player-client'
check http://127.0.0.1:8888
if [ "$(uname -s)" = Linux ]; then
    printf 'https://old.local\n' >"$tmp/player/client-url"
    check https://old.local
    test -f "$cfg"
    test ! -e "$tmp/player/client-url"
    printf 'https://other.local\n' >"$tmp/player/client-url"
fi
printf '  https://mini.local:8888/  \n' >"$cfg"
check https://mini.local:8888/
printf 'not a URL\n' >"$cfg"
invalid
export PLAYER_URL=http://music.local
check http://music.local
check https://example.com --url https://example.com
check http://localhost:8888 -u http://localhost:8888
check 'http://[::1]:8888' --url='http://[::1]:8888'
check https://example.com:443 https://example.com:443
invalid --url
invalid http://one.local http://two.local
invalid --url http://one.local http://two.local
for bad in 'file:///tmp' 'https://' 'https://host/a' 'http://a:b@host' 'http://host?foo' 'https://host#fragment' 'https://host:99999'; do
    invalid "$bad"
done
echo "Desktop client address checks passed."
