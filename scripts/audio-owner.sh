#!/bin/sh
# Mini 2 PCM ownership handoff.
# Report when Quasar's media process has opened its playback PCM.
set -u

STATE_FILE=/tmp/soloist.audio-owner
YIELD_FILE=/tmp/soloist.yield
READY_FILE=/tmp/soloist.audio-owner.ready
READY_TMP=/tmp/soloist.audio-owner.ready.tmp
LOCK_DIR=/tmp/soloist-audio-owner.lock

process_is_mediad() {
    _pid=$1
    [ -r "/proc/$_pid/cmdline" ] || return 1
    _cmd=$(tr '\000' ' ' < "/proc/$_pid/cmdline" 2>/dev/null || true)
    case "$_cmd" in
        "/system/vendor/quasar/maind --mediad"|"/system/vendor/quasar/maind --mediad "*) return 0 ;;
        *) return 1 ;;
    esac
}

publish_quasar_ready() {
    [ -e "$READY_FILE" ] && return 0
    _pids=$(pidof maind 2>/dev/null || true)
    for _pid in $_pids; do
        case "$_pid" in ''|*[!0-9]*) continue ;; esac
        process_is_mediad "$_pid" || continue
        for _fd in /proc/$_pid/fd/*; do
            _target=$(readlink "$_fd" 2>/dev/null || true)
            case "$_target" in
                /dev/snd/pcmC*D*p)
                    : > "$READY_TMP" 2>/dev/null || return 0
                    mv -f "$READY_TMP" "$READY_FILE" 2>/dev/null || rm -f "$READY_TMP"
                    echo "[audio-owner] Quasar speaker PCM ready"
                    return 0
                    ;;
            esac
        done
    done
}

case "${1:-}" in
    watch) ;;
    *) echo "Usage: $0 watch [bridge-pid-file]" >&2; exit 2 ;;
esac

# A stopped guard may still be removing its lock while the new bridge starts.
for _attempt in 1 2 3 4 5; do
    if mkdir "$LOCK_DIR" 2>/dev/null; then break; fi
    [ "$_attempt" != 5 ] || exit 0
    sleep 0.2
done
echo "$$" > "$LOCK_DIR/pid"
cleanup() {
    rm -f "$LOCK_DIR/pid" "$READY_FILE" "$READY_TMP"
    rmdir "$LOCK_DIR" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 0' HUP INT TERM

bridge_is_running() {
    case "${1:-}" in ''|0|*[!0-9]*) return 1;; esac
    IFS= read -r comm 2>/dev/null < "/proc/$1/comm" && [ "$comm" = soloist-bridge ]
}

bridge_pid_file="${2:-}"
bridge_pid=
for _attempt in 1 2 3 4 5 6 7 8 9 10; do
    if [ -r "$bridge_pid_file" ]; then
        IFS= read -r bridge_pid < "$bridge_pid_file" || bridge_pid=
    fi
    if bridge_is_running "$bridge_pid"; then break; fi
    # Older standalone launchers do not always write a PID file.
    for bridge_pid in $(pidof soloist-bridge 2>/dev/null || true); do
        if bridge_is_running "$bridge_pid"; then break 2; fi
    done
    sleep 0.5
done
if ! bridge_is_running "$bridge_pid"; then
    echo "[audio-owner] Bridge did not start in time" >&2
    exit 1
fi

echo "[audio-owner] Mini 2 mode-aware audio handoff started"
_last_owner=
while bridge_is_running "$bridge_pid"; do
    _owner=
    [ ! -r "$STATE_FILE" ] || IFS= read -r _owner < "$STATE_FILE" || true

    if [ "$_owner" = spotify ] && [ ! -e "$YIELD_FILE" ]; then
        [ ! -e "$READY_FILE" ] || rm -f "$READY_FILE"
        if [ "$_last_owner" != spotify ]; then
            echo "[audio-owner] Spotify owns the shared dmix speaker path"
        fi
        _last_owner=spotify
    else
        if [ "$_last_owner" = spotify ]; then
            echo "[audio-owner] Quasar owns the speaker"
        fi
        _last_owner=quasar
        publish_quasar_ready
    fi
    sleep 0.5
done

echo "[audio-owner] Bridge stopped; handoff helper exiting"
