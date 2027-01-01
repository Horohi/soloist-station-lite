#!/bin/sh
# Service lifecycle manager for YAM v2 (BusyBox init, soloist CLI, and yam service spec).

if [ -n "${YAM_PKG:-}" ] && [ -d "$YAM_PKG/share/horohi.soloist/bin" ]; then
    PKG_SHARE="$YAM_PKG/share/horohi.soloist"
else
    _init_parent="$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)"
    _init_real="$(readlink -f "$0" 2>/dev/null || true)"
    _init_real_parent=""
    [ -z "$_init_real" ] || _init_real_parent="$(cd "$(dirname "$_init_real")/.." 2>/dev/null && pwd)"
    if [ -d "$_init_parent/share/horohi.soloist/bin" ]; then
        PKG_SHARE="$_init_parent/share/horohi.soloist"
    elif [ -n "$_init_real_parent" ] && [ -d "$_init_real_parent/share/horohi.soloist/bin" ]; then
        PKG_SHARE="$_init_real_parent/share/horohi.soloist"
    elif [ -d "$_init_parent/bin" ] && [ -f "$_init_parent/scripts/soloist-service.sh" ]; then
        PKG_SHARE="$_init_parent"
    else
        PKG_SHARE="${YAM_ROOT:-/data/yam}/share/horohi.soloist"
    fi
fi

if [ -z "${YAM_ROOT:-}" ]; then
    case "$PKG_SHARE" in
        */pkgs/horohi/soloist/*/share/horohi.soloist) YAM_ROOT="${PKG_SHARE%/pkgs/horohi/soloist/*/share/horohi.soloist}" ;;
        */share/horohi.soloist) YAM_ROOT="${PKG_SHARE%/share/horohi.soloist}" ;;
        *) YAM_ROOT="/data/yam" ;;
    esac
fi

YAM_ETC="${YAM_ETC:-$YAM_ROOT/etc}"
YAM_VAR="${YAM_VAR:-$YAM_ROOT/var}"
if [ "$YAM_ROOT" != "/data/yam" ]; then
    [ "$YAM_ETC" != "/data/yam/etc" ] || YAM_ETC="$YAM_ROOT/etc"
    [ "$YAM_VAR" != "/data/yam/var" ] || YAM_VAR="$YAM_ROOT/var"
fi
YAM_RUN="${YAM_RUN:-/tmp/yam}"

DATA_ROOT="$YAM_VAR/horohi.soloist"
CONF_DIR="$YAM_ETC/horohi.soloist"
CACHE_DIR="$YAM_RUN/soloist_cache"
SOLOIST_LOG_FILE="${SOLOIST_LOG_FILE:-/tmp/soloist.log}"

pid_alive() {
    pidfile="$1"
    expected="$2"
    [ -f "$pidfile" ] || return 1
    pid=$(cat "$pidfile" 2>/dev/null || true)
    [ -n "$pid" ] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    comm=$(cat "/proc/$pid/comm" 2>/dev/null || true)
    [ "$comm" = "$expected" ] && return 0
    if [ "$expected" = "soloist" ] && [ "$comm" = "ld-linux-aarch6" ]; then
        case "$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)" in
            *soloist*) return 0 ;;
        esac
    fi
    return 1
}

run_detached() {
    if command -v setsid >/dev/null 2>&1; then
        exec setsid "$@" </dev/null
    else
        exec "$@" </dev/null
    fi
}

stop_daemons() {
    YAM_ROOT="$YAM_ROOT" YAM_VAR="$YAM_VAR" YAM_ETC="$YAM_ETC" YAM_RUN="$YAM_RUN" \
        sh "$PKG_SHARE/scripts/stop.sh" >/dev/null 2>&1 || true
}

read_configured_api_key() {
    _k=""
    if [ -r "$CONF_DIR/config.env" ]; then
        _k=$(LC_ALL=C awk -F= '/^[ \t]*API_KEY=/{
            v=$2; sub(/[ \t]*#.*/, "", v); gsub(/["'\'' \t\r]/, "", v); val=v
        } END { print val }' "$CONF_DIR/config.env" 2>/dev/null || true)
    fi
    _legacy_start="${SOLOIST_LEGACY_START_FILE:-/data/opt/soloist/start.sh}"
    if [ -z "$_k" ] && [ -r "$_legacy_start" ]; then
        _k=$(grep -o 'API_KEY="[^"]*"' "$_legacy_start" 2>/dev/null | head -n 1 | cut -d'"' -f2 || true)
    fi
    [ -n "$_k" ] && [ "$_k" != "dummy" ]
}

start_daemons() {
    mkdir -p "$CONF_DIR" "$DATA_ROOT/requests" "$DATA_ROOT/cache" "$CACHE_DIR/cache" "$CACHE_DIR/Storage"
    chmod 700 "$DATA_ROOT/requests" 2>/dev/null || true

    if ! read_configured_api_key; then
        stop_daemons
        echo "[yam-init] Установлено, требуется ключ Soloist. Запустите: soloist setup" >&2
        return 2
    fi

    if pid_alive "$DATA_ROOT/soloist.pid" soloist &&
       { [ ! -x "$PKG_SHARE/bin/soloist-bridge" ] || pid_alive "$DATA_ROOT/bridge.pid" soloist-bridge; }; then
        echo "[yam-init] Soloist and Bridge are already running."
        return 0
    fi

    stop_daemons
    rm -f /tmp/soloist.yield

    run_detached env \
        YAM_ROOT="$YAM_ROOT" \
        YAM_PKG="${YAM_PKG:-}" \
        YAM_ETC="$YAM_ETC" \
        YAM_VAR="$YAM_VAR" \
        YAM_RUN="$YAM_RUN" \
        YAM_PLATFORM="${YAM_PLATFORM:-}" \
        sh "$PKG_SHARE/scripts/soloist-service.sh" >"$SOLOIST_LOG_FILE" 2>&1 &
    echo $! > "$DATA_ROOT/soloist.pid"

    _s_wait=0
    _s_alive=0
    while [ "$_s_wait" -lt 10 ]; do
        sleep "${SOLOIST_START_SETTLE:-0.3}"
        if pid_alive "$DATA_ROOT/soloist.pid" soloist; then
            _s_alive=1
            break
        fi
        _sp_chk=$(cat "$DATA_ROOT/soloist.pid" 2>/dev/null || true)
        [ -n "$_sp_chk" ] && kill -0 "$_sp_chk" 2>/dev/null || break
        _s_wait=$((_s_wait + 1))
    done
    if [ "$_s_alive" != 1 ]; then
        echo "[yam-init] Soloist failed to start (check /tmp/soloist.log)." >&2
        stop_daemons
        return 1
    fi

    if [ -x "$PKG_SHARE/bin/soloist-bridge" ]; then
        run_detached env \
            YAM_ROOT="$YAM_ROOT" \
            YAM_PKG="${YAM_PKG:-}" \
            YAM_ETC="$YAM_ETC" \
            YAM_VAR="$YAM_VAR" \
            YAM_RUN="$YAM_RUN" \
            "$PKG_SHARE/bin/soloist-bridge" >/tmp/soloist-bridge.log 2>&1 &
        echo $! > "$DATA_ROOT/bridge.pid"
        _b_wait=0
        _b_alive=0
        while [ "$_b_wait" -lt 10 ]; do
            sleep "${SOLOIST_BRIDGE_SETTLE:-0.2}"
            if pid_alive "$DATA_ROOT/bridge.pid" soloist-bridge; then
                _b_alive=1
                break
            fi
            _bp_chk=$(cat "$DATA_ROOT/bridge.pid" 2>/dev/null || true)
            [ -n "$_bp_chk" ] && kill -0 "$_bp_chk" 2>/dev/null || break
            _b_wait=$((_b_wait + 1))
        done
        if [ "$_b_alive" != 1 ]; then
            echo "[yam-init] Soloist Bridge failed to start (check /tmp/soloist-bridge.log)." >&2
            stop_daemons
            return 1
        fi
    fi

    # Keep tmpfs cache bounded against BusyBox memory pressure
    run_detached sh -c '
        sleep 30
        network_next=0
        while true; do
            _sp=$(cat "$1/soloist.pid" 2>/dev/null || true)
            [ -n "$_sp" ] && kill -0 "$_sp" 2>/dev/null || break
            sleep 30
            network_now=$(date +%s 2>/dev/null || echo 0)
            if [ "$network_now" -ge "$network_next" ] && [ -f "$7/scripts/spotify-network.sh" ]; then
                network_next=$((network_now + 3600))
                SOLOIST_NET_BASE="$7" SOLOIST_NET_STATE="$1" SOLOIST_NET_CONF="$4/horohi.soloist/spotify-network.conf" \
                    sh "$7/scripts/spotify-network.sh" check >> /tmp/soloist-network.log 2>&1 &
            fi
            MEM_AVAIL=$(awk "/MemAvailable/{print int(\$2/1024)}" /proc/meminfo 2>/dev/null || echo 100)
            if [ "${MEM_AVAIL:-100}" -lt 55 ]; then
                YAM_ROOT="$2" YAM_VAR="$3" YAM_ETC="$4" YAM_RUN="$5" \
                    SOLOIST_CACHE_DIR="$6/cache" \
                    sh "$7/scripts/control.sh" clean-cache-full >/dev/null 2>&1 || true
                sync && echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
            elif [ "${MEM_AVAIL:-100}" -lt 80 ]; then
                YAM_ROOT="$2" YAM_VAR="$3" YAM_ETC="$4" YAM_RUN="$5" \
                    SOLOIST_CACHE_DIR="$6/cache" \
                    sh "$7/scripts/control.sh" clean-cache >/dev/null 2>&1 || true
            fi
        done
    ' soloist-ram-guard "$DATA_ROOT" "$YAM_ROOT" "$YAM_VAR" "$YAM_ETC" "$YAM_RUN" "$CACHE_DIR" "$PKG_SHARE" >/dev/null 2>&1 &
    echo $! > "$DATA_ROOT/ram_guard.pid"

    run_detached sh -c '
        _bin="$1/bin/soloist"
        _lib="$1/lib64"
        _ld="$_lib/ld-linux-aarch64.so.1"
        _port=$(sh "$1/scripts/soloist-port.sh" 2>/dev/null || echo 9090)
        for i in 1 2 3 4 5; do
            sleep 2
            _sp=$(cat "$2/soloist.pid" 2>/dev/null || true)
            [ -n "$_sp" ] && kill -0 "$_sp" 2>/dev/null || break
            if [ -x "$_ld" ] && ! LD_LIBRARY_PATH="$_lib" "$_bin" --help >/dev/null 2>&1; then
                LD_LIBRARY_PATH="$_lib" "$_ld" --library-path "$_lib" --argv0 "$_bin" "$_bin" ctl -w "127.0.0.1:$_port" activate >/dev/null 2>&1 && break
            else
                LD_LIBRARY_PATH="$_lib" "$_bin" ctl -w "127.0.0.1:$_port" activate >/dev/null 2>&1 && break
            fi
        done
    ' sh "$PKG_SHARE" "$DATA_ROOT" >/dev/null 2>&1 &
}

run_soloist_ctl() {
    _bin="$PKG_SHARE/bin/soloist"
    _lib="$PKG_SHARE/lib64"
    _ld="$_lib/ld-linux-aarch64.so.1"
    if [ -x "$_ld" ] && ! LD_LIBRARY_PATH="$_lib" "$_bin" --help >/dev/null 2>&1; then
        LD_LIBRARY_PATH="$_lib" "$_ld" --library-path "$_lib" --argv0 "$_bin" "$_bin" "$@"
    else
        LD_LIBRARY_PATH="$_lib" "$_bin" "$@"
    fi
}

sleep_interruptible() {
    sleep "$1" &
    _slp=$!
    wait "$_slp" 2>/dev/null || true
    _slp=""
}

add_secs() {
    case "$1$2" in
        *[!0-9]*) awk -v a="$1" -v b="$2" 'BEGIN { printf "%.3f\n", a + b }' ;;
        *) printf '%s\n' "$(($1 + $2))" ;;
    esac
}

lt_num() {
    case "$1$2" in
        *[!0-9]*) awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 < b + 0) }' ;;
        *) [ "$1" -lt "$2" ] ;;
    esac
}

current_year() {
    if [ -n "${SOLOIST_CLOCK_YEAR_CMD:-}" ]; then
        sh -c "$SOLOIST_CLOCK_YEAR_CMD" 2>/dev/null || echo 1970
    else
        date +%Y 2>/dev/null || echo 1970
    fi
}

wait_for_clock_sync() {
    _min_yr="${SOLOIST_CLOCK_MIN_YEAR:-2025}"
    _max_w="${SOLOIST_CLOCK_WAIT_MAX:-180}"
    _poll="${SOLOIST_CLOCK_POLL:-2}"
    _settle="${SOLOIST_CLOCK_SETTLE:-2}"
    _yr=$(current_year)
    case "$_yr" in ''|*[!0-9]*) _yr=1970 ;; esac
    lt_num "$_yr" "$_min_yr" || return 0
    echo "[yam-init] Ожидание синхронизации системного времени (год $_yr < $_min_yr)..." >&2
    _elapsed=0
    while lt_num "$_yr" "$_min_yr" && lt_num "$_elapsed" "$_max_w"; do
        sleep_interruptible "$_poll"
        _elapsed=$(add_secs "$_elapsed" "$_poll")
        _yr=$(current_year)
        case "$_yr" in ''|*[!0-9]*) _yr=1970 ;; esac
    done
    if ! lt_num "$_yr" "$_min_yr"; then
        echo "[yam-init] Системное время синхронизировано (год $_yr)." >&2
        [ "$_settle" = "0" ] || sleep_interruptible "$_settle"
        return 0
    fi
    echo "[yam-init] Таймаут ожидания синхронизации времени (${_max_w}s); запуск Soloist." >&2
    return 1
}

run_foreground() {
    _slp=""
    trap '[ -z "${_slp:-}" ] || kill "$_slp" 2>/dev/null || true; stop_daemons; exit 0' HUP INT TERM
    if ! read_configured_api_key; then
        stop_daemons
        echo "[yam-init] Установлено, требуется ключ Soloist. Запустите: soloist setup" >&2
        exit 0
    fi
    wait_for_clock_sync || true
    start_daemons || { stop_daemons; exit 1; }
    _bridge_expected=0
    [ ! -x "$PKG_SHARE/bin/soloist-bridge" ] || _bridge_expected=1
    _boot_login_done=0
    _login_retries=0
    _max_login_retries="${SOLOIST_LOGIN_RETRIES:-3}"
    _login_backoff="${SOLOIST_LOGIN_BACKOFF:-15}"
    _login_check_after="${SOLOIST_LOGIN_CHECK_AFTER:-8}"
    _login_window="${SOLOIST_LOGIN_WINDOW:-45}"
    _wd_sleep="${SOLOIST_WATCHDOG_SLEEP:-5}"
    _since_start=0
    while pid_alive "$DATA_ROOT/soloist.pid" soloist &&
          { [ "$_bridge_expected" != 1 ] || pid_alive "$DATA_ROOT/bridge.pid" soloist-bridge; }; do
        sleep_interruptible "$_wd_sleep"
        pid_alive "$DATA_ROOT/soloist.pid" soloist &&
            { [ "$_bridge_expected" != 1 ] || pid_alive "$DATA_ROOT/bridge.pid" soloist-bridge; } || break
        _since_start=$(add_secs "$_since_start" "$_wd_sleep")
        if [ "$_boot_login_done" != 1 ] && ! lt_num "$_since_start" "$_login_check_after"; then
            _ctl_out=$(run_soloist_ctl ctl -w "127.0.0.1:$(sh "$PKG_SHARE/scripts/soloist-port.sh" 2>/dev/null || echo 9090)" status 2>/dev/null || true)
            case "$_ctl_out" in
                *'logged in: yes'*)
                    _boot_login_done=1
                    ;;
                *'logged in: no'*)
                    if [ -f "$SOLOIST_LOG_FILE" ] && grep -qi 'login failed' "$SOLOIST_LOG_FILE" 2>/dev/null; then
                        if [ "$_login_retries" -lt "$_max_login_retries" ]; then
                            _login_retries=$((_login_retries + 1))
                            echo "[yam-init] Ошибка входа при старте (повтор $_login_retries/$_max_login_retries через ${_login_backoff}s)..." >&2
                            sleep_interruptible "$_login_backoff"
                            _cy=$(current_year)
                            case "$_cy" in ''|*[!0-9]*) _cy=1970 ;; esac
                            if lt_num "$_cy" "${SOLOIST_CLOCK_MIN_YEAR:-2025}"; then
                                wait_for_clock_sync || true
                            fi
                            if [ -f "$CONF_DIR/spotify-network.conf" ] &&
                               grep -qE '^SOLOIST_NETWORK_MODE="?auto"?$' "$CONF_DIR/spotify-network.conf" 2>/dev/null &&
                               [ -f "$PKG_SHARE/scripts/spotify-network.sh" ]; then
                                SOLOIST_NET_BASE="$PKG_SHARE" SOLOIST_NET_STATE="$DATA_ROOT" \
                                    SOLOIST_NET_CONF="$CONF_DIR/spotify-network.conf" \
                                    sh "$PKG_SHARE/scripts/spotify-network.sh" check >/dev/null 2>&1 || true
                            fi
                            stop_daemons
                            start_daemons || { stop_daemons; exit 1; }
                            _login_backoff=$(add_secs "$_login_backoff" "$_login_backoff")
                            _since_start=0
                        else
                            echo "[yam-init] Сессия не восстановилась после $_login_retries попыток; проверьте API_KEY и сеть." >&2
                            _boot_login_done=1
                        fi
                    elif ! lt_num "$_since_start" "$_login_window"; then
                        _boot_login_done=1
                    fi
                    ;;
                *)
                    if ! lt_num "$_since_start" "$_login_window"; then
                        _boot_login_done=1
                    fi
                    ;;
            esac
        fi
    done
    echo "[yam-init] Один из процессов Soloist завершился аварийно; остановка службы." >&2
    stop_daemons
    exit 1
}

case "${1:-start}" in
    start)
        start_daemons
        exit $?
        ;;
    run)
        run_foreground
        ;;
    stop)
        stop_daemons
        ;;
    restart)
        stop_daemons
        sleep "${SOLOIST_RESTART_DELAY:-1}"
        start_daemons
        exit $?
        ;;
    status)
        YAM_ROOT="$YAM_ROOT" YAM_VAR="$YAM_VAR" YAM_ETC="$YAM_ETC" YAM_RUN="$YAM_RUN" \
            exec sh "$PKG_SHARE/scripts/status.sh"
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status|run}" >&2
        exit 2
        ;;
esac
