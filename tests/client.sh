#!/bin/sh
# Exercise both native clients without a display or a running Music server.
set -eu
bin=$1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export XDG_CONFIG_HOME="$tmp"
unset PLAYER_URL
mkdir "$tmp/player"
config="$tmp/jukebox/config.ini"
legacy="$tmp/player/client.cfg"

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

"$bin" --help | grep -q 'jukebox'
"$bin" --help | grep -Fq 'jukebox/config.ini'
check http://127.0.0.1:8888
if [ "$(uname -s)" = Linux ]; then
    printf 'https://old.local\n' >"$tmp/player/client-url"
    check https://old.local
    test -f "$config"
    test ! -e "$tmp/player/client-url"
    rm "$config"
    printf 'https://other.local\n' >"$tmp/player/client-url"
fi
printf 'https://previous.local\n' >"$legacy"
check https://previous.local
test ! -e "$legacy"
test "$(cat "$config")" = "url = https://previous.local"
rm "$config"
old="$tmp/player/client.ini"
printf 'bad-url\n' >"$old"
invalid
test -f "$old"
test ! -e "$config"
printf '  https://mini.local:8888/  \n' >"$old"
check https://mini.local:8888/
test ! -e "$old"
test "$(cat "$config")" = "url = https://mini.local:8888/"
printf 'https://ignored.local\n' >"$old"
printf 'https://ignored.local\n' >"$legacy"
printf ' # comment\n; comment\nfuture = yes\n  url = https://new.local  \r\n' >"$config"
check https://new.local
test "$(cat "$old")" = https://ignored.local
printf 'url=http://one.local\nurl=http://two.local\n' >"$config"
invalid
printf 'url = \n' >"$config"
invalid
printf 'future = yes\n' >"$config"
check http://127.0.0.1:8888
test "$(cat "$legacy")" = https://ignored.local
printf 'not a URL\n' >"$config"
invalid
export PLAYER_URL=http://music.local
check http://music.local
check https://example.com --url https://example.com
check http://localhost:8888 -u http://localhost:8888
check 'http://[::1]:8888' --url='http://[::1]:8888'
check https://example.com:443 https://example.com:443
check http://music.local --size 1920x720
check https://example.com --size=1920x720 https://example.com
for bad in 1920 1920x 1920x720px 1920x-720 200x720 ''; do
    invalid --size "$bad"
done
invalid --size
invalid --url
invalid http://one.local http://two.local
invalid --url http://one.local http://two.local
for bad in 'file:///tmp' 'https://' 'https://host/a' 'http://a:b@host' 'http://host?foo' 'https://host#fragment' 'https://host:99999'; do
    invalid "$bad"
done
echo "Desktop client address checks passed."
