#!/bin/sh
# Port choice when the firmware already listens on 9090, and migration of older start.sh files.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/net" "$tmp/i/scripts"
export SOLOIST_PROC_NET="$tmp/net" SOLOIST_PORT_FILE="$tmp/port"
fail() { echo "FAIL $1" >&2; exit 1; }
eq() { [ "$2" = "$3" ] || fail "$1: got '$2', want '$3'"; echo "PASS $1"; }
port() { sh "$root/scripts/soloist-port.sh" "$@"; }
row() { echo "   0: $1 00000000:0000 $2 00000000:00000000 00:00000000 00000000     0        0 1580 1"; }

eq 'no saved port means 9090' "$(port)" 9090
row 0100007F:1F90 0A > "$tmp/net/tcp"
eq 'free 9090 is used' "$(port pick)" 9090
row 0100007F:2382 01 > "$tmp/net/tcp"
eq 'a mere connection does not occupy the port' "$(port pick)" 9090
row 0100007F:2382 0A > "$tmp/net/tcp"
eq 'busy 9090 falls back' "$(port pick)" 9095
eq 'the choice is saved' "$(port)" 9095
row 00000000000000000000000000000000:2387 0A > "$tmp/net/tcp6"
eq 'IPv6 listeners count' "$(port pick)" 9096
echo 'junk; reboot' > "$tmp/port"
eq 'damaged file means 9090' "$(port)" 9090

cp "$root/scripts/soloist-port.sh" "$tmp/i/scripts/"
launch() {
    printf '#!/bin/sh\nexport APULSE_EXTERNAL_VOLUME=1\nexport APULSE_YIELD_PATH=/tmp/x\nAPI_KEY="k"\nDUCK_PRELOAD="/libsoloist_duck.so"\nexport ALSA_PLUGIN_DIR=/x\n'
    printf '%sLD_LIBRARY_PATH="/l" \\\nLD_PRELOAD="$DUCK_PRELOAD" \\\n%s/data/opt/soloist/bin/soloist \\\n    -n "Кухня" \\\n    -w 127.0.0.1:9090 \\\n    --initial-volume "20" &\necho end\n' "$1" "$2"
}
for form in plain wrapped; do
    if [ $form = plain ]; then launch '' 'nohup '; else launch 'nohup env ' ''; fi > "$tmp/i/start.sh"
    SOLOIST_DT_COMPAT=test sh "$root/scripts/migrate-standalone-start.sh" "$tmp/i"
    eq "$form start.sh: port is no longer pinned" "$(grep -c '127.0.0.1:9090' "$tmp/i/start.sh" || true)" 0
    eq "$form start.sh: player gets the chosen port" "$(grep -c -- '-w "127.0.0.1:$WS_PORT" \\$' "$tmp/i/start.sh")" 1
    eq "$form start.sh: port is chosen right before launch" "$(grep -A1 '^WS_PORT=' "$tmp/i/start.sh" | tail -n 1 | grep -c LD_LIBRARY_PATH)" 1
    sh -n "$tmp/i/start.sh" || fail 'syntax'
    cp "$tmp/i/start.sh" "$tmp/once"
    SOLOIST_DT_COMPAT=test sh "$root/scripts/migrate-standalone-start.sh" "$tmp/i"
    cmp -s "$tmp/once" "$tmp/i/start.sh" || fail "$form start.sh: second run changed the file"
done
echo 'Port tests passed'
