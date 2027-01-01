#!/bin/sh
# Keep the firmware loader environment inside this process, away from Soloist.
unset LD_PRELOAD LD_LIBRARY_PATH

get_master() {
    "$mixer" get Master || "$mixer" get 'Master Playback Volume'
}

run_mixer() {
    case "$1" in
        get) get_master ;;
        initial)
            # Use the same mixer and control as the diagnostic command.
            level=$(get_master | awk -F'[][]' '/%/ { gsub(/%/, "", $2); print $2; exit }')
            case "$level" in ''|*[!0-9]*) return 1 ;; esac
            [ "$level" -le 100 ] || level=100
            echo "$level"
            ;;
        set)
            "$mixer" set Master "$2%" ||
            "$mixer" set 'Master Playback Volume' "$2%" ||
            "$mixer" sset Master "$2%"
            ;;
    esac
}

case "$1" in
    get|initial) ;;
    set)
        case "$2" in ''|*[!0-9]*) exit 2 ;; esac
        [ "$2" -le 100 ] || exit 2
        ;;
    *) exit 2 ;;
esac

mixer=amixer
if command -v amixer >/dev/null 2>&1 && run_mixer "$@" 2>/dev/null; then
    exit 0
fi

# Mini 1: the bridge PATH omits the firmware mixer, which also needs libasound.
mixer=/system/workdir/bin/amixer
if [ -x "$mixer" ]; then
    export LD_LIBRARY_PATH=/system/vendor/quasar/libs
    run_mixer "$@" && exit 0
fi
echo "[mixer] Cannot $1 Master volume with amixer" >&2
exit 1
