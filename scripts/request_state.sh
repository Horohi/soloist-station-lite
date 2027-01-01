# Shared by the controller and search worker; BASE_DIR must name this installation.
umask 077

# Resolve storage paths for YAM v2 ($YAM_VAR/$YAM_ETC) or Standalone (/data/opt/soloist)
yam_root_from_base() {
    case "${BASE_DIR:-}" in
        */pkgs/horohi/soloist/*/share/horohi.soloist)
            printf '%s\n' "${BASE_DIR%/pkgs/horohi/soloist/*/share/horohi.soloist}"
            ;;
        */share/horohi.soloist)
            printf '%s\n' "${BASE_DIR%/share/horohi.soloist}"
            ;;
    esac
}

YAM_DETECTED_ROOT="${YAM_ROOT:-$(yam_root_from_base)}"
if [ -n "${YAM_VAR:-}" ] || [ -n "${YAM_ETC:-}" ] || [ -n "${YAM_PKG:-}" ] || [ -n "$YAM_DETECTED_ROOT" ]; then
    [ -n "$YAM_DETECTED_ROOT" ] || YAM_DETECTED_ROOT="/data/yam"
    YAM_ROOT="$YAM_DETECTED_ROOT"
    _var_base="${YAM_VAR:-$YAM_ROOT/var}"
    _etc_base="${YAM_ETC:-$YAM_ROOT/etc}"
    if [ "$YAM_ROOT" != "/data/yam" ]; then
        [ "$_var_base" != "/data/yam/var" ] || _var_base="$YAM_ROOT/var"
        [ "$_etc_base" != "/data/yam/etc" ] || _etc_base="$YAM_ROOT/etc"
    fi
    YAM_DATA_ROOT="$_var_base/horohi.soloist"
    YAM_CONF_DIR="$_etc_base/horohi.soloist"
    STATE_DIR="${SOLOIST_STATE_DIR:-$YAM_DATA_ROOT/requests}"
else
    YAM_DATA_ROOT="$BASE_DIR/data"
    YAM_CONF_DIR="$BASE_DIR"
    STATE_DIR="${SOLOIST_STATE_DIR:-$BASE_DIR/data/requests}"
fi
mkdir -p "$STATE_DIR" || exit 1
exec 8>"$STATE_DIR/control.lock"
SELECTION_PENDING=0

request_cleanup() {
    if [ -n "${CLI_PID:-}" ]; then
        kill -TERM "$CLI_PID" 2>/dev/null || true
        sleep 0.2
        kill -KILL "$CLI_PID" 2>/dev/null || true
        wait "$CLI_PID" 2>/dev/null || true
        CLI_PID=
    fi
    [ "$SELECTION_PENDING" = 0 ] || rm -f "$STATE_DIR/selection.pending"
    rm -f "$STATE_DIR/cli.$$" "$STATE_DIR/now.$$" "$STATE_DIR/selection.$$" "$STATE_DIR/body.$$" "$STATE_DIR/headers.$$" "$STATE_DIR/tts.$$" "$STATE_DIR/led_fx.$$"
}

request_traps() {
    trap 'request_cleanup' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
}
request_traps

request_report() {
    printf '[control] action=%s stage=%s status=%s\n' "$1" "$2" "$3" >> "$STATE_DIR/control.log"
}

# Run bin/soloist directly or via bundled ld-linux-aarch64.so.1 when PT_INTERP differs (e.g. YAM v2 custom root)
request_exec_soloist() {
    _ld="$BASE_DIR/lib64/ld-linux-aarch64.so.1"
    if [ -x "$_ld" ] && ! LD_LIBRARY_PATH="$BASE_DIR/lib64" "$SOLOIST_BIN" --help >/dev/null 2>&1; then
        LD_LIBRARY_PATH="$BASE_DIR/lib64" exec "$_ld" --library-path "$BASE_DIR/lib64" --argv0 "$SOLOIST_BIN" "$SOLOIST_BIN" "$@"
    else
        LD_LIBRARY_PATH="$BASE_DIR/lib64" exec "$SOLOIST_BIN" "$@"
    fi
}

WS_PORT=$(sh "$BASE_DIR/scripts/soloist-port.sh" 2>/dev/null || echo 9090)

# The CLI cannot retain either lock after its worker exits.
request_cli() {
    (trap - EXIT; exec 8>&- 9>&-; request_exec_soloist ctl -w "127.0.0.1:$WS_PORT" "$@") > "$STATE_DIR/cli.$$" 2>/dev/null &
    CLI_PID=$!
    CLI_TICKS_LEFT=${CLI_TICKS_LEFT:-30}
    cli_timed_out=0
    while kill -0 "$CLI_PID" 2>/dev/null; do
        if [ "$CLI_TICKS_LEFT" -le 0 ]; then
            cli_timed_out=1
            kill -TERM "$CLI_PID" 2>/dev/null || true
            sleep 0.2
            kill -KILL "$CLI_PID" 2>/dev/null || true
            break
        fi
        sleep 0.1
        CLI_TICKS_LEFT=$((CLI_TICKS_LEFT - 1))
    done
    wait "$CLI_PID" 2>/dev/null
    cli_status=$?
    CLI_PID=
    [ "$cli_timed_out" = 0 ] || cli_status=124
    [ "$cli_status" != 0 ] || cat "$STATE_DIR/cli.$$"
    rm -f "$STATE_DIR/cli.$$"
    return "$cli_status"
}

request_current() {
    current_generation=$(cat "$STATE_DIR/generation" 2>/dev/null)
    [ "${current_generation:-0}" = "$GENERATION" ]
}

request_lock() {
    attempts=0
    while ! flock -n "$1"; do
        attempts=$((attempts + 1))
        [ "$attempts" -lt "$2" ] || return 1
        [ "$1" != 9 ] || request_current || return 1
        sleep 0.1
    done
}

request_begin() {
    request_lock 8 50 || return 1
    GENERATION=$(cat "$STATE_DIR/generation" 2>/dev/null)
    case "$GENERATION" in ''|*[!0-9]*) GENERATION=0;; esac
    GENERATION=$((GENERATION + 1))
    printf '%s\n' "$GENERATION" > "$STATE_DIR/generation" || { flock -u 8; return 1; }
    [ "${1:-}" = hold ] || flock -u 8
}

# Extract item.uri, position_ms, timestamp_ms, speed from `soloist ctl now --json`.
request_now_playback() {
    printf '%s\n' "$1" | LC_ALL=C awk '
        BEGIN { uri = ""; pos = ""; ts = ""; spd = "" }
        {
            s = $0
            if (match(s, /"item"[ \t]*:[ \t]*\{[^{}]*"uri"[ \t]*:[ \t]*"spotify:[A-Za-z0-9:]+"/)) {
                u = substr(s, RSTART, RLENGTH)
                sub(/^.*"uri"[ \t]*:[ \t]*"/, "", u)
                sub(/"$/, "", u)
                uri = u
            }
            if (match(s, /"position"[ \t]*:[ \t]*\{[^}]*"position_ms"[ \t]*:[ \t]*[0-9]+/)) {
                p = substr(s, RSTART, RLENGTH)
                sub(/^.*"position_ms"[ \t]*:[ \t]*/, "", p)
                pos = p
            } else if (match(s, /"position_ms"[ \t]*:[ \t]*[0-9]+/)) {
                p = substr(s, RSTART, RLENGTH)
                sub(/^.*:[ \t]*/, "", p)
                pos = p
            }
            if (match(s, /"timestamp_ms"[ \t]*:[ \t]*[0-9]+/)) {
                t = substr(s, RSTART, RLENGTH)
                sub(/^.*:[ \t]*/, "", t)
                ts = t
            }
            if (match(s, /"position"[ \t]*:[ \t]*\{[^}]*"speed"[ \t]*:[ \t]*[0-9]+/)) {
                sp = substr(s, RSTART, RLENGTH)
                sub(/^.*"speed"[ \t]*:[ \t]*/, "", sp)
                spd = sp
            }
        }
        END {
            if (uri != "") {
                printf "%s %s %s %s\n", uri, (pos != "" ? pos : "0"), (ts != "" ? ts : "0"), (spd != "" ? spd : "0")
            }
        }
    '
}

request_play_context() {
    if [ "$1" = 1 ]; then
        if [ "$2" = 1 ]; then
            request_dispatch play-first-remote "$3"
        else
            request_dispatch play-first "$3"
        fi
    elif [ "$2" = 1 ]; then
        shift 2
        request_dispatch play-remote "$@"
    else
        shift 2
        request_dispatch play "$@"
    fi
}

request_dispatch() {
    request_traps
    action=$1
    request_lock 8 50 || { request_report "$action" admission 1; return 1; }
    CLI_TICKS_LEFT=27 # One dispatch budget, reserving ALSA delay and TERM grace below the admission limit.
    if [ "$1" != shuffle ] && [ "$1" != repeat ] && ! request_current; then
        flock -u 8
        return 1
    fi
    if [ "$1" = auto-next ] || [ "$1" = auto-repeat ]; then
        observation=$(cat "$STATE_DIR/track" 2>/dev/null)
        observed_uri=$(printf '%s\n' "$observation" | head -n 1)
        if [ -z "$2" ] || [ "$observed_uri" != "$2" ] || [ -f "$STATE_DIR/selection.pending" ]; then
            flock -u 8
            return 0
        fi
        if [ -f "$STATE_DIR/selection" ] && [ "$observation" = "$(cat "$STATE_DIR/selection" 2>/dev/null)" ]; then
            flock -u 8
            return 0
        fi
        if [ "$1" = auto-repeat ]; then
            set -- seek 0
        else
            set -- next
        fi
    fi
    if [ "$1" = toggle ] || [ "$1" = toggle-remote ]; then
        _toggle_remote=0
        [ "$1" != toggle-remote ] || _toggle_remote=1
        request_cli now > "$STATE_DIR/now.$$"
        result=$?
        if [ "$result" != 0 ]; then
            rm -f "$STATE_DIR/now.$$"
            request_report "$action" now "$result"
            flock -u 8
            return "$result"
        fi
        if grep -q paused "$STATE_DIR/now.$$"; then
            if [ "$_toggle_remote" = 1 ]; then
                set -- play-remote
            else
                set -- play
            fi
        else
            set -- pause
        fi
        rm -f "$STATE_DIR/now.$$"
    fi
    if [ "$1" = activate ]; then
        request_cli activate >/dev/null
        result=$?
        [ "$result" = 0 ] || request_report "$action" dispatch "$result"
        flock -u 8
        return "$result"
    fi
    if [ "$1" = deactivate ]; then
        request_cli pause >/dev/null 2>&1 || true
        request_cli deactivate >/dev/null
        result=$?
        [ "$result" = 0 ] || request_report "$action" dispatch "$result"
        flock -u 8
        return "$result"
    fi
    if [ "$1" = prev ]; then
        _b_uri= _b_pos=0 _b_ts=0 _b_spd=0 _eff_pos=0
        _before=$(request_cli now --json 2>/dev/null || true)
        _parsed_b=$(request_now_playback "$_before")
        if [ -n "$_parsed_b" ]; then
            read -r _b_uri _b_pos _b_ts _b_spd <<EOF
$_parsed_b
EOF
        fi
        case "$_b_pos" in ''|*[!0-9]*) _b_pos=0;; esac
        case "$_b_ts" in ''|*[!0-9]*) _b_ts=0;; esac
        case "$_b_spd" in ''|*[!0-9]*) _b_spd=0;; esac
        _eff_pos=$_b_pos
        if [ "$_b_spd" -gt 0 ] && [ "$_b_ts" -gt 0 ]; then
            _now_s=$(date +%s 2>/dev/null || echo 0)
            case "$_now_s" in ''|*[!0-9]*) _now_s=0;; esac
            _now_ms=$((_now_s * 1000))
            if [ "$_now_ms" -gt "$_b_ts" ]; then
                _eff_pos=$((_eff_pos + _now_ms - _b_ts))
            fi
        fi
        request_cli prev >/dev/null
        result=$?
        if [ "$result" = 0 ] && [ -n "$_b_uri" ] && [ "$_eff_pos" -ge 1500 ]; then
            _polls=0
            while [ "$_polls" -lt 6 ]; do
                sleep 0.1
                request_current || break
                _after=$(request_cli now --json 2>/dev/null || true)
                _parsed_a=$(request_now_playback "$_after")
                _a_uri= _a_pos=0 _a_ts=0 _a_spd=0
                if [ -n "$_parsed_a" ]; then
                    read -r _a_uri _a_pos _a_ts _a_spd <<EOF
$_parsed_a
EOF
                fi
                case "$_a_pos" in ''|*[!0-9]*) _a_pos=0;; esac
                case "$_a_ts" in ''|*[!0-9]*) _a_ts=0;; esac
                if [ -n "$_a_uri" ]; then
                    if [ "$_a_uri" != "$_b_uri" ]; then
                        break
                    fi
                    if [ "$_a_pos" -lt 2500 ] && { [ "$_a_ts" != "$_b_ts" ] || [ "$_a_pos" -lt "$_b_pos" ]; }; then
                        request_cli prev >/dev/null 2>&1 || true
                        break
                    fi
                fi
                _polls=$((_polls + 1))
            done
        fi
        [ "$result" = 0 ] || request_report "$action" dispatch "$result"
        flock -u 8
        return "$result"
    fi
    _remote_play=0
    _start_first=0
    case "$1" in play-first|play-first-remote) _start_first=1 ;; esac
    case "$1" in play-remote|play-first-remote) _remote_play=1 ;; esac
    case "$1" in
        play-remote|play-first|play-first-remote) shift; set -- play "$@" ;;
    esac
    if [ "$1" = play ] && [ "$_remote_play" = 0 ]; then
        request_cli activate >/dev/null
        result=$?
        if [ "$result" != 0 ]; then
            request_report "$action" activate "$result"
            flock -u 8
            return "$result"
        fi
        sleep 0.3 # Allow Alice to release ALSA dmix, as in the bridge's previous play path.
    fi
    # Soloist's play URI uses the current shuffle setting when picking a track.
    if [ "$_start_first" = 1 ]; then
        request_cli shuffle off >/dev/null
        result=$?
        if [ "$result" = 0 ]; then
            result=1
            for _attempt in 1 2 3 4 5; do
                _playback=$(request_cli now --json) || break
                if printf '%s\n' "$_playback" |
                    LC_ALL=C awk -v shuffle_disabled=1 -f "$BASE_DIR/scripts/spotify-search.awk"; then
                    result=0
                    break
                fi
                [ "$_attempt" = 5 ] || sleep 0.1
            done
        fi
        if [ "$result" != 0 ]; then
            request_report "$action" shuffle "$result"
            flock -u 8
            return "$result"
        fi
    fi
    if [ "$1" = play ] && [ -n "${2:-}" ]; then
        selection_before=$(cat "$STATE_DIR/track" 2>/dev/null)
        if ! printf '%s\n' "$selection_before" > "$STATE_DIR/selection.$$" ||
           ! mv -f "$STATE_DIR/selection.$$" "$STATE_DIR/selection.pending"; then
            request_report "$action" selection 1
            flock -u 8
            return 1
        fi
        SELECTION_PENDING=1
    fi
    request_cli "$@" >/dev/null
    result=$?
    if [ "$SELECTION_PENDING" = 1 ]; then
        if [ "$result" = 0 ]; then
            if ! mv -f "$STATE_DIR/selection.pending" "$STATE_DIR/selection"; then
                # Retain pending on commit failure: automatic recovery must fail closed.
                request_report "$action" selection 1
                result=1
            fi
        else
            rm -f "$STATE_DIR/selection.pending"
        fi
        SELECTION_PENDING=0
    fi
    [ "$result" = 0 ] || request_report "$action" dispatch "$result"
    flock -u 8
    return "$result"
}
