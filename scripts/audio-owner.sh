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

bridge_is_alive() {
    _pids=$(pidof soloist-bridge 2>/dev/null || true)
    for _pid in $_pids; do
        case "$_pid" in ''|*[!0-9]*) continue ;; esac
        [ "$(cat "/proc/$_pid/comm" 2>/dev/null || true)" = soloist-bridge ] && return 0
    done
    return 1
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
    *) echo "Usage: $0 watch" >&2; exit 2 ;;
esac

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    exit 0
fi
echo "$$" > "$LOCK_DIR/pid"
cleanup() {
    rm -f "$LOCK_DIR/pid" "$READY_FILE" "$READY_TMP"
    rmdir "$LOCK_DIR" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 0' HUP INT TERM

echo "[audio-owner] Mini 2 mode-aware audio handoff started"
_last_owner=
while bridge_is_alive; do
    _owner=$(cat "$STATE_FILE" 2>/dev/null || true)

    if [ "$_owner" = spotify ] && [ ! -e "$YIELD_FILE" ]; then
        rm -f "$READY_FILE" "$READY_TMP"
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
    sleep 0.1
done

echo "[audio-owner] Bridge stopped; handoff helper exiting"
