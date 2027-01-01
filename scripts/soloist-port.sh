#!/bin/sh
# WebSocket port of Soloist. Station 3 (orion) firmware runs pw-yaape on 127.0.0.1:9090,
# so Soloist cannot bind its usual port there.
#   soloist-port.sh pick   choose a free port before the player starts, save and print it
#   soloist-port.sh        print the saved port (9090 if none)
# The bridge, helper scripts and external controllers read the same file.
export PATH="/bin:/usr/bin:/sbin:/usr/sbin:$PATH"
PORT_FILE="${SOLOIST_PORT_FILE:-/tmp/soloist.port}"
PROC_NET="${SOLOIST_PROC_NET:-/proc/net}"

# Column 2 is the local address as HEXIP:HEXPORT, column 4 is the state, 0A = LISTEN.
busy() {
    _hex=$(printf '%04X' "$1")
    cat "$PROC_NET/tcp" "$PROC_NET/tcp6" 2>/dev/null |
        awk -v port="$_hex" '$4 == "0A" {n = split($2, a, ":"); if (a[n] == port) {found = 1; exit}} END {exit !found}'
}

if [ "${1:-}" = pick ]; then
    port=9090
    for candidate in 9090 9095 9096 9097 9098; do
        if ! busy "$candidate"; then port=$candidate; break; fi
    done
    echo "$port" > "$PORT_FILE.$$" && mv -f "$PORT_FILE.$$" "$PORT_FILE"
    echo "$port"
    exit 0
fi

port=$(cat "$PORT_FILE" 2>/dev/null)
case "$port" in ''|*[!0-9]*) port=9090 ;; esac
echo "$port"
