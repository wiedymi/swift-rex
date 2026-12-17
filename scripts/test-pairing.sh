#!/bin/sh
# Optional network test. Uses two clean Rex homes and the public Rex relays.
set -eu
cd "$(dirname "$0")/.."
binary=$(command -v "${REX_BIN:-rex}") || { echo 'Set REX_BIN to a Rex CLI with pairing.' >&2; exit 1; }
case "$binary" in /*) ;; *) binary="$PWD/$binary" ;; esac
"$binary" pair --help | grep -F 'rex pair [LINK]' >/dev/null || { echo 'Rex with pair LINK is required.' >&2; exit 1; }
root=$(mktemp -d /tmp/rex-pair.XXXXXXXX)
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
cat > "$root/cli" <<'SH'
#!/bin/sh
root=$(dirname "$0")
exec env -i HOME="$root" TMPDIR="$root" PATH=/usr/bin:/bin SHELL=/bin/sh "$SWIFT_REX_PAIR_BINARY" "$@"
SH
chmod 700 "$root/cli"
export SWIFT_REX_PAIR_BINARY="$binary"
export SWIFT_REX_PAIR_CLI="$root/cli"
export SWIFT_REX_PAIR_SOCKET="$root/Library/Application Support/rex/server.sock"
"$root/cli" server run --restore=false >"$root/server.log" 2>&1 &
pid=$!
attempt=0
until [ -S "$SWIFT_REX_PAIR_SOCKET" ]; do
    if ! kill -0 "$pid" 2>/dev/null || [ "$attempt" -ge 100 ]; then
        echo 'Could not start isolated joining server.' >&2
        exit 1
    fi
    attempt=$((attempt+1))
    sleep 0.1
done
REX_BIN="${REX_OWNER_BIN:-$binary}" scripts/test-live.sh swift test --filter pairTwoTestServers
