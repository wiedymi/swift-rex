#!/bin/sh
# Give the tests a fresh local server. Never select a running personal server.
set -eu
cd "$(dirname "$0")/.."
binary=$(command -v "${REX_BIN:-rex}") || { echo 'Set REX_BIN to the Rex executable.' >&2; exit 1; }
root=$(mktemp -d /tmp/swift-rex.XXXXXXXX)
pid=
cleanup() {
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || :
        wait "$pid" 2>/dev/null || :
    fi
    rm -rf "$root"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
socket="$root/server.sock"
: > "$root/config.lua"
env -i HOME="$root" TMPDIR="$root" PATH=/usr/bin:/bin SHELL=/bin/sh \
    "$binary" server run --listen "$socket" --config "$root/config.lua" \
    --state-dir "$root/state" --restore=false >"$root/server.log" 2>&1 &
pid=$!
attempt=0
until [ -S "$socket" ]; do
    if ! kill -0 "$pid" 2>/dev/null || [ "$attempt" -ge 100 ]; then
        echo 'Could not start the isolated Rex server.' >&2
        exit 1
    fi
    attempt=$((attempt+1))
    sleep 0.1
done
export SWIFT_REX_TEST_SOCKET="$socket"
if [ "$#" -eq 0 ]; then
    swift test
else
    export TEST_RUNNER_SWIFT_REX_TEST_SOCKET="$socket"
    "$@"
fi
