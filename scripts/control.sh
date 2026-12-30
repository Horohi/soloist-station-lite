#!/bin/sh
export PATH="/bin:/usr/bin:/sbin:/usr/sbin:$PATH"
unset LD_LIBRARY_PATH LD_PRELOAD

# Register in the bridge's event order; workers never block admission on HTTP.
if [ -n "${YAM_PKG:-}" ] && [ -d "$YAM_PKG/share/horohi.soloist/bin" ]; then
    BASE_DIR="$YAM_PKG/share/horohi.soloist"
else
    BASE_DIR="$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)"
    if [ ! -d "$BASE_DIR/bin" ] && [ ! -f "$BASE_DIR/scripts/request_state.sh" ]; then
        if [ -d "${YAM_ROOT:-/data/yam}/share/horohi.soloist/bin" ]; then
            BASE_DIR="${YAM_ROOT:-/data/yam}/share/horohi.soloist"
        else
            BASE_DIR="/data/opt/soloist"
        fi
    fi
fi
SOLOIST_BIN="$BASE_DIR/bin/soloist"
if [ -f "$BASE_DIR/scripts/request_state.sh" ]; then
    . "$BASE_DIR/scripts/request_state.sh"
elif [ -f "$BASE_DIR/bin/request_state.sh" ]; then
    . "$BASE_DIR/bin/request_state.sh"
else
    . /data/opt/soloist/scripts/request_state.sh
fi

case "$1" in
    search|search-remote|enqueue|like-current|unlike-current) request_begin || exit 1;;
    play|play-remote|pause|next|prev|toggle|toggle-remote|activate|deactivate) request_begin hold || exit 1;;
    seek)
        case "${2:-}" in ''|*[!0-9]*) exit 2;; esac
        request_begin hold || exit 1;;
    shuffle|repeat) request_lock 8 50 || exit 1; GENERATION=;;
    auto-next|auto-repeat)
        GENERATION=$3
        case "$GENERATION" in ''|*[!0-9]*) exit 2;; esac
        request_lock 8 50 || exit 1;;
    clean-cache|clean-cache-full|volume|what-is-playing)
        ;;
    *) exit 2;;
esac

# The bridge advances its FIFO after admission, while this process keeps working.
if [ "${SOLOIST_BRIDGE_ADMISSION:-}" = 1 ]; then
    printf A >&3 || exit 1
    exec 3>&-
fi
CACHE_DIR="${SOLOIST_CACHE_DIR:-/tmp/soloist_cache/cache}"
if [ -n "${YAM_RUN:-}" ] && [ -z "${SOLOIST_CACHE_DIR:-}" ] && [ -d "$YAM_RUN/soloist_cache/cache" ]; then
    CACHE_DIR="$YAM_RUN/soloist_cache/cache"
fi
if [ "$1" = clean-cache ]; then
    if [ -d "$CACHE_DIR" ]; then
        # BusyBox find lacks -amin and -delete; use -mmin +1 -exec rm -f {} +
        find "$CACHE_DIR" -type f -mmin +1 -exec rm -f {} + 2>/dev/null || true
        CACHE_KB=$(du -sk "$CACHE_DIR" 2>/dev/null | awk '{print $1}')
        if [ "${CACHE_KB:-0}" -gt 16384 ]; then
            for f in $(find "$CACHE_DIR" -type f -exec ls -1t {} + 2>/dev/null | tail -n +4); do
                rm -f "$f" 2>/dev/null || true
            done
        fi
        CACHE_KB=$(du -sk "$CACHE_DIR" 2>/dev/null | awk '{print $1}')
        if [ "${CACHE_KB:-0}" -gt 24576 ]; then
            rm -rf "$CACHE_DIR"/* 2>/dev/null || true
        fi
    fi
    exit 0
elif [ "$1" = clean-cache-full ]; then
    if [ -d "$CACHE_DIR" ]; then
        rm -rf "$CACHE_DIR"/* 2>/dev/null || true
    fi
    exit 0
elif [ "$1" = volume ]; then
    vol="${2:-50}"
    set_volume() {
        "$1" set Master "${vol}%" || \
        "$1" set 'Master Playback Volume' "${vol}%" || \
        "$1" sset Master "${vol}%"
    }
    if command -v amixer >/dev/null 2>&1 && set_volume amixer >/dev/null 2>&1; then
        exit 0
    fi
    # Mini 1: the bridge's minimal PATH omits the firmware mixer and its ALSA library.
    if [ -x /system/workdir/bin/amixer ]; then
        LD_LIBRARY_PATH=/system/vendor/quasar/libs set_volume /system/workdir/bin/amixer >/dev/null 2>&1 && exit 0
    fi
    echo "[control] Cannot set Master volume with amixer" >&2
    exit 1
elif [ "$1" = what-is-playing ]; then
    (request_exec_soloist ctl -w 127.0.0.1:9090 now 2>/dev/null) || echo "Nothing is playing"
    exit 0
fi
if [ "$1" = search ] || [ "$1" = search-remote ] || [ "$1" = enqueue ]; then
    exec 8>&-
    if [ -f "$BASE_DIR/scripts/search_and_play.sh" ]; then
        _sap="$BASE_DIR/scripts/search_and_play.sh"
    elif [ -f "$BASE_DIR/bin/search_and_play.sh" ]; then
        _sap="$BASE_DIR/bin/search_and_play.sh"
    else
        _sap="/data/opt/soloist/scripts/search_and_play.sh"
    fi
    if [ "$1" = enqueue ]; then
        exec sh "$_sap" --queue "$2" "$GENERATION"
    elif [ "$1" = search-remote ]; then
        exec sh "$_sap" --remote "$2" "$GENERATION"
    else
        exec sh "$_sap" "$2" "$GENERATION"
    fi
else
    if [ "$1" = like-current ] || [ "$1" = unlike-current ]; then
        exec 8>&-
        exec env SOLOIST_BASE_DIR="$BASE_DIR" SOLOIST_CONF_DIR="${YAM_CONF_DIR:-$BASE_DIR}" \
            SOLOIST_DATA_ROOT="${YAM_DATA_ROOT:-$BASE_DIR/data}" \
            sh "$BASE_DIR/scripts/spotify-library.sh" "$1" "$GENERATION" "${2:-}"
    fi
    # Keep the admission lock until dispatch so rapid local actions stay ordered.
    request_dispatch "$@"
    _rc=$?
    if [ "$_rc" = 0 ] && [ "$1" = activate ]; then
        printf 'spotify\n' > "$STATE_DIR/mode_state"
        printf 'spotify\n' > "$STATE_DIR/mode"
    fi
    exit "$_rc"
fi
