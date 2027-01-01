#!/bin/sh
# ==============================================================================
# Spotify Soloist — Interactive TUI Installer & Configurator
# Pure POSIX/BusyBox sh (stty, dd, od, awk, sed, tr, printf, flock)
# ==============================================================================
set -u

export PATH="/data/opt/bin:/opt/bin:/bin:/usr/bin:/sbin:/usr/sbin:$PATH"
unset LD_LIBRARY_PATH LD_PRELOAD

# ------------------------------------------------------------------------------
# CLI Mode & Environment Setup
# ------------------------------------------------------------------------------
TUI_ACTION="setup"
EXPORT_PATH=""

show_help() {
    cat << 'EOF_HELP'
Использование: sh soloist-tui.sh [--setup | --install-export PATH]

Интерактивный TUI-мастер настройки Spotify Soloist (API Key, Web API, OAuth,
плейлист «Избранное», SNI-прокси, LED и режим голоса).

Управление:
  ↑ / ↓ или j / k   Перемещение по пунктам меню
  Enter / 1-9       Выбрать или открыть пункт
  Space             Быстро переключить параметр
  q / Esc           Назад или выход
EOF_HELP
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --setup)
            TUI_ACTION="setup"
            ;;
        --install-export)
            shift
            EXPORT_PATH="${1:-}"
            if [ -z "$EXPORT_PATH" ]; then
                printf 'Ошибка: укажите путь для --install-export.\n' >&2
                exit 2
            fi
            TUI_ACTION="install-export"
            ;;
        -h|--help)
            show_help
            exit 0
            ;;
        *)
            printf 'Неизвестный параметр: %s\n' "$1" >&2
            exit 2
            ;;
    esac
    shift
done

BASE_DIR="${SOLOIST_BASE_DIR:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}"
IS_YAM="${SOLOIST_IS_YAM:-0}"
if [ "$TUI_ACTION" = "install-export" ]; then
    IS_YAM=0
    INSTALL_MODE="standalone"
    PATH_INSTALL_DIR="/data/opt/soloist"
    CONF_DIR="${SOLOIST_CONF_DIR:-/data/opt/soloist}"
    DATA_ROOT="${SOLOIST_DATA_ROOT:-/data/opt/soloist/data}"
elif [ "$IS_YAM" = 1 ]; then
    INSTALL_MODE="yam"
    YAM_ROOT="${SOLOIST_YAM_ROOT:-${YAM_ROOT:-/data/yam}}"
    PATH_INSTALL_DIR="$BASE_DIR"
    CONF_DIR="${SOLOIST_CONF_DIR:-$YAM_ROOT/etc/horohi.soloist}"
    DATA_ROOT="${SOLOIST_DATA_ROOT:-$YAM_ROOT/var/horohi.soloist}"
else
    INSTALL_MODE="standalone"
    PATH_INSTALL_DIR="$BASE_DIR"
    CONF_DIR="${SOLOIST_CONF_DIR:-$BASE_DIR}"
    DATA_ROOT="${SOLOIST_DATA_ROOT:-$BASE_DIR/data}"
fi

SOLOIST_VERSION="v1.6.4"
if [ -f "$BASE_DIR/version" ]; then
    _ver_line=$(head -n 1 "$BASE_DIR/version" 2>/dev/null || true)
    [ -z "$_ver_line" ] || SOLOIST_VERSION="$_ver_line"
fi

CURL_BIN="$BASE_DIR/bin/curl"
[ -x "$CURL_BIN" ] || CURL_BIN="curl"
if [ ! -f /etc/ssl/certs/ca-certificates.crt ] && [ -f /system/vendor/quasar/ca-certificates.crt ]; then
    export CURL_CA_BUNDLE=/system/vendor/quasar/ca-certificates.crt
fi

REDIRECT_URI='http://127.0.0.1:8888/callback'

# ------------------------------------------------------------------------------
# Terminal Setup & Cleanup Traps
# ------------------------------------------------------------------------------
IS_TTY_IN=0
IS_TTY_OUT=0
[ -t 0 ] && IS_TTY_IN=1
[ -t 1 ] && IS_TTY_OUT=1

ESC=$(printf '\033')
if [ "$IS_TTY_OUT" = 1 ]; then
    RED="${ESC}[0;31m"
    BRED="${ESC}[1;31m"
    GREEN="${ESC}[0;32m"
    BGREEN="${ESC}[1;32m"
    YELLOW="${ESC}[1;33m"
    CYAN="${ESC}[0;36m"
    BCYAN="${ESC}[1;36m"
    BOLD="${ESC}[1m"
    DIM="${ESC}[2m"
    REV="${ESC}[7m"
    NC="${ESC}[0m"
else
    RED='' BRED='' GREEN='' BGREEN='' YELLOW='' CYAN='' BCYAN='' BOLD='' DIM='' REV='' NC=''
fi

ORIG_STTY=""
if [ "$IS_TTY_IN" = 1 ]; then
    ORIG_STTY=$(stty -g 2>/dev/null || true)
fi

TMP_DIR=""

cursor_hide() {
    if [ "$IS_TTY_OUT" = 1 ]; then
        printf '%s[?25l' "$ESC"
    fi
}

cursor_show() {
    if [ "$IS_TTY_OUT" = 1 ]; then
        printf '%s[?25h' "$ESC"
    fi
}

tty_raw() {
    if [ "$IS_TTY_IN" = 1 ]; then
        stty -echo -icanon min 1 time 0 2>/dev/null || true
    fi
}

tty_cooked() {
    if [ "$IS_TTY_IN" = 1 ] && [ -n "$ORIG_STTY" ]; then
        stty "$ORIG_STTY" 2>/dev/null || stty sane 2>/dev/null || true
    fi
}

cleanup_tty() {
    tty_cooked
    cursor_show
    [ -z "$TMP_DIR" ] || rm -rf "$TMP_DIR" 2>/dev/null || true
    if [ "$IS_TTY_OUT" = 1 ]; then
        printf '%s[0m\n' "$ESC"
    fi
}

trap 'cleanup_tty' EXIT
trap 'cleanup_tty; exit 129' HUP
trap 'cleanup_tty; exit 130' INT
trap 'cleanup_tty; exit 143' TERM

# ------------------------------------------------------------------------------
# Helpers & State Initialization
# ------------------------------------------------------------------------------
trim_ws() {
    printf '%s\n' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

utf8_len() {
    printf '%s' "$1" | LC_ALL=C tr -dc '\000-\177\300-\377' | wc -c | tr -d ' \t\n\r'
}

pad_label() {
    _text="$1"
    _width="$2"
    _char_len=$(utf8_len "$_text")
    _pad=$((_width - _char_len))
    printf '%s' "$_text"
    while [ "$_pad" -gt 0 ]; do
        printf ' '
        _pad=$((_pad - 1))
    done
}

mask_secret() {
    _val="${1:-}"
    if [ -z "$_val" ]; then
        printf 'не задан'
        return 0
    fi
    _len=${#_val}
    if [ "$_len" -le 6 ]; then
        printf '••••••'
    else
        _head=$(printf '%s' "$_val" | cut -c1-8)
        printf '%s••••••' "$_head"
    fi
}

sq_escape() {
    printf '%s' "$1" | sed "s/'/'\\\\''/g"
}

valid_api_token() {
    case "${1:-}" in
        ''|*[!A-Za-z0-9_-]*) return 1 ;;
    esac
    return 0
}

valid_device_name() {
    case "${1:-}" in
        ''|*[\"\$\`\\]*) return 1 ;;
    esac
    return 0
}

valid_profile_id() {
    case "${1:-}" in
        ''|*[!A-Za-z0-9._-]*) return 1 ;;
    esac
    [ "${#1}" -le 100 ]
}

valid_ip() {
    printf '%s\n' "$1" | awk -F. 'NF != 4 { exit 1 } {for (i=1; i<=4; i++) if ($i !~ /^[0-9]+$/ || $i > 255) exit 1}'
}

valid_api_proxy() {
    case "${1:-}" in
        ''|*[[:space:]\'\"\`\$\\\;\|\&\<\>]*) return 1 ;;
        socks5h://*|socks5://*|socks4a://*|socks4://*|http://*|https://*)
            _vp_rest=${1#*://}
            [ -n "$_vp_rest" ] && [ "${_vp_rest#/}" = "$_vp_rest" ]
            ;;
        *) return 1 ;;
    esac
}

mask_proxy_url() {
    case "${1:-}" in
        '') printf 'не задан' ;;
        *://*:*@*|*://*@*) printf '%s://***@%s' "${1%%://*}" "${1#*@}" ;;
        *) printf '%s' "$1" ;;
    esac
}

normalize_favorites_uri() {
    _raw=$(trim_ws "$1")
    case "$_raw" in
        spotify:user:*:collection)
            _user=${_raw#spotify:user:}
            _user=${_user%:collection}
            case "$_user" in
                ''|*[!A-Za-z0-9._-]*) return 1 ;;
            esac
            [ "${#_raw}" -le 127 ] || return 1
            printf '%s\n' "$_raw"
            return 0
            ;;
        spotify:playlist:*)
            _pid="${_raw#spotify:playlist:}"
            _pid="${_pid%%\?*}"
            ;;
        *open.spotify.com/playlist/*)
            _pid="${_raw#*open.spotify.com/playlist/}"
            _pid="${_pid%%\?*}"
            _pid="${_pid%%/*}"
            ;;
        *) return 1 ;;
    esac
    case "$_pid" in
        ''|*[!A-Za-z0-9]*) return 1 ;;
    esac
    [ "${#_pid}" -eq 22 ] || return 1
    printf 'spotify:playlist:%s\n' "$_pid"
}

gen_oauth_state() {
    _st=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n\r\t' || true)
    case "$_st" in
        ''|*[!0-9a-f]*)
            _t=$(date +%s 2>/dev/null || echo 1796000000)
            _st=$(printf '%08x%08x%08x%08x' "$_t" "$$" "$((_t ^ 13579))" "$((_t + $$ * 31))")
            ;;
    esac
    printf '%s\n' "$_st"
}

detect_station_model() {
    _compat="${SOLOIST_DT_COMPAT:-}"
    if [ -z "$_compat" ] && [ -f /proc/device-tree/compatible ]; then
        _compat=$(tr '\0' ' ' < /proc/device-tree/compatible 2>/dev/null || true)
    fi
    case "${YAM_PLATFORM:-}$_compat" in
        *yandexmicro*|*station-micro*|*micro*) printf 'Yandex Station Lite\n' ;;
        *yandexplum*|*plum*) printf 'Yandex Station Lite 2\n' ;;
        *yandexmini_2*|*station-mini2*) printf 'Yandex Station Mini 2\n' ;;
        *bergamot*|*station-mini3*) printf 'Yandex Station Mini 3\n' ;;
        *pickle*) printf 'Yandex Station Mini 3 Pro\n' ;;
        *yandexmini*|*station-mini*) printf 'Yandex Station Mini\n' ;;
        *yandexmidi*|*cucumber*|*amlogic,a5*|*amlogic,\ a5*) printf 'Yandex Station Midi\n' ;;
        *yandexstation_2*|*station-midi*|*midi*) printf 'Yandex Station 2\n' ;;
        *orion*) printf 'Yandex Station Max\n' ;;
        *) printf 'Yandex Station\n' ;;
    esac
}

read_conf_kv() {
    _file="$1"
    _key="$2"
    [ -r "$_file" ] || return 0
    LC_ALL=C awk -v key="$_key" '
        $0 ~ "^[ \t]*(export[ \t]+)?" key "=" {
            v = substr($0, index($0, "=") + 1)
            sub(/[ \t]*#.*$/, "", v)
            gsub(/^[ \t]+|[ \t\r]+$/, "", v)
            if ((v ~ /^".*"$/ || v ~ /^\047.*\047$/) && length(v) >= 2)
                v = substr(v, 2, length(v) - 2)
            val = v
        }
        END { if (val != "") print val }
    ' "$_file" 2>/dev/null || true
}

read_oauth_kv() {
    [ -r "$DATA_ROOT/spotify_oauth.conf" ] || return 0
    sed -n "s/^$1=//p" "$DATA_ROOT/spotify_oauth.conf" 2>/dev/null | head -n 1 || true
}

DETECTED_MODEL=$(detect_station_model)
DETECTED_ARCH=$(uname -m 2>/dev/null || echo aarch64)

API_KEY=""
DEVICE_NAME=""
CLIENT_ID=""
CLIENT_SECRET=""
SPOTIFY_MARKET=""
SPOTIFY_API_PROXY=""
CLEARED_WEB_API=0

OAUTH_CONNECTED=0
OAUTH_ACTION="keep"
OAUTH_STATE=""
OAUTH_PROFILE_ID=""
OAUTH_SCOPE="user-library-modify user-library-read user-read-currently-playing"
OAUTH_ISSUED_AT=""
OAUTH_EXPIRES_AT=""
OAUTH_ACCESS=""
OAUTH_REFRESH=""

FAVORITES_URI=""
FAVORITES_CHANGED=0
NETWORK_MODE="auto"
NETWORK_PROBE_MSG=""

LED_VISUALIZER="white"
LED_ANIMATIONS="on"
VOICE_MODE="spotify"

FLASH_MSG=""
FLASH_TYPE="info"
SHOULD_EXIT=0
USER_CANCELLED=0

load_existing_state() {
    if [ "$INSTALL_MODE" = "yam" ] && [ -f "$CONF_DIR/config.env" ]; then
        API_KEY=$(read_conf_kv "$CONF_DIR/config.env" API_KEY)
        DEVICE_NAME=$(read_conf_kv "$CONF_DIR/config.env" DEVICE_NAME)
    elif [ -f "$CONF_DIR/start.sh" ]; then
        API_KEY=$(grep -o 'API_KEY="[^"]*"' "$CONF_DIR/start.sh" 2>/dev/null | head -n 1 | cut -d'"' -f2 || true)
        DEVICE_NAME=$(grep -o -- '-n "[^"]*"' "$CONF_DIR/start.sh" 2>/dev/null | head -n 1 | cut -d'"' -f2 || true)
    fi
    [ "$API_KEY" != "dummy" ] || API_KEY=""
    [ -n "$DEVICE_NAME" ] || DEVICE_NAME="$DETECTED_MODEL"

    _api_conf="$CONF_DIR/spotify_api.conf"
    if [ -f "$_api_conf" ]; then
        CLIENT_ID=$(read_conf_kv "$_api_conf" SPOTIFY_CLIENT_ID)
        CLIENT_SECRET=$(read_conf_kv "$_api_conf" SPOTIFY_CLIENT_SECRET)
        _m=$(read_conf_kv "$_api_conf" SPOTIFY_MARKET)
        case "$_m" in [A-Za-z][A-Za-z]) SPOTIFY_MARKET=$(printf '%s' "$_m" | tr '[:lower:]' '[:upper:]') ;; esac
        _px=$(read_conf_kv "$_api_conf" SPOTIFY_API_PROXY)
        valid_api_proxy "$_px" && SPOTIFY_API_PROXY="$_px" || true

        _lv=$(read_conf_kv "$_api_conf" LED_VISUALIZER | tr '[:upper:]' '[:lower:]')
        case "$_lv" in
            white|rainbow|cyan|green|off) LED_VISUALIZER="$_lv" ;;
        esac

        _la=$(read_conf_kv "$_api_conf" LED_ANIMATIONS | tr '[:upper:]' '[:lower:]')
        [ -n "$_la" ] || _la=$(read_conf_kv "$_api_conf" LED_FX | tr '[:upper:]' '[:lower:]')
        case "$_la" in
            off|0) LED_ANIMATIONS="off" ;;
            on|1)  LED_ANIMATIONS="on" ;;
        esac

        _vm=$(read_conf_kv "$_api_conf" VOICE_MODE | tr '[:upper:]' '[:lower:]')
        case "$_vm" in
            yandex|alice|off|passive) VOICE_MODE="yandex" ;;
            remote|pult|control)      VOICE_MODE="remote" ;;
            spotify|local|speaker)    VOICE_MODE="spotify" ;;
        esac
    fi

    if [ -f "$DATA_ROOT/requests/mode_state" ]; then
        _ms=$(LC_ALL=C tr -cd 'A-Za-z' < "$DATA_ROOT/requests/mode_state" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)
        case "$_ms" in
            yandex|alice|off|passive) VOICE_MODE="yandex" ;;
            remote|pult|control)      VOICE_MODE="remote" ;;
            spotify|local|speaker)    VOICE_MODE="spotify" ;;
        esac
    fi

    if [ -f "$DATA_ROOT/requests/led_state" ]; then
        _ls=$(LC_ALL=C tr -cd 'A-Za-z' < "$DATA_ROOT/requests/led_state" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)
        if [ "$_ls" = "off" ]; then
            LED_VISUALIZER="off"
        elif [ "$_ls" = "on" ] && [ "$LED_VISUALIZER" = "off" ]; then
            LED_VISUALIZER="white"
        fi
    fi

    if [ -f "$DATA_ROOT/requests/led_fx_state" ]; then
        _lfs=$(LC_ALL=C tr -cd 'A-Za-z' < "$DATA_ROOT/requests/led_fx_state" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)
        case "$_lfs" in
            off) LED_ANIMATIONS="off" ;;
            on)  LED_ANIMATIONS="on" ;;
        esac
    fi

    if [ -s "$DATA_ROOT/spotify_oauth.conf" ]; then
        OAUTH_CONNECTED=1
        OAUTH_ACTION="keep"
        OAUTH_PROFILE_ID=$(read_oauth_kv profile_id)
        _sc=$(read_oauth_kv scope)
        [ -z "$_sc" ] || OAUTH_SCOPE="$_sc"
        OAUTH_ISSUED_AT=$(read_oauth_kv authorized_at)
        OAUTH_EXPIRES_AT=$(read_oauth_kv expires_at)
        OAUTH_ACCESS=$(read_oauth_kv access_token)
        OAUTH_REFRESH=$(read_oauth_kv refresh_token)
    fi

    if [ -f "$DATA_ROOT/favorites.uri" ]; then
        FAVORITES_URI=$(trim_ws "$(cat "$DATA_ROOT/favorites.uri" 2>/dev/null || true)")
    fi

    if [ -f "$CONF_DIR/spotify-network.conf" ]; then
        _nm=$(read_conf_kv "$CONF_DIR/spotify-network.conf" SOLOIST_NETWORK_MODE | tr '[:upper:]' '[:lower:]')
        case "$_nm" in
            off)  NETWORK_MODE="off" ;;
            auto) NETWORK_MODE="auto" ;;
        esac
    else
        _hosts_file="${SOLOIST_HOSTS_FILE:-/etc/hosts}"
        if grep -q '5\.175\.161\.40' "$_hosts_file" 2>/dev/null || grep -Fxq '# BEGIN SOLOIST SPOTIFY PROXY' "$_hosts_file" 2>/dev/null; then
            NETWORK_MODE="auto"
        else
            NETWORK_MODE="auto"
        fi
    fi
}

load_existing_state

set_flash() {
    FLASH_TYPE="$1"
    FLASH_MSG="$2"
}

clear_flash() {
    FLASH_MSG=""
    FLASH_TYPE="info"
}

# ------------------------------------------------------------------------------
# Drawing Primitives & Keyboard Engine
# ------------------------------------------------------------------------------
clear_screen() {
    if [ "$IS_TTY_OUT" = 1 ]; then
        cursor_hide
        printf '%s[2J%s[H' "$ESC" "$ESC"
    else
        printf '\n========================================================================\n'
    fi
}

draw_header() {
    _sub="${1:-Главное меню}"
    if [ "$INSTALL_MODE" = "yam" ]; then
        _mode_lbl="YAM v2 ($CONF_DIR)"
    else
        _mode_lbl="Standalone ($PATH_INSTALL_DIR)"
    fi
    printf '%s╭─ Spotify Soloist ────────────────────────────────────────────────────%s\n' "$BGREEN" "$NC"
    printf '%s│%s %sУстановщик и настройка • %s (%s)%s  %s│%s  %s%s%s\n' \
        "$BGREEN" "$NC" "$BOLD" "$DETECTED_MODEL" "$DETECTED_ARCH" "$NC" "$DIM" "$NC" "$CYAN" "$_sub" "$NC"
    printf '%s│%s %sРежим: %s • %s%s\n' \
        "$BGREEN" "$NC" "$DIM" "$_mode_lbl" "$SOLOIST_VERSION" "$NC"
    printf '%s╰──────────────────────────────────────────────────────────────────────%s\n' "$BGREEN" "$NC"

    if [ -n "$FLASH_MSG" ]; then
        case "$FLASH_TYPE" in
            ok)   printf '  %s✓ %s%s\n' "$BGREEN" "$FLASH_MSG" "$NC" ;;
            warn) printf '  %s! %s%s\n' "$YELLOW" "$FLASH_MSG" "$NC" ;;
            err)  printf '  %s✕ %s%s\n' "$BRED" "$FLASH_MSG" "$NC" ;;
            *)    printf '  %s• %s%s\n' "$CYAN" "$FLASH_MSG" "$NC" ;;
        esac
        clear_flash
    else
        printf '\n'
    fi
}

draw_item() {
    _num="$1"
    _cur="$2"
    _label="$3"
    _badge="${4:-}"
    _padded=$(pad_label "$_label" 38)

    if [ "$_num" = "$_cur" ]; then
        printf ' %s▸%s %s %s. %s %s  %s\n' "$BCYAN" "$NC" "$REV" "$_num" "$_padded" "$NC" "$_badge"
    else
        printf '    %s%s.%s %s   %s\n' "$DIM" "$_num" "$NC" "$_padded" "$_badge"
    fi
}

draw_footer_hint() {
    _hint="${1:-}"
    printf '\n%s────────────────────────────────────────────────────────────────────────%s\n' "$DIM" "$NC"
    if [ -n "$_hint" ]; then
        printf '  %sℹ%s %s\n' "$CYAN" "$NC" "$_hint"
    fi
    if [ "$IS_TTY_IN" = 1 ]; then
        printf '  %s[↑/↓] выбор  [Enter / 1-9] открыть  [Space] перекл.  [q/Esc] назад%s\n' "$DIM" "$NC"
    else
        printf '  %sВведите номер пункта (или s=перекл., q=назад):%s\n' "$DIM" "$NC"
    fi
}

read_byte_hex() {
    dd bs=1 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n\r\t'
}

read_key() {
    if [ "$IS_TTY_IN" != 1 ]; then
        printf 'Выбор: ' >&2
        _line=""
        if ! IFS= read -r _line; then
            printf 'QUIT\n'
            return 0
        fi
        _line=$(trim_ws "$_line")
        case "$_line" in
            '') printf 'ENTER\n' ;;
            [sS]|space) printf 'SPACE\n' ;;
            [cC]) printf 'KEY_C\n' ;;
            [uU]|k|K|up) printf 'UP\n' ;;
            [dD]|j|J|down) printf 'DOWN\n' ;;
            [qQ]|quit|exit|back|b|B|0) printf 'QUIT\n' ;;
            [1-9]) printf 'NUM:%s\n' "$_line" ;;
            *) printf 'OTHER\n' ;;
        esac
        return 0
    fi

    tty_raw
    _b1=$(read_byte_hex)
    case "$_b1" in
        '') printf 'QUIT\n' ;;
        03|04) printf 'QUIT\n' ;;
        0a|0d) printf 'ENTER\n' ;;
        20) printf 'SPACE\n' ;;
        63|43) printf 'KEY_C\n' ;;
        6a|4a) printf 'DOWN\n' ;;
        6b|4b) printf 'UP\n' ;;
        71|51) printf 'QUIT\n' ;;
        31) printf 'NUM:1\n' ;;
        32) printf 'NUM:2\n' ;;
        33) printf 'NUM:3\n' ;;
        34) printf 'NUM:4\n' ;;
        35) printf 'NUM:5\n' ;;
        36) printf 'NUM:6\n' ;;
        37) printf 'NUM:7\n' ;;
        38) printf 'NUM:8\n' ;;
        39) printf 'NUM:9\n' ;;
        1b)
            stty -echo -icanon min 0 time 1 2>/dev/null || true
            _b2=$(read_byte_hex)
            if [ -z "$_b2" ]; then
                tty_raw
                printf 'ESC\n'
                return 0
            fi
            if [ "$_b2" = "5b" ] || [ "$_b2" = "4f" ]; then
                _b3=$(read_byte_hex)
                tty_raw
                case "$_b3" in
                    41) printf 'UP\n' ;;
                    42) printf 'DOWN\n' ;;
                    43) printf 'RIGHT\n' ;;
                    44) printf 'LEFT\n' ;;
                    *) printf 'OTHER\n' ;;
                esac
            else
                tty_raw
                printf 'ESC\n'
            fi
            ;;
        *) printf 'OTHER\n' ;;
    esac
}

nav_step() {
    _cur="$1"
    _max="$2"
    _key="$3"
    NAV_IDX="$_cur"
    NAV_ACTION="NONE"

    case "$_key" in
        UP)
            NAV_IDX=$((_cur - 1))
            [ "$NAV_IDX" -ge 1 ] || NAV_IDX="$_max"
            NAV_ACTION="MOVE"
            ;;
        DOWN)
            NAV_IDX=$((_cur + 1))
            [ "$NAV_IDX" -le "$_max" ] || NAV_IDX=1
            NAV_ACTION="MOVE"
            ;;
        ENTER|RIGHT)
            NAV_ACTION="SELECT"
            ;;
        SPACE)
            NAV_ACTION="SPACE"
            ;;
        QUIT|ESC|LEFT)
            NAV_ACTION="BACK"
            ;;
        NUM:*)
            _n="${_key#NUM:}"
            if [ "$_n" -ge 1 ] && [ "$_n" -le "$_max" ]; then
                NAV_IDX="$_n"
                NAV_ACTION="SELECT"
            fi
            ;;
    esac
}

prompt_line() {
    tty_cooked
    cursor_show
    printf '%s' "$1" >&2
    PROMPT_VAL=""
    if ! IFS= read -r PROMPT_VAL; then
        return 1
    fi
    PROMPT_VAL=$(trim_ws "$PROMPT_VAL")
    return 0
}

pause_any_key() {
    _msg="${1:-Нажмите Enter (или любую клавишу) для продолжения...}"
    printf '\n  %s%s%s' "$DIM" "$_msg" "$NC"
    if [ "$IS_TTY_IN" = 1 ]; then
        _dummy_k=$(read_key)
    else
        IFS= read -r _dummy_line || true
    fi
}

# ------------------------------------------------------------------------------
# Interactive Field Editors
# ------------------------------------------------------------------------------
edit_api_key_flow() {
    tty_cooked
    printf '\n%sSoloist API Key (Spotify Connect)%s\n' "$BOLD" "$NC"
    printf '  Получить можно за 30 секунд (нужен Spotify Premium):\n'
    printf '  %shttps://developer.spotify.com/dashboard/soloist%s\n\n' "$CYAN" "$NC"

    if [ -n "$API_KEY" ]; then
        printf '  Текущий ключ: %s%s%s\n' "$GREEN" "$(mask_secret "$API_KEY")" "$NC"
        _api_prompt="  API Key [Enter — оставить текущий]: "
    else
        _api_prompt="  API Key (spak_...) [Enter — пропустить]: "
    fi

    while :; do
        if ! prompt_line "$_api_prompt"; then
            return 1
        fi
        if [ -z "$PROMPT_VAL" ]; then
            if [ -z "$API_KEY" ]; then
                set_flash warn "API Key не задан — укажите его перед сохранением"
            fi
            return 0
        fi
        if valid_api_token "$PROMPT_VAL" && [ "$PROMPT_VAL" != "dummy" ]; then
            API_KEY="$PROMPT_VAL"
            set_flash ok "Soloist API Key сохранён"
            return 0
        fi
        printf '  %sОшибка: допустимы только латиница, цифры, _ и -.%s\n' "$BRED" "$NC"
    done
}

edit_device_name_flow() {
    tty_cooked
    printf '\n%sИмя колонки в приложении Spotify%s\n' "$BOLD" "$NC"
    printf '  Текущее имя: %s%s%s\n\n' "$CYAN" "$DEVICE_NAME" "$NC"

    while :; do
        if ! prompt_line "  Имя устройства [$DEVICE_NAME]: "; then
            return 1
        fi
        if [ -z "$PROMPT_VAL" ]; then
            return 0
        fi
        if valid_device_name "$PROMPT_VAL"; then
            DEVICE_NAME="$PROMPT_VAL"
            set_flash ok "Имя колонки: $DEVICE_NAME"
            return 0
        fi
        printf '  %sОшибка: имя не должно содержать символы " $ ` или \\.%s\n' "$BRED" "$NC"
    done
}

edit_web_api_flow() {
    tty_cooked
    printf '\n%sSpotify Web API (Голосовой поиск Алисы и OAuth)%s\n' "$BOLD" "$NC"
    printf '  Чтобы Алиса искала треки, альбомы и артистов голосом, а также работали\n'
    printf '  голосовые лайки, нужны бесплатные ключи разработчика Spotify Web API:\n'
    printf '  1. Откройте: %shttps://developer.spotify.com/dashboard%s\n' "$CYAN" "$NC"
    printf '  2. Нажмите %sCreate app%s и добавьте Redirect URI: %s%s%s\n' \
        "$BOLD" "$NC" "$CYAN" "$REDIRECT_URI" "$NC"
    printf '     %s(в Developer Mode требуются Spotify Premium и до 5 пользователей приложения)%s\n' "$DIM" "$NC"
    printf '  3. В Settings скопируйте %sClient ID%s и %sClient Secret%s.\n\n' "$BOLD" "$NC" "$BOLD" "$NC"

    if [ -n "$CLIENT_ID" ]; then
        printf '  Текущий Client ID: %s%s%s\n' "$GREEN" "$(mask_secret "$CLIENT_ID")" "$NC"
        _cid_prompt="  Client ID [Enter — оставить, clear — очистить]: "
    else
        _cid_prompt="  Client ID [Enter — пропустить]: "
    fi

    while :; do
        if ! prompt_line "$_cid_prompt"; then
            return 1
        fi
        if [ -z "$PROMPT_VAL" ]; then
            return 0
        fi
        if [ "$PROMPT_VAL" = "clear" ] || [ "$PROMPT_VAL" = "-" ]; then
            CLIENT_ID=""
            CLIENT_SECRET=""
            CLEARED_WEB_API=1
            OAUTH_CONNECTED=0
            OAUTH_ACTION="clear"
            OAUTH_PROFILE_ID=""
            OAUTH_ACCESS=""
            OAUTH_REFRESH=""
            OAUTH_STATE=""
            set_flash warn "Ключи Web API очищены"
            return 0
        fi
        if ! valid_api_token "$PROMPT_VAL"; then
            printf '  %sОшибка: некорректный Client ID (допустимы A-Z, a-z, 0-9, _, -).%s\n' "$BRED" "$NC"
            continue
        fi
        _new_cid="$PROMPT_VAL"
        while :; do
            if ! prompt_line "  Client Secret [Enter — отмена]: "; then
                return 1
            fi
            if [ -z "$PROMPT_VAL" ] || [ "$PROMPT_VAL" = "cancel" ]; then
                return 0
            fi
            if valid_api_token "$PROMPT_VAL"; then
                if [ "$CLIENT_ID" != "$_new_cid" ] && [ "$OAUTH_CONNECTED" = 1 ]; then
                    OAUTH_CONNECTED=0
                    OAUTH_ACTION="clear"
                    OAUTH_PROFILE_ID=""
                    OAUTH_ACCESS=""
                    OAUTH_REFRESH=""
                fi
                CLIENT_ID="$_new_cid"
                CLIENT_SECRET="$PROMPT_VAL"
                CLEARED_WEB_API=0
                OAUTH_STATE=""
                set_flash ok "Ключи Spotify Web API сохранены"
                return 0
            fi
            printf '  %sОшибка: некорректный Client Secret.%s\n' "$BRED" "$NC"
        done
    done
}

cycle_market() {
    case "$SPOTIFY_MARKET" in
        '') SPOTIFY_MARKET="DE" ;;
        DE) SPOTIFY_MARKET="US" ;;
        US) SPOTIFY_MARKET="TR" ;;
        TR) SPOTIFY_MARKET="KZ" ;;
        KZ) SPOTIFY_MARKET="" ;;
        *)  SPOTIFY_MARKET="" ;;
    esac
}

edit_market_flow() {
    tty_cooked
    printf '\n%sРегион каталога SPOTIFY_MARKET%s\n' "$BOLD" "$NC"
    printf '  Страна аккаунта Spotify для поиска треков через Web API (например DE или US).\n'
    printf '  Сейчас: %s%s%s\n' "$CYAN" "${SPOTIFY_MARKET:-авто (без явного рынка)}" "$NC"
    if ! prompt_line "  Код страны (2 буквы), 'auto' для сброса или Enter: "; then
        return 1
    fi
    if [ -z "$PROMPT_VAL" ]; then
        return 0
    fi
    if [ "$PROMPT_VAL" = "auto" ] || [ "$PROMPT_VAL" = "clear" ] || [ "$PROMPT_VAL" = "-" ]; then
        SPOTIFY_MARKET=""
        set_flash ok "Регион каталога: авто"
        return 0
    fi
    _up=$(printf '%s' "$PROMPT_VAL" | tr '[:lower:]' '[:upper:]')
    case "$_up" in
        [A-Z][A-Z])
            SPOTIFY_MARKET="$_up"
            set_flash ok "SPOTIFY_MARKET=$SPOTIFY_MARKET"
            ;;
        *)
            set_flash err "Ожидается ровно 2 латинские буквы (например DE или US)"
            ;;
    esac
}

# ------------------------------------------------------------------------------
# Screen 2: Basic Settings
# ------------------------------------------------------------------------------
screen_basic() {
    _b_idx=1
    while :; do
        clear_screen
        draw_header "Основные настройки"
        printf '  %sОбязательные параметры запуска плеера%s\n\n' "$BOLD" "$NC"

        if [ -n "$API_KEY" ]; then
            _b1="[${GREEN}OK: $(mask_secret "$API_KEY")${NC}]"
        else
            _b1="[${BRED}требуется API Key${NC}]"
        fi
        _b2="[${CYAN}${DEVICE_NAME}${NC}]"

        draw_item 1 "$_b_idx" "Soloist API Key (Spotify Connect)" "$_b1"
        draw_item 2 "$_b_idx" "Имя колонки в приложении Spotify" "$_b2"
        draw_item 3 "$_b_idx" "Назад в главное меню" ""

        case "$_b_idx" in
            1) _hint="Ключ разработчика Soloist (spak_...). Нужен Spotify Premium." ;;
            2) _hint="Имя, под которым Яндекс Станция отображается в Spotify Connect." ;;
            3) _hint="Вернуться в главное меню." ;;
        esac
        draw_footer_hint "$_hint"

        _b_k=$(read_key)
        nav_step "$_b_idx" 3 "$_b_k"
        _b_idx="$NAV_IDX"

        case "$NAV_ACTION" in
            BACK) return 0 ;;
            SELECT)
                case "$_b_idx" in
                    1) edit_api_key_flow || return 0 ;;
                    2) edit_device_name_flow || return 0 ;;
                    3) return 0 ;;
                esac
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Screen 3B: Real Spotify OAuth Authorization & Token Exchange
# ------------------------------------------------------------------------------
ensure_tmp_dir() {
    if [ -z "$TMP_DIR" ]; then
        TMP_DIR="/tmp/soloist-tui.$$"
        (umask 077 && mkdir -p "$TMP_DIR" && chmod 700 "$TMP_DIR") || return 1
    fi
    return 0
}

json_string() {
    case "$1" in
        access_token) sed -n 's/.*"access_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$2" | head -n 1 ;;
        refresh_token) sed -n 's/.*"refresh_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$2" | head -n 1 ;;
        error) sed -n 's/.*"error"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$2" | head -n 1 ;;
        expires_in) grep -oE '"expires_in"[[:space:]]*:[[:space:]]*[0-9]+' "$2" | grep -oE '[0-9]+$' | head -n 1 ;;
        scope) sed -n 's/.*"scope"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$2" | head -n 1 ;;
    esac
}

find_working_sni_ip() {
    [ -f "$BASE_DIR/scripts/spotify-network.sh" ] || return 1
    _cands=$(sed -n 's/^CANDIDATES="\${SOLOIST_NET_CANDIDATES:-\([^}]*\)}"$/\1/p' "$BASE_DIR/scripts/spotify-network.sh" 2>/dev/null | head -n 1)
    [ -n "$_cands" ] || _cands="87.121.47.34 31.31.207.68"
    for _ip in $_cands; do
        if valid_ip "$_ip" && SOLOIST_NET_BASE="$BASE_DIR" sh "$BASE_DIR/scripts/spotify-network.sh" probe "$_ip" >/dev/null 2>&1; then
            printf '%s\n' "$_ip"
            return 0
        fi
    done
    return 1
}

perform_oauth_exchange() {
    _code="$1"
    ensure_tmp_dir || { set_flash err "Не удалось создать временный каталог в /tmp"; return 1; }
    _resp="$TMP_DIR/oauth-resp"
    _head="$TMP_DIR/oauth-head"

    _token_url="${SOLOIST_TUI_OAUTH_TOKEN_URL:-https://accounts.spotify.com/api/token}"
    _me_url="${SOLOIST_TUI_OAUTH_ME_URL:-https://api.spotify.com/v1/me}"

    _proxy_ip=""
    if [ -f "$BASE_DIR/scripts/spotify-network.sh" ]; then
        _proxy_ip=$(SOLOIST_NET_BASE="$BASE_DIR" SOLOIST_NET_STATE="$DATA_ROOT" \
            SOLOIST_NET_CONF="$CONF_DIR/spotify-network.conf" \
            sh "$BASE_DIR/scripts/spotify-network.sh" current 2>/dev/null || true)
    fi

    _curl_base='-sS --connect-timeout 5 --max-time 20'
    _resolve_opts=""
    if [ -n "$SPOTIFY_API_PROXY" ]; then
        _resolve_opts="--proxy $SPOTIFY_API_PROXY"
    elif [ -n "${https_proxy:-}${HTTPS_PROXY:-}" ]; then
        _resolve_opts=""
    elif valid_ip "${_proxy_ip:-}"; then
        _resolve_opts="--resolve api.spotify.com:443:$_proxy_ip --resolve accounts.spotify.com:443:$_proxy_ip"
    fi

    _http=$("$CURL_BIN" $_resolve_opts $_curl_base -D "$_head" -o "$_resp" -w '%{http_code}' \
        -u "$CLIENT_ID:$CLIENT_SECRET" \
        --data-urlencode 'grant_type=authorization_code' --data-urlencode "code=$_code" \
        --data-urlencode "redirect_uri=$REDIRECT_URI" \
        "$_token_url" 2>/dev/null) || _http=000

    # If direct access failed (blocked region) and no proxy active yet, try working SNI candidate
    if [ -z "$_resolve_opts" ] && [ -z "${https_proxy:-}${HTTPS_PROXY:-}" ] && \
       [ "$NETWORK_MODE" = "auto" ] && \
       [ -z "${SOLOIST_TUI_OAUTH_TOKEN_URL:-}" ] && \
       { [ "$_http" = "000" ] || [ "$_http" = "403" ]; }; then
        if _found_ip=$(find_working_sni_ip); then
            _resolve_opts="--resolve api.spotify.com:443:$_found_ip --resolve accounts.spotify.com:443:$_found_ip"
            _http=$("$CURL_BIN" $_resolve_opts $_curl_base -D "$_head" -o "$_resp" -w '%{http_code}' \
                -u "$CLIENT_ID:$CLIENT_SECRET" \
                --data-urlencode 'grant_type=authorization_code' --data-urlencode "code=$_code" \
                --data-urlencode "redirect_uri=$REDIRECT_URI" \
                "$_token_url" 2>/dev/null) || _http=000
        fi
    fi

    _access=$(json_string access_token "$_resp")
    _refresh=$(json_string refresh_token "$_resp")
    if [ "$_http" != "200" ] || [ -z "$_access" ] || [ -z "$_refresh" ]; then
        set_flash err "Ошибка OAuth (HTTP $_http). Проверьте Client ID/Secret, Redirect URI и доступ к Spotify."
        rm -f "$_resp" "$_head"
        return 1
    fi

    _seconds=$(json_string expires_in "$_resp")
    case "$_seconds" in ''|*[!0-9]*) _seconds=3600 ;; esac
    _now=$(date +%s 2>/dev/null || echo 1796000000)
    _scope=$(json_string scope "$_resp")
    [ -n "$_scope" ] || _scope='user-library-modify user-library-read user-read-currently-playing'

    _pid=""
    _me_http=$("$CURL_BIN" $_resolve_opts $_curl_base -D "$_head" -o "$_resp" -w '%{http_code}' \
        -H "Authorization: Bearer $_access" "$_me_url" 2>/dev/null) || _me_http=000
    if [ "$_me_http" -ge 200 ] 2>/dev/null && [ "$_me_http" -lt 300 ] 2>/dev/null && \
       [ -f "$BASE_DIR/scripts/spotify-search.awk" ]; then
        _pid=$(SOLOIST_PROFILE_ID=1 LC_ALL=C awk -f "$BASE_DIR/scripts/spotify-search.awk" "$_resp" 2>/dev/null || true)
        valid_profile_id "$_pid" || _pid=""
    fi

    rm -f "$_resp" "$_head"

    OAUTH_CONNECTED=1
    OAUTH_ACTION="save"
    OAUTH_ACCESS="$_access"
    OAUTH_REFRESH="$_refresh"
    OAUTH_EXPIRES_AT=$((_now + _seconds - 60))
    OAUTH_ISSUED_AT="$_now"
    OAUTH_SCOPE="$_scope"
    OAUTH_PROFILE_ID="$_pid"
    return 0
}

screen_oauth_wizard() {
    if [ -z "$CLIENT_ID" ] || [ -z "$CLIENT_SECRET" ]; then
        set_flash warn "Сначала задайте Spotify Client ID и Client Secret"
        return 0
    fi

    [ -n "$OAUTH_STATE" ] || OAUTH_STATE=$(gen_oauth_state)
    _redirect_enc='http%3A%2F%2F127.0.0.1%3A8888%2Fcallback'

    while :; do
        clear_screen
        draw_header "Spotify OAuth (Библиотека и лайки)"
        printf '  %sSpotify OAuth подключение%s\n' "$BOLD" "$NC"
        printf '  Позволяет ставить/убирать лайки голосом и запускать нативный раздел\n'
        printf '  «Любимые треки» без создания отдельного плейлиста.\n\n'

        if [ "$OAUTH_CONNECTED" = 1 ]; then
            if [ -n "$OAUTH_PROFILE_ID" ]; then
                printf '  Статус: %sПОДКЛЮЧЁН%s (профиль: %s@%s%s)\n\n' \
                    "$BGREEN" "$NC" "$CYAN" "$OAUTH_PROFILE_ID" "$NC"
            else
                printf '  Статус: %sПОДКЛЮЧЁН%s\n\n' "$BGREEN" "$NC"
            fi
        else
            printf '  Статус: %sне подключён%s\n\n' "$YELLOW" "$NC"
        fi

        _auth_url="https://accounts.spotify.com/authorize?client_id=${CLIENT_ID}&response_type=code&redirect_uri=${_redirect_enc}&scope=user-library-modify%20user-library-read%20user-read-currently-playing&state=${OAUTH_STATE}&show_dialog=true"

        printf '  1. В Spotify Developer Dashboard добавьте Redirect URI:\n'
        printf '     %s%s%s\n\n' "$CYAN" "$REDIRECT_URI" "$NC"
        printf '  2. Откройте эту ссылку в браузере и подтвердите доступ к библиотеке:\n\n'
        printf '     %s%s%s\n\n' "$CYAN" "$_auth_url" "$NC"
        printf '  3. После перенаправления на 127.0.0.1 скопируйте весь URL из адресной строки.\n'
        if [ "$OAUTH_CONNECTED" = 1 ]; then
            printf '     %s(введите off для отключения или Enter чтобы оставить)%s\n\n' "$DIM" "$NC"
        else
            printf '\n'
        fi

        if ! prompt_line "  Callback URL [Enter — пропустить]: "; then
            return 0
        fi

        case "$PROMPT_VAL" in
            '')
                return 0
                ;;
            new|refresh)
                OAUTH_STATE=$(gen_oauth_state)
                set_flash info "Ссылка авторизации обновлена"
                continue
                ;;
            off|disconnect|logout)
                OAUTH_CONNECTED=0
                OAUTH_ACTION="clear"
                OAUTH_PROFILE_ID=""
                OAUTH_ISSUED_AT=""
                OAUTH_EXPIRES_AT=""
                OAUTH_ACCESS=""
                OAUTH_REFRESH=""
                set_flash warn "Доступ к библиотеке Spotify отключён"
                return 0
                ;;
        esac

        case "$PROMPT_VAL" in
            *\?*) ;;
            *)
                set_flash err "В URL не найдена query string от Spotify"
                continue
                ;;
        esac
        _ret_state=$(printf '%s\n' "$PROMPT_VAL" | sed -n 's/.*[?&]state=\([^&#]*\).*/\1/p')
        if [ "$_ret_state" != "$OAUTH_STATE" ]; then
            set_flash err "Проверка state не прошла; OAuth отменён"
            continue
        fi
        _code=$(printf '%s\n' "$PROMPT_VAL" | sed -n 's/.*[?&]code=\([^&#]*\).*/\1/p')
        if [ -z "$_code" ]; then
            set_flash err "Spotify не вернул код авторизации; проверьте разрешение доступа"
            continue
        fi

        printf '\n  Обмен кода авторизации на токены...\n'
        if perform_oauth_exchange "$_code"; then
            clear_screen
            draw_header "Spotify OAuth"
            printf '  %s✓%s Проверка защитного кода state... OK\n' "$BGREEN" "$NC"
            printf '  %s✓%s Обмен кода авторизации на токены... OK\n' "$BGREEN" "$NC"
            if [ -n "$OAUTH_PROFILE_ID" ]; then
                printf '  %s✓%s Профиль Spotify: %s@%s%s\n' "$BGREEN" "$NC" "$CYAN" "$OAUTH_PROFILE_ID" "$NC"
            fi
            printf '  %s✓%s Будет сохранено в %s/spotify_oauth.conf при подтверждении установки\n' \
                "$BGREEN" "$NC" "$DATA_ROOT"
            pause_any_key
            if [ -n "$OAUTH_PROFILE_ID" ]; then
                set_flash ok "Spotify подключён (@$OAUTH_PROFILE_ID)"
            else
                set_flash ok "Spotify подключён"
            fi
            return 0
        fi
    done
}

# ------------------------------------------------------------------------------
# Screen 3: Web API & OAuth Submenu
# ------------------------------------------------------------------------------
screen_web_api_oauth() {
    _w_idx=1
    while :; do
        clear_screen
        draw_header "Голосовой поиск и OAuth"
        printf '  %sИнтеграция со Spotify Web API%s\n\n' "$BOLD" "$NC"

        if [ -n "$CLIENT_ID" ] && [ -n "$CLIENT_SECRET" ]; then
            _b1="[${GREEN}OK: $(mask_secret "$CLIENT_ID")${NC}]"
        else
            _b1="[${YELLOW}не заданы (только Connect)${NC}]"
        fi

        if [ -z "$CLIENT_ID" ] || [ -z "$CLIENT_SECRET" ]; then
            _b2="[${DIM}требуются ключи Web API${NC}]"
        elif [ "$OAUTH_CONNECTED" = 1 ]; then
            if [ -n "$OAUTH_PROFILE_ID" ]; then
                _b2="[${BGREEN}подключён (@${OAUTH_PROFILE_ID})${NC}]"
            else
                _b2="[${BGREEN}подключён${NC}]"
            fi
        else
            _b2="[${YELLOW}не подключён${NC}]"
        fi

        _b3="[${CYAN}${SPOTIFY_MARKET:-авто}${NC}]"

        draw_item 1 "$_w_idx" "Spotify Client ID и Secret" "$_b1"
        draw_item 2 "$_w_idx" "Подключить Spotify OAuth (лайки)" "$_b2"
        draw_item 3 "$_w_idx" "Регион каталога (SPOTIFY_MARKET)" "$_b3"
        draw_item 4 "$_w_idx" "Назад в главное меню" ""

        case "$_w_idx" in
            1) _hint="Ключи разработчика Spotify для голосового поиска треков и работы OAuth." ;;
            2) _hint="Авторизация аккаунта: голосовые лайки и нативный запуск «Любимых треков»." ;;
            3) _hint="[Space] Перебрать: авто / DE / US / TR / KZ. [Enter] Ввести вручную." ;;
            4) _hint="Вернуться в главное меню." ;;
        esac
        draw_footer_hint "$_hint"

        _w_k=$(read_key)
        nav_step "$_w_idx" 4 "$_w_k"
        _w_idx="$NAV_IDX"

        case "$NAV_ACTION" in
            BACK) return 0 ;;
            SPACE)
                [ "$_w_idx" = 3 ] && {
                    cycle_market
                    set_flash info "Регион каталога: ${SPOTIFY_MARKET:-авто}"
                }
                ;;
            SELECT)
                case "$_w_idx" in
                    1) edit_web_api_flow || return 0 ;;
                    2) screen_oauth_wizard ;;
                    3) edit_market_flow || return 0 ;;
                    4) return 0 ;;
                esac
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Screen 4: Favorites Playlist URI
# ------------------------------------------------------------------------------
screen_favorites() {
    clear_screen
    draw_header "Плейлист «Избранное»"

    if [ "$OAUTH_CONNECTED" = 1 ]; then
        if [ -n "$OAUTH_PROFILE_ID" ]; then
            printf '  %sℹ OAuth подключён (@%s):%s голосовая команда «Любимые треки» уже\n' "$BGREEN" "$OAUTH_PROFILE_ID" "$NC"
        else
            printf '  %sℹ OAuth подключён:%s голосовая команда «Любимые треки» уже\n' "$BGREEN" "$NC"
        fi
        printf '    запускает ваши нативные Любимые треки. Отдельный плейлист нужен\n'
        printf '    только как запасной вариант без OAuth.\n\n'
    else
        printf '  %sПлейлист для «Любимые треки» / «Мне нравится» (опционально)%s\n' "$BOLD" "$NC"
        printf '  У Spotify нет прямой ссылки на раздел «Любимые треки» для запуска с нуля.\n'
        printf '  Создайте %sотдельный обычный плейлист%s в Spotify и вставьте ссылку на него\n' "$BOLD" "$NC"
        printf '  (%shttps://open.spotify.com/playlist/...%s или %sspotify:playlist:...%s).\n' "$CYAN" "$NC" "$CYAN" "$NC"
        printf '  Для нативных «Любимых треков» и лайков подключите OAuth в пункте 3.\n\n'
    fi

    printf '  Текущее значение: %s%s%s\n' "$CYAN" "${FAVORITES_URI:-не задано}" "$NC"
    if [ -n "$FAVORITES_URI" ]; then
        printf '  %s(введите clear чтобы очистить)%s\n' "$DIM" "$NC"
    fi
    printf '\n'

    tty_cooked
    while :; do
        if ! prompt_line "  Ссылка или URI плейлиста [Enter — пропустить]: "; then
            return 0
        fi
        if [ -z "$PROMPT_VAL" ]; then
            return 0
        fi
        if [ "$PROMPT_VAL" = "clear" ] || [ "$PROMPT_VAL" = "-" ]; then
            FAVORITES_URI=""
            FAVORITES_CHANGED=1
            set_flash warn "Плейлист «Избранное» очищен"
            return 0
        fi
        if _norm=$(normalize_favorites_uri "$PROMPT_VAL"); then
            FAVORITES_URI="$_norm"
            FAVORITES_CHANGED=1
            set_flash ok "Плейлист сохранён: $FAVORITES_URI"
            return 0
        fi
        printf '  %sОшибка: не удалось распознать ссылку или URI плейлиста Spotify.%s\n' "$BRED" "$NC"
    done
}

# ------------------------------------------------------------------------------
# Screen 5: Network & SNI Proxy
# ------------------------------------------------------------------------------
run_network_probe_view() {
    clear_screen
    draw_header "Сеть и SNI-прокси"
    printf '  Проверка доступности Spotify API и SNI-прокси (может занять до минуты)...\n\n'
    if [ -f "$BASE_DIR/scripts/spotify-network.sh" ]; then
        _rec=$(SOLOIST_NET_BASE="$BASE_DIR" SOLOIST_NET_STATE="$DATA_ROOT" \
            SOLOIST_NET_CONF="$CONF_DIR/spotify-network.conf" \
            sh "$BASE_DIR/scripts/spotify-network.sh" recommend 2>/dev/null || echo unavailable)
        _cur=$(SOLOIST_NET_BASE="$BASE_DIR" SOLOIST_NET_STATE="$DATA_ROOT" \
            SOLOIST_NET_CONF="$CONF_DIR/spotify-network.conf" \
            sh "$BASE_DIR/scripts/spotify-network.sh" current 2>/dev/null || true)
        case "$_rec" in
            current)
                if [ -n "$_cur" ]; then
                    printf '  %s✓%s Spotify API доступен через текущий прокси (%s).\n' "$GREEN" "$NC" "$_cur"
                    printf '  Рекомендация: сохранить режим %sauto%s.\n' "$BGREEN" "$NC"
                    NETWORK_PROBE_MSG="proxy $_cur OK"
                else
                    printf '  %s✓%s Spotify API доступен напрямую через текущую сеть.\n' "$GREEN" "$NC"
                    printf '  Рекомендация: %soff%s (или оставьте %sauto%s — прямая сеть не трогается).\n' "$CYAN" "$NC" "$BGREEN" "$NC"
                    NETWORK_PROBE_MSG="прямая сеть OK"
                fi
                ;;
            proxy)
                printf '  %s!%s Прямая сеть не отвечает, найден рабочий SNI-прокси.\n' "$YELLOW" "$NC"
                printf '  Рекомендация: включить режим %sauto%s.\n' "$BGREEN" "$NC"
                NETWORK_PROBE_MSG="прокси найден"
                ;;
            *)
                printf '  %s✕%s Spotify API и проверенные прокси сейчас недоступны.\n' "$BRED" "$NC"
                printf '  Проверьте подключение к интернету / VPN на роутере.\n'
                NETWORK_PROBE_MSG="недоступен"
                ;;
        esac
    else
        printf '  %s!%s Скрипт scripts/spotify-network.sh не найден.\n' "$YELLOW" "$NC"
    fi
    pause_any_key
}

edit_api_proxy_flow() {
    tty_cooked
    printf '\n%sПрокси Web API (SPOTIFY_API_PROXY)%s\n' "$BOLD" "$NC"
    printf '  Используется для голосового поиска и OAuth (напр. socks5h://127.0.0.1:18081 или http://...).\n'
    printf '  Сейчас: %s%s%s\n' "$CYAN" "$(mask_proxy_url "$SPOTIFY_API_PROXY")" "$NC"
    if ! prompt_line "  URL прокси ('clear' для сброса или Enter): "; then
        return 1
    fi
    if [ -z "$PROMPT_VAL" ]; then
        return 0
    fi
    if [ "$PROMPT_VAL" = "clear" ] || [ "$PROMPT_VAL" = "-" ] || [ "$PROMPT_VAL" = "off" ]; then
        SPOTIFY_API_PROXY=""
        set_flash ok "Прокси Web API отключён"
        return 0
    fi
    if valid_api_proxy "$PROMPT_VAL"; then
        SPOTIFY_API_PROXY="$PROMPT_VAL"
        set_flash ok "SPOTIFY_API_PROXY=$(mask_proxy_url "$SPOTIFY_API_PROXY")"
    else
        set_flash err "Неверный URL прокси (пример: socks5h://127.0.0.1:18081)"
    fi
}

screen_network() {
    _n_idx=1
    while :; do
        clear_screen
        draw_header "Сеть и SNI-прокси"
        printf '  Встроенный SNI-прокси направляет только домены Spotify через /etc/hosts,\n'
        printf '  не изменяя системный DNS-резолвер (нужен в РФ без VPN на роутере).\n\n'

        if [ "$NETWORK_MODE" = "auto" ]; then
            _b1="[${BGREEN}auto (рекомендуется в РФ)${NC}]"
        else
            _b1="[${YELLOW}off (VPN на роутере)${NC}]"
        fi
        if [ -n "$SPOTIFY_API_PROXY" ]; then
            _b2="[${CYAN}$(mask_proxy_url "$SPOTIFY_API_PROXY")${NC}]"
        else
            _b2="[${DIM}не задан${NC}]"
        fi
        _b3="[${CYAN}${NETWORK_PROBE_MSG:-проверить}${NC}]"

        draw_item 1 "$_n_idx" "Режим SOLOIST_NETWORK_MODE" "$_b1"
        draw_item 2 "$_n_idx" "Прокси Web API (SPOTIFY_API_PROXY)" "$_b2"
        draw_item 3 "$_n_idx" "Проверить доступность Spotify API" "$_b3"
        draw_item 4 "$_n_idx" "Назад в главное меню" ""

        case "$_n_idx" in
            1) _hint="[Space/Enter] Переключить между auto (автоподбор SNI-прокси) и off." ;;
            2) _hint="[Enter] Указать SOCKS5/HTTP-прокси только для Web API и OAuth (напр. socks5h://127.0.0.1:18081)." ;;
            3) _hint="Проверить прямой доступ к Spotify API и найти рабочий SNI-прокси." ;;
            4) _hint="Вернуться в главное меню." ;;
        esac
        draw_footer_hint "$_hint"

        _n_k=$(read_key)
        nav_step "$_n_idx" 4 "$_n_k"
        _n_idx="$NAV_IDX"

        case "$NAV_ACTION" in
            BACK) return 0 ;;
            SPACE)
                [ "$_n_idx" = 1 ] && {
                    if [ "$NETWORK_MODE" = "auto" ]; then NETWORK_MODE="off"; else NETWORK_MODE="auto"; fi
                    set_flash info "SNI-прокси: $NETWORK_MODE"
                }
                ;;
            SELECT)
                case "$_n_idx" in
                    1)
                        if [ "$NETWORK_MODE" = "auto" ]; then NETWORK_MODE="off"; else NETWORK_MODE="auto"; fi
                        set_flash info "SNI-прокси: $NETWORK_MODE"
                        ;;
                    2) edit_api_proxy_flow || return 0 ;;
                    3) run_network_probe_view ;;
                    4) return 0 ;;
                esac
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Screen 6: Advanced Settings (LED & Voice Mode)
# ------------------------------------------------------------------------------
cycle_led_vis() {
    case "$LED_VISUALIZER" in
        white)   LED_VISUALIZER="rainbow" ;;
        rainbow) LED_VISUALIZER="cyan" ;;
        cyan)    LED_VISUALIZER="green" ;;
        green)   LED_VISUALIZER="off" ;;
        *)       LED_VISUALIZER="white" ;;
    esac
}

cycle_voice_mode() {
    case "$VOICE_MODE" in
        spotify) VOICE_MODE="remote" ;;
        remote)  VOICE_MODE="yandex" ;;
        *)       VOICE_MODE="spotify" ;;
    esac
}

screen_advanced() {
    _a_idx=1
    while :; do
        clear_screen
        draw_header "Дополнительно (LED и режим голоса)"
        printf '  %sПодсветка кольца и режим перехвата голосовых команд%s\n\n' "$DIM" "$NC"

        case "$LED_VISUALIZER" in
            off) _b1="[${YELLOW}off (выкл)${NC}]" ;;
            *)   _b1="[${CYAN}${LED_VISUALIZER}${NC}]" ;;
        esac
        if [ "$LED_ANIMATIONS" = "on" ]; then
            _b2="[${GREEN}on${NC}]"
        else
            _b2="[${YELLOW}off${NC}]"
        fi
        case "$VOICE_MODE" in
            spotify) _b3="[${GREEN}spotify${NC} (колонка)]" ;;
            remote)  _b3="[${CYAN}remote${NC} (пульт)]" ;;
            yandex)  _b3="[${YELLOW}yandex${NC} (перехват на паузе)]" ;;
        esac

        draw_item 1 "$_a_idx" "LED эквалайзер (LED_VISUALIZER)" "$_b1"
        draw_item 2 "$_a_idx" "Анимации событий (LED_ANIMATIONS)" "$_b2"
        draw_item 3 "$_a_idx" "Режим голоса (VOICE_MODE)" "$_b3"
        draw_item 4 "$_a_idx" "Сбросить по умолчанию" ""
        draw_item 5 "$_a_idx" "Назад в главное меню" ""

        case "$_a_idx" in
            1) _hint="[Space/Enter] Переключить: white → rainbow → cyan → green → off." ;;
            2) _hint="[Space/Enter] Анимации LED-кольца при поиске, запуске и ошибке." ;;
            3) _hint="[Space/Enter] spotify (на колонке) / remote (пульт) / yandex (Алиса)." ;;
            4) _hint="Вернуть LED_VISUALIZER=white, LED_ANIMATIONS=on, VOICE_MODE=spotify." ;;
            5) _hint="Вернуться в главное меню." ;;
        esac
        draw_footer_hint "$_hint"

        _a_k=$(read_key)
        nav_step "$_a_idx" 5 "$_a_k"
        _a_idx="$NAV_IDX"

        case "$NAV_ACTION" in
            BACK) return 0 ;;
            SPACE)
                case "$_a_idx" in
                    1) cycle_led_vis; set_flash info "LED_VISUALIZER=$LED_VISUALIZER" ;;
                    2)
                        if [ "$LED_ANIMATIONS" = "on" ]; then LED_ANIMATIONS="off"; else LED_ANIMATIONS="on"; fi
                        set_flash info "LED_ANIMATIONS=$LED_ANIMATIONS"
                        ;;
                    3) cycle_voice_mode; set_flash info "VOICE_MODE=$VOICE_MODE" ;;
                esac
                ;;
            SELECT)
                case "$_a_idx" in
                    1) cycle_led_vis; set_flash info "LED_VISUALIZER=$LED_VISUALIZER" ;;
                    2)
                        if [ "$LED_ANIMATIONS" = "on" ]; then LED_ANIMATIONS="off"; else LED_ANIMATIONS="on"; fi
                        set_flash info "LED_ANIMATIONS=$LED_ANIMATIONS"
                        ;;
                    3) cycle_voice_mode; set_flash info "VOICE_MODE=$VOICE_MODE" ;;
                    4)
                        LED_VISUALIZER="white"
                        LED_ANIMATIONS="on"
                        VOICE_MODE="spotify"
                        set_flash ok "Дополнительные параметры сброшены"
                        ;;
                    5) return 0 ;;
                esac
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Screen 1: Guided Step-by-Step Wizard (Steps 1..5 -> Confirm/Save)
# ------------------------------------------------------------------------------
screen_guided_wizard() {
    clear_screen
    draw_header "Быстрая установка — Шаг 1/5"
    edit_api_key_flow || return 0

    clear_screen
    draw_header "Быстрая установка — Шаг 2/5"
    edit_device_name_flow || return 0

    clear_screen
    draw_header "Быстрая установка — Шаг 3/5"
    edit_web_api_flow || return 0

    clear_screen
    draw_header "Быстрая установка — Шаг 4/5 (OAuth)"
    if [ -n "$CLIENT_ID" ] && [ -n "$CLIENT_SECRET" ]; then
        printf '  %sПодключить Spotify OAuth для голосовых лайков и «Любимых треков»?%s\n' "$BOLD" "$NC"
        tty_cooked
        if prompt_line "  Перейти к OAuth? [Y/n]: "; then
            case "$PROMPT_VAL" in
                [nN]|[nN][oO]|н|Н|нет|Нет) ;;
                *) screen_oauth_wizard ;;
            esac
        fi
    else
        printf '  %s! Без ключей Web API голосовой поиск («Алиса, включи ...») работать не будет,%s\n' "$YELLOW" "$NC"
        printf '  %s  колонка сможет работать как Spotify Connect приёмник.%s\n\n' "$YELLOW" "$NC"
        printf '  %sOAuth также требует Client ID и Client Secret из шага 3.%s\n' "$DIM" "$NC"
        tty_cooked
        if prompt_line "  Задать отдельный плейлист для «Избранного» сейчас? [y/N]: "; then
            case "$PROMPT_VAL" in
                [yY]|[yY][eE][sS]|д|Д|да|Да) screen_favorites ;;
            esac
        fi
    fi

    clear_screen
    draw_header "Быстрая установка — Шаг 5/5 (Сеть)"
    printf '  %sАвтоматический выбор SNI-прокси для Spotify (SOLOIST_NETWORK_MODE)%s\n' "$BOLD" "$NC"
    printf '  Рекомендуется включить, если на роутере не настроен VPN для Spotify.\n'
    printf '  Текущий выбор: %s%s%s\n\n' "$CYAN" "$NETWORK_MODE" "$NC"
    tty_cooked
    if prompt_line "  Включить автовыбор Spotify-прокси? [Y/n/p=проверить]: "; then
        case "$PROMPT_VAL" in
            [pP])
                run_network_probe_view
                NETWORK_MODE="auto"
                ;;
            [nN]|[nN][oO]|н|Н|нет|Нет) NETWORK_MODE="off" ;;
            *) NETWORK_MODE="auto" ;;
        esac
    fi

    screen_install
}

# ------------------------------------------------------------------------------
# Config Details & Persistence (Install Export / Real Setup Save)
# ------------------------------------------------------------------------------
show_config_details() {
    clear_screen
    draw_header "Файлы конфигурации"

    printf '  %sКаталоги:%s %s  |  конфиги: %s  |  данные: %s\n\n' \
        "$BOLD" "$NC" "$PATH_INSTALL_DIR" "$CONF_DIR" "$DATA_ROOT"

    if [ "$INSTALL_MODE" = "yam" ]; then
        printf '  %s── %s/config.env (права 600) ──%s\n' "$CYAN" "$CONF_DIR" "$NC"
        printf '     API_KEY="%s"\n' "$(mask_secret "$API_KEY")"
        printf '     DEVICE_NAME="%s"\n\n' "$DEVICE_NAME"
    else
        printf '  %s── %s/start.sh (фрагмент, права 700) ──%s\n' "$CYAN" "$PATH_INSTALL_DIR" "$NC"
        printf '     API_KEY="%s"\n' "$(mask_secret "$API_KEY")"
        printf '     soloist -n "%s" -k "$API_KEY" ...\n\n' "$DEVICE_NAME"
    fi

    if { [ -n "$CLIENT_ID" ] && [ -n "$CLIENT_SECRET" ]; } || \
       [ -n "$SPOTIFY_MARKET" ] || [ -n "$SPOTIFY_API_PROXY" ] || \
       [ "$LED_VISUALIZER" != "white" ] || \
       [ "$LED_ANIMATIONS" != "on" ] || [ "$VOICE_MODE" != "spotify" ]; then
        printf '  %s── %s/spotify_api.conf (права 600) ──%s\n' "$CYAN" "$CONF_DIR" "$NC"
        if [ -n "$CLIENT_ID" ] && [ -n "$CLIENT_SECRET" ]; then
            printf "     SPOTIFY_CLIENT_ID='%s'\n" "$(mask_secret "$CLIENT_ID")"
            printf "     SPOTIFY_CLIENT_SECRET='%s'\n" "$(mask_secret "$CLIENT_SECRET")"
        fi
        [ -z "$SPOTIFY_MARKET" ] || printf "     SPOTIFY_MARKET='%s'\n" "$SPOTIFY_MARKET"
        [ -z "$SPOTIFY_API_PROXY" ] || printf "     SPOTIFY_API_PROXY='%s'\n" "$(mask_proxy_url "$SPOTIFY_API_PROXY")"
        [ "$LED_VISUALIZER" = "white" ] || printf "     LED_VISUALIZER='%s'\n" "$LED_VISUALIZER"
        [ "$LED_ANIMATIONS" = "on" ] || printf "     LED_ANIMATIONS='%s'\n" "$LED_ANIMATIONS"
        [ "$VOICE_MODE" = "spotify" ] || printf "     VOICE_MODE='%s'\n" "$VOICE_MODE"
        printf '\n'
    else
        printf '  %s── %s/spotify_api.conf: не требуется ──%s\n\n' "$DIM" "$CONF_DIR" "$NC"
    fi

    if [ "$OAUTH_CONNECTED" = 1 ]; then
        printf '  %s── %s/spotify_oauth.conf (права 600) ──%s\n' "$CYAN" "$DATA_ROOT" "$NC"
        printf '     access_token=%s\n' "$(mask_secret "${OAUTH_ACCESS:-}")"
        printf '     refresh_token=%s\n' "$(mask_secret "${OAUTH_REFRESH:-}")"
        printf '     expires_at=%s\n' "${OAUTH_EXPIRES_AT:-0}"
        printf '     authorized_at=%s\n' "${OAUTH_ISSUED_AT:-0}"
        printf '     scope=%s\n' "$OAUTH_SCOPE"
        [ -z "$OAUTH_PROFILE_ID" ] || printf '     profile_id=%s\n' "$OAUTH_PROFILE_ID"
        printf '\n'
    fi

    if [ -n "$FAVORITES_URI" ]; then
        printf '  %s── %s/favorites.uri (права 600) ──%s\n' "$CYAN" "$DATA_ROOT" "$NC"
        printf '     %s\n\n' "$FAVORITES_URI"
    fi

    printf '  %s── %s/spotify-network.conf ──%s\n' "$CYAN" "$CONF_DIR" "$NC"
    printf '     SOLOIST_NETWORK_MODE="%s"\n\n' "$NETWORK_MODE"

    if [ "$NETWORK_MODE" = "auto" ]; then
        printf '  %s── /etc/hosts (управляемый блок) ──%s\n' "$CYAN" "$NC"
        printf '     # BEGIN SOLOIST SPOTIFY PROXY\n'
        printf '     <IP> accounts.spotify.com api.spotify.com open.spotify.com spclient.wg.spotify.com\n'
        printf '     # END SOLOIST SPOTIFY PROXY\n\n'
    fi

    pause_any_key "Нажмите Enter чтобы вернуться к подтверждению..."
}

export_install_vars() {
    _tmp_exp="${EXPORT_PATH}.tmp.$$"
    if [ "$NETWORK_MODE" = "auto" ]; then _sni=1; else _sni=0; fi
    (
        umask 077
        {
            printf "API_KEY='%s'\n" "$(sq_escape "$API_KEY")"
            printf "DEVICE_NAME='%s'\n" "$(sq_escape "$DEVICE_NAME")"
            printf "CLIENT_ID='%s'\n" "$(sq_escape "$CLIENT_ID")"
            printf "CLIENT_SECRET='%s'\n" "$(sq_escape "$CLIENT_SECRET")"
            printf "SAVED_MARKET='%s'\n" "$(sq_escape "$SPOTIFY_MARKET")"
            printf "TUI_API_PROXY='%s'\n" "$(sq_escape "$SPOTIFY_API_PROXY")"
            printf "ENABLE_SNI_PROXY='%s'\n" "$_sni"
            printf "TUI_FAVORITES_URI='%s'\n" "$(sq_escape "$FAVORITES_URI")"
            printf "TUI_FAVORITES_CHANGED='%s'\n" "$FAVORITES_CHANGED"
            printf "TUI_LED_VISUALIZER='%s'\n" "$(sq_escape "$LED_VISUALIZER")"
            printf "TUI_LED_ANIMATIONS='%s'\n" "$(sq_escape "$LED_ANIMATIONS")"
            printf "TUI_VOICE_MODE='%s'\n" "$(sq_escape "$VOICE_MODE")"
            printf "TUI_OAUTH_ACTION='%s'\n" "$(sq_escape "$OAUTH_ACTION")"
            printf "TUI_OAUTH_ACCESS='%s'\n" "$(sq_escape "$OAUTH_ACCESS")"
            printf "TUI_OAUTH_REFRESH='%s'\n" "$(sq_escape "$OAUTH_REFRESH")"
            printf "TUI_OAUTH_EXPIRES_AT='%s'\n" "$(sq_escape "$OAUTH_EXPIRES_AT")"
            printf "TUI_OAUTH_ISSUED_AT='%s'\n" "$(sq_escape "$OAUTH_ISSUED_AT")"
            printf "TUI_OAUTH_SCOPE='%s'\n" "$(sq_escape "$OAUTH_SCOPE")"
            printf "TUI_OAUTH_PROFILE_ID='%s'\n" "$(sq_escape "$OAUTH_PROFILE_ID")"
        } > "$_tmp_exp"
        chmod 600 "$_tmp_exp" 2>/dev/null || true
    ) || return 1
    mv -f "$_tmp_exp" "$EXPORT_PATH"
}

save_oauth_to_disk() {
    case "$OAUTH_ACTION" in
        save)
            (
                umask 077
                flock -x 7 || exit 1
                _tmp_oa="$DATA_ROOT/spotify_oauth.conf.tmp.$$"
                {
                    printf 'access_token=%s\n' "$OAUTH_ACCESS"
                    printf 'refresh_token=%s\n' "$OAUTH_REFRESH"
                    printf 'expires_at=%s\n' "${OAUTH_EXPIRES_AT:-0}"
                    printf 'authorized_at=%s\n' "${OAUTH_ISSUED_AT:-0}"
                    printf 'scope=%s\n' "$OAUTH_SCOPE"
                    ! valid_profile_id "$OAUTH_PROFILE_ID" || printf 'profile_id=%s\n' "$OAUTH_PROFILE_ID"
                } > "$_tmp_oa" || exit 1
                chmod 600 "$_tmp_oa" 2>/dev/null || true
                mv -f "$_tmp_oa" "$DATA_ROOT/spotify_oauth.conf" || { rm -f "$_tmp_oa"; exit 1; }
                chmod 600 "$DATA_ROOT/spotify_oauth.conf" 2>/dev/null || true
            ) 7>"$DATA_ROOT/oauth.lock"
            ;;
        clear)
            (umask 077 && flock -x 7 && rm -f "$DATA_ROOT/spotify_oauth.conf") 7>"$DATA_ROOT/oauth.lock" || true
            ;;
    esac
}

run_tui_soloist_ctl() {
    _ctl_bin="$BASE_DIR/bin/soloist"
    _ctl_lib="$BASE_DIR/lib64"
    _ctl_ld="$_ctl_lib/ld-linux-aarch64.so.1"
    [ -x "$_ctl_bin" ] || return 1
    if [ -x "$_ctl_ld" ] && ! LD_LIBRARY_PATH="$_ctl_lib" "$_ctl_bin" --help >/dev/null 2>&1; then
        LD_LIBRARY_PATH="$_ctl_lib" "$_ctl_ld" --library-path "$_ctl_lib" --argv0 "$_ctl_bin" "$_ctl_bin" "$@"
    else
        LD_LIBRARY_PATH="$_ctl_lib" "$_ctl_bin" "$@"
    fi
}

verify_tui_player_health() {
    HEALTH_PLAYER_OK=0
    HEALTH_LOGIN_STATE="unknown"
    [ -x "$BASE_DIR/bin/soloist" ] || return 0
    _h_try=0
    _h_max="${SOLOIST_HEALTH_RETRIES:-6}"
    while [ "$_h_try" -lt "$_h_max" ]; do
        _h_out=$(run_tui_soloist_ctl ctl -w "127.0.0.1:$(sh "$BASE_DIR/scripts/soloist-port.sh" 2>/dev/null || echo 9090)" status 2>/dev/null || true)
        if [ -n "$_h_out" ]; then
            HEALTH_PLAYER_OK=1
            case "$_h_out" in
                *'logged in: yes'*) HEALTH_LOGIN_STATE="yes" ;;
                *'logged in: no'*)  HEALTH_LOGIN_STATE="no" ;;
            esac
            return 0
        fi
        _h_try=$((_h_try + 1))
        [ "$_h_try" -ge "$_h_max" ] || sleep "${SOLOIST_HEALTH_DELAY:-0.5}"
    done
    return 0
}

apply_setup_config() {
    clear_screen
    draw_header "Сохранение и перезапуск"
    printf '  %sПрименение конфигурации...%s\n\n' "$BOLD" "$NC"

    mkdir -p "$CONF_DIR" "$DATA_ROOT/requests"
    chmod 700 "$DATA_ROOT/requests" 2>/dev/null || true

    if [ "$INSTALL_MODE" = "standalone" ] && [ -f "$CONF_DIR/start.sh" ]; then
        NEW_API_KEY="$API_KEY" NEW_DEVICE_NAME="$DEVICE_NAME" awk '
            /^API_KEY="/ { print "API_KEY=\"" ENVIRON["NEW_API_KEY"] "\""; next }
            /^[[:space:]]*-n ".*" \\$/ { sub(/-n "[^"]*"/, "-n \"" ENVIRON["NEW_DEVICE_NAME"] "\""); print; next }
            { print }
        ' "$CONF_DIR/start.sh" > "$CONF_DIR/start.sh.tmp.$$" && \
            chmod 700 "$CONF_DIR/start.sh.tmp.$$" && \
            mv -f "$CONF_DIR/start.sh.tmp.$$" "$CONF_DIR/start.sh"
        printf '  %s✓%s Обновлён %s/start.sh\n' "$GREEN" "$NC" "$CONF_DIR"
    else
        (
            umask 077
            printf 'API_KEY="%s"\nDEVICE_NAME="%s"\n' "$API_KEY" "$DEVICE_NAME" > "$CONF_DIR/config.env.tmp.$$" && \
                chmod 600 "$CONF_DIR/config.env.tmp.$$" 2>/dev/null || true
            mv -f "$CONF_DIR/config.env.tmp.$$" "$CONF_DIR/config.env"
        )
        printf '  %s✓%s Сохранён %s/config.env\n' "$GREEN" "$NC" "$CONF_DIR"
    fi

    if { [ -n "$CLIENT_ID" ] && [ -n "$CLIENT_SECRET" ]; } || \
       [ -n "$SPOTIFY_MARKET" ] || [ -n "$SPOTIFY_API_PROXY" ] || \
       [ "$LED_VISUALIZER" != "white" ] || \
       [ "$LED_ANIMATIONS" != "on" ] || [ "$VOICE_MODE" != "spotify" ]; then
        (
            umask 077
            _tmp_api="$CONF_DIR/spotify_api.conf.tmp.$$"
            {
                if [ -n "$CLIENT_ID" ] && [ -n "$CLIENT_SECRET" ]; then
                    printf "SPOTIFY_CLIENT_ID='%s'\n" "$CLIENT_ID"
                    printf "SPOTIFY_CLIENT_SECRET='%s'\n" "$CLIENT_SECRET"
                fi
                [ -z "$SPOTIFY_MARKET" ] || printf "SPOTIFY_MARKET='%s'\n" "$SPOTIFY_MARKET"
                [ -z "$SPOTIFY_API_PROXY" ] || printf "SPOTIFY_API_PROXY='%s'\n" "$(sq_escape "$SPOTIFY_API_PROXY")"
                [ "$LED_VISUALIZER" = "white" ] || printf "LED_VISUALIZER='%s'\n" "$LED_VISUALIZER"
                [ "$LED_ANIMATIONS" = "on" ] || printf "LED_ANIMATIONS='%s'\n" "$LED_ANIMATIONS"
                [ "$VOICE_MODE" = "spotify" ] || printf "VOICE_MODE='%s'\n" "$VOICE_MODE"
            } > "$_tmp_api"
            chmod 600 "$_tmp_api" 2>/dev/null || true
            mv -f "$_tmp_api" "$CONF_DIR/spotify_api.conf"
        )
        printf '  %s✓%s Сохранён %s/spotify_api.conf\n' "$GREEN" "$NC" "$CONF_DIR"
    elif [ -f "$CONF_DIR/spotify_api.conf" ]; then
        rm -f "$CONF_DIR/spotify_api.conf"
        printf '  %s✓%s Сброшен %s/spotify_api.conf (параметры по умолчанию)\n' "$GREEN" "$NC" "$CONF_DIR"
    fi

    save_oauth_to_disk
    if [ "$OAUTH_ACTION" = "save" ]; then
        printf '  %s✓%s Сохранены токены OAuth → %s/spotify_oauth.conf\n' "$GREEN" "$NC" "$DATA_ROOT"
    elif [ "$OAUTH_ACTION" = "clear" ]; then
        printf '  %s✓%s Файл spotify_oauth.conf удалён\n' "$YELLOW" "$NC"
    fi

    if [ -n "$FAVORITES_URI" ]; then
        printf '%s\n' "$FAVORITES_URI" > "$DATA_ROOT/favorites.uri"
        chmod 600 "$DATA_ROOT/favorites.uri" 2>/dev/null || true
        printf '  %s✓%s Сохранён %s/favorites.uri\n' "$GREEN" "$NC" "$DATA_ROOT"
    elif [ "$FAVORITES_CHANGED" = 1 ]; then
        rm -f "$DATA_ROOT/favorites.uri"
    fi

    # Sync runtime request states for bridge (mode_state, led_state, led_fx_state)
    printf '%s\n' "$VOICE_MODE" > "$DATA_ROOT/requests/mode_state"
    if [ "$LED_VISUALIZER" != "white" ] || [ "$LED_ANIMATIONS" != "on" ] || \
       [ -f "$DATA_ROOT/requests/.led_v1312_default" ] || [ -f "$DATA_ROOT/requests/led_state" ] || \
       [ -f "$DATA_ROOT/requests/led_fx_state" ]; then
        printf '1\n' > "$DATA_ROOT/requests/.led_v1312_default"
        if [ "$LED_VISUALIZER" = "off" ]; then
            printf 'off\n' > "$DATA_ROOT/requests/led_state"
        else
            printf 'on\n' > "$DATA_ROOT/requests/led_state"
        fi
        printf '%s\n' "$LED_ANIMATIONS" > "$DATA_ROOT/requests/led_fx_state"
    fi

    # Apply SNI network mode
    printf 'SOLOIST_NETWORK_MODE="%s"\n' "$NETWORK_MODE" > "$CONF_DIR/spotify-network.conf"
    if [ -f "$BASE_DIR/scripts/spotify-network.sh" ]; then
        if [ "$NETWORK_MODE" = "auto" ]; then
            SOLOIST_NET_BASE="$BASE_DIR" SOLOIST_NET_STATE="$DATA_ROOT" SOLOIST_NET_CONF="$CONF_DIR/spotify-network.conf" \
                sh "$BASE_DIR/scripts/spotify-network.sh" check || true
        else
            SOLOIST_NET_BASE="$BASE_DIR" SOLOIST_NET_STATE="$DATA_ROOT" \
                sh "$BASE_DIR/scripts/spotify-network.sh" off || true
        fi
    fi
    printf '  %s✓%s Настроена сеть (%s)\n' "$GREEN" "$NC" "$NETWORK_MODE"

    _setup_ok=1
    if [ "${SOLOIST_SETUP_NO_RESTART:-0}" != 1 ]; then
        printf '  Перезапуск службы Soloist...\n'
        _restart_rc=0
        if [ "$INSTALL_MODE" = "yam" ] && [ -f "$BASE_DIR/scripts/yam-init.sh" ]; then
            YAM_ROOT="${YAM_ROOT:-/data/yam}" YAM_VAR="${YAM_VAR:-$YAM_ROOT/var}" YAM_ETC="${YAM_ETC:-$YAM_ROOT/etc}" \
                sh "$BASE_DIR/scripts/yam-init.sh" restart || _restart_rc=$?
        elif [ -f "$BASE_DIR/start.sh" ]; then
            [ ! -x "$BASE_DIR/stop.sh" ] || "$BASE_DIR/stop.sh" >/dev/null 2>&1 || true
            sleep "${SOLOIST_RESTART_DELAY:-1}"
            sh "$BASE_DIR/start.sh" || _restart_rc=$?
        else
            _restart_rc=1
        fi

        if [ "$_restart_rc" != 0 ]; then
            _setup_ok=0
            printf '  %s✕%s Служба Soloist не запустилась (код %s). Проверьте: soloist logs\n' "$BRED" "$NC" "$_restart_rc"
        else
            verify_tui_player_health
            if [ "$HEALTH_PLAYER_OK" != 1 ]; then
                _setup_ok=0
                printf '  %s✕%s Служба запущена, но плеер не отвечает на 127.0.0.1:%s (проверьте: soloist logs)\n' "$BRED" "$NC" \
                    "$(sh "$BASE_DIR/scripts/soloist-port.sh" 2>/dev/null || echo 9090)"
            else
                printf '  %s✓%s Служба перезапущена, плеер отвечает\n' "$GREEN" "$NC"
            fi
        fi
    fi

    if [ "$_setup_ok" = 1 ]; then
        printf '\n%s=== Настройка успешно завершена! ===%s\n' "$BGREEN" "$NC"
    else
        printf '\n%s=== Настройки сохранены, но плеер не отвечает! ===%s\n' "$BRED" "$NC"
    fi
    printf '  Имя устройства в Spotify: %s%s%s\n' "$CYAN" "$DEVICE_NAME" "$NC"
    if [ "${SOLOIST_SETUP_NO_RESTART:-0}" != 1 ] && [ "$_setup_ok" = 1 ]; then
        case "${HEALTH_LOGIN_STATE:-unknown}" in
            yes) printf '  Вход в Spotify:           %sвыполнен%s\n' "$GREEN" "$NC" ;;
            no)  printf '  Вход в Spotify:           %sне выполнен (выберите колонку в Spotify или проверьте API Key/сеть)%s\n' "$YELLOW" "$NC" ;;
            *)   printf '  Вход в Spotify:           %sнеизвестен (soloist status)%s\n' "$YELLOW" "$NC" ;;
        esac
    fi
    if [ "$OAUTH_CONNECTED" = 1 ]; then
        printf '  Библиотека OAuth:         %sподключён%s\n' "$GREEN" "$NC"
    else
        printf '  Библиотека OAuth:         %sне подключён (soloist auth)%s\n' "$YELLOW" "$NC"
    fi
    printf '  Проверить состояние:      %ssoloist status%s\n' "$CYAN" "$NC"
    printf '\n  %s[Enter]%s Вернуться в главное меню   %s[q]%s Выйти\n' "$BOLD" "$NC" "$BOLD" "$NC"

    while :; do
        _fin_k=$(read_key)
        case "$_fin_k" in
            QUIT|ESC)
                SHOULD_EXIT=1
                return 0
                ;;
            ENTER|SPACE|LEFT|RIGHT)
                return 0
                ;;
        esac
    done
}

screen_install() {
    while :; do
        clear_screen
        if [ "$TUI_ACTION" = "install-export" ]; then
            draw_header "Подтверждение установки"
        else
            draw_header "Сохранение и перезапуск"
        fi

        printf '  %sПроверьте параметры перед записью на колонку:%s\n\n' "$BOLD" "$NC"
        printf '  • Колонка / каталог:  %s (%s) → %s\n' "$DETECTED_MODEL" "$DETECTED_ARCH" "$PATH_INSTALL_DIR"
        if [ -n "$API_KEY" ]; then
            printf '  • Soloist API Key:    %s%s%s\n' "$GREEN" "$(mask_secret "$API_KEY")" "$NC"
        else
            printf '  • Soloist API Key:    %sне задан (обязателен)%s\n' "$BRED" "$NC"
        fi
        printf '  • Имя в Spotify:      %s%s%s\n' "$CYAN" "$DEVICE_NAME" "$NC"
        if [ -n "$CLIENT_ID" ] && [ -n "$CLIENT_SECRET" ]; then
            printf '  • Spotify Web API:    %sнастроен%s (%s)%s\n' "$GREEN" "$NC" "$(mask_secret "$CLIENT_ID")" "${SPOTIFY_MARKET:+, рынок: $SPOTIFY_MARKET}"
        else
            printf '  • Spotify Web API:    %sне задан (только Spotify Connect)%s\n' "$YELLOW" "$NC"
        fi
        if [ "$OAUTH_CONNECTED" = 1 ]; then
            if [ -n "$OAUTH_PROFILE_ID" ]; then
                printf '  • Spotify OAuth:      %sподключён (@%s)%s\n' "$BGREEN" "$OAUTH_PROFILE_ID" "$NC"
            else
                printf '  • Spotify OAuth:      %sподключён%s\n' "$BGREEN" "$NC"
            fi
        else
            printf '  • Spotify OAuth:      %sне подключён%s\n' "$DIM" "$NC"
        fi
        if [ -n "$FAVORITES_URI" ]; then
            printf '  • Плейлист избранного: %s\n' "$FAVORITES_URI"
        elif [ "$OAUTH_CONNECTED" = 1 ]; then
            printf '  • Плейлист избранного: авто через OAuth\n'
        else
            printf '  • Плейлист избранного: не задан\n'
        fi
        printf '  • Сеть (SNI-прокси):  %s\n' "$NETWORK_MODE"
        if [ -n "$SPOTIFY_API_PROXY" ]; then
            printf '  • Прокси Web API:     %s%s%s\n' "$CYAN" "$(mask_proxy_url "$SPOTIFY_API_PROXY")" "$NC"
        fi
        printf '  • LED / Голос:        LED=%s • анимации=%s • режим=%s\n' \
            "$LED_VISUALIZER" "$LED_ANIMATIONS" "$VOICE_MODE"

        printf '\n%s────────────────────────────────────────────────────────────────────────%s\n' "$DIM" "$NC"
        if [ "$TUI_ACTION" = "install-export" ]; then
            printf '  %s[Enter]%s Установить и запустить   %s[c]%s Файлы конфигов   %s[q]%s Назад\n' \
                "$BGREEN" "$NC" "$CYAN" "$NC" "$DIM" "$NC"
        else
            printf '  %s[Enter]%s Сохранить и перезапустить   %s[c]%s Файлы конфигов   %s[q]%s Назад\n' \
                "$BGREEN" "$NC" "$CYAN" "$NC" "$DIM" "$NC"
        fi

        _inst_k=$(read_key)
        case "$_inst_k" in
            ENTER)
                if [ -z "$API_KEY" ]; then
                    set_flash err "Сначала введите Soloist API Key (пункт 2)"
                    return 0
                fi
                if [ "$TUI_ACTION" = "install-export" ]; then
                    if export_install_vars; then
                        SHOULD_EXIT=1
                        return 0
                    fi
                    set_flash err "Не удалось сохранить временный файл параметров"
                    return 0
                else
                    apply_setup_config
                    return 0
                fi
                ;;
            KEY_C)
                show_config_details
                ;;
            QUIT|ESC|LEFT)
                return 0
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Main TUI Dashboard
# ------------------------------------------------------------------------------
screen_main() {
    _m_idx=1
    while :; do
        [ "$SHOULD_EXIT" != 1 ] || return 0
        clear_screen
        draw_header "Главное меню"

        if [ -n "$API_KEY" ]; then
            _b2="[${GREEN}OK: $(mask_secret "$API_KEY") • ${DEVICE_NAME}${NC}]"
        else
            _b2="[${BRED}требуется API Key${NC}]"
        fi

        if [ -z "$CLIENT_ID" ] || [ -z "$CLIENT_SECRET" ]; then
            _b3="[${YELLOW}не настроен (только Connect)${NC}]"
        elif [ "$OAUTH_CONNECTED" = 1 ]; then
            if [ -n "$OAUTH_PROFILE_ID" ]; then
                _b3="[${BGREEN}Web API + OAuth OK (@${OAUTH_PROFILE_ID})${NC}]"
            else
                _b3="[${BGREEN}Web API + OAuth OK${NC}]"
            fi
        else
            _b3="[${GREEN}Web API OK${NC} • ${YELLOW}OAuth выкл${NC}]"
        fi

        if [ -n "$FAVORITES_URI" ]; then
            _b4="[${CYAN}${FAVORITES_URI}${NC}]"
        elif [ "$OAUTH_CONNECTED" = 1 ]; then
            _b4="[${GREEN}через OAuth${NC}]"
        else
            _b4="[${DIM}не задан${NC}]"
        fi

        if [ "$NETWORK_MODE" = "auto" ]; then
            _b5="[${GREEN}auto (рекомендуется в РФ)${NC}]"
        else
            _b5="[${YELLOW}off${NC}]"
        fi

        _b6="[${DIM}LED: ${LED_VISUALIZER} • FX: ${LED_ANIMATIONS} • ${VOICE_MODE}${NC}]"

        if [ -n "$API_KEY" ]; then
            _b7="[${BGREEN}готово${NC}]"
        else
            _b7="[${YELLOW}нужен API Key${NC}]"
        fi

        if [ "$TUI_ACTION" = "install-export" ]; then
            _lbl7="Установить и запустить Soloist"
        else
            _lbl7="Сохранить настройки и перезапустить"
        fi

        draw_item 1 "$_m_idx" "Быстрая установка (пошаговый мастер)" "[${CYAN}шаги 1→5${NC}]"
        draw_item 2 "$_m_idx" "Основные настройки (API Key и имя)" "$_b2"
        draw_item 3 "$_m_idx" "Голосовой поиск и OAuth (Web API)" "$_b3"
        draw_item 4 "$_m_idx" "Плейлист «Избранное» (без OAuth)" "$_b4"
        draw_item 5 "$_m_idx" "Сеть и SNI-прокси (обход 403)" "$_b5"
        draw_item 6 "$_m_idx" "Дополнительно (LED и режим голоса)" "$_b6"
        draw_item 7 "$_m_idx" "$_lbl7" "$_b7"
        draw_item 8 "$_m_idx" "Выход" ""

        case "$_m_idx" in
            1) _hint="Пошаговая настройка (API Key → Имя → Web API → OAuth → Сеть) и запуск." ;;
            2) _hint="Обязательный Soloist API Key и имя колонки в Spotify Connect." ;;
            3) _hint="Ключи Spotify Web API для голосового поиска и OAuth для голосовых лайков." ;;
            4) _hint="Отдельный плейлист для «Любимых треков», если не используется OAuth." ;;
            5) _hint="[Space] Переключить auto/off. [Enter] Проверка доступности Spotify и прокси." ;;
            6) _hint="Цвет LED-эквалайзера, анимации событий и режим голоса (spotify/remote/yandex)." ;;
            7) _hint="Проверить итоговую конфигурацию и сохранить." ;;
            8) _hint="Завершить работу без изменений." ;;
        esac
        draw_footer_hint "$_hint"

        _m_k=$(read_key)
        nav_step "$_m_idx" 8 "$_m_k"
        _m_idx="$NAV_IDX"

        case "$NAV_ACTION" in
            BACK)
                if [ "$_m_k" != "LEFT" ]; then
                    USER_CANCELLED=1
                    return 0
                fi
                ;;
            SPACE)
                case "$_m_idx" in
                    5)
                        if [ "$NETWORK_MODE" = "auto" ]; then NETWORK_MODE="off"; else NETWORK_MODE="auto"; fi
                        set_flash info "SNI-прокси: $NETWORK_MODE"
                        ;;
                esac
                ;;
            SELECT)
                case "$_m_idx" in
                    1) screen_guided_wizard ;;
                    2) screen_basic ;;
                    3) screen_web_api_oauth ;;
                    4) screen_favorites ;;
                    5) screen_network ;;
                    6) screen_advanced ;;
                    7) screen_install ;;
                    8)
                        USER_CANCELLED=1
                        return 0
                        ;;
                esac
                ;;
        esac
    done
}

screen_main
if [ "$TUI_ACTION" = "install-export" ] && [ "$USER_CANCELLED" = 1 ]; then
    exit 10
fi
exit 0
