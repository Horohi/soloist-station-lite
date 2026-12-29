#!/bin/sh
# Optional user-authorized Spotify library actions (likes and saved-track playback).
export PATH="/data/opt/bin:/opt/bin:/bin:/usr/bin:/sbin:/usr/sbin:$PATH"
unset LD_LIBRARY_PATH LD_PRELOAD
umask 077

BASE_DIR="${SOLOIST_BASE_DIR:-}"
if [ -z "$BASE_DIR" ]; then BASE_DIR="$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)"; fi
SOLOIST_BIN="$BASE_DIR/bin/soloist"

_yam_root="${YAM_ROOT:-}"
if [ -z "$_yam_root" ]; then
    case "$BASE_DIR" in
        */pkgs/horohi/soloist/*/share/horohi.soloist)
            _yam_root="${BASE_DIR%/pkgs/horohi/soloist/*/share/horohi.soloist}" ;;
        */share/horohi.soloist)
            _yam_root="${BASE_DIR%/share/horohi.soloist}" ;;
    esac
fi
if [ -n "${YAM_VAR:-}" ] || [ -n "${YAM_ETC:-}" ] || [ -n "${YAM_PKG:-}" ] || [ -n "$_yam_root" ]; then
    [ -n "$_yam_root" ] || _yam_root="/data/yam"
    _var_base="${YAM_VAR:-$_yam_root/var}"
    _etc_base="${YAM_ETC:-$_yam_root/etc}"
    if [ "$_yam_root" != "/data/yam" ]; then
        [ "$_var_base" != "/data/yam/var" ] || _var_base="$_yam_root/var"
        [ "$_etc_base" != "/data/yam/etc" ] || _etc_base="$_yam_root/etc"
    fi
    _default_conf="$_etc_base/horohi.soloist"
    _default_data="$_var_base/horohi.soloist"
else
    _default_conf="$BASE_DIR"
    _default_data="$BASE_DIR/data"
fi

CONF_DIR="${SOLOIST_CONF_DIR:-${YAM_CONF_DIR:-$_default_conf}}"
DATA_ROOT="${SOLOIST_DATA_ROOT:-${YAM_DATA_ROOT:-$_default_data}}"
API_CONF="$CONF_DIR/spotify_api.conf"
AUTH_FILE="$DATA_ROOT/spotify_oauth.conf"
CURL_BIN="$BASE_DIR/bin/curl"
[ -x "$CURL_BIN" ] || CURL_BIN="curl"
REDIRECT_URI='http://127.0.0.1:8888/callback'
RESP_FILE="$DATA_ROOT/spotify-library-response.$$"
HEAD_FILE="$DATA_ROOT/spotify-library-headers.$$"

mkdir -p "$DATA_ROOT" || exit 1
trap 'rm -f "$RESP_FILE" "$HEAD_FILE"' EXIT HUP INT TERM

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

if [ -f "$API_CONF" ]; then
    . "$API_CONF"
fi

CURL_OPTS='-sS --connect-timeout 5 --max-time 20'
if [ -n "${SPOTIFY_API_PROXY:-}" ] && valid_api_proxy "$SPOTIFY_API_PROXY"; then
    CURL_OPTS="--proxy $SPOTIFY_API_PROXY $CURL_OPTS"
elif [ -n "${https_proxy:-}${HTTPS_PROXY:-}" ]; then
    :
else
    if [ -f "$BASE_DIR/scripts/spotify-network.sh" ]; then
        _proxy_ip=$(SOLOIST_NET_BASE="$BASE_DIR" SOLOIST_NET_STATE="$DATA_ROOT" \
            sh "$BASE_DIR/scripts/spotify-network.sh" current 2>/dev/null || true)
    elif grep -q '5.175.161.40' /etc/hosts 2>/dev/null; then
        _proxy_ip=5.175.161.40
    else
        _proxy_ip=
    fi
    case "$_proxy_ip" in
        ''|*[!0-9.]*) ;;
        *) CURL_OPTS="--resolve api.spotify.com:443:$_proxy_ip --resolve accounts.spotify.com:443:$_proxy_ip $CURL_OPTS" ;;
    esac
fi

json_string() {
    case "$1" in
        access_token) sed -n 's/.*"access_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$2" | head -n 1 ;;
        refresh_token) sed -n 's/.*"refresh_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$2" | head -n 1 ;;
        error) sed -n 's/.*"error"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$2" | head -n 1 ;;
        expires_in) grep -oE '"expires_in"[[:space:]]*:[[:space:]]*[0-9]+' "$2" | grep -oE '[0-9]+$' | head -n 1 ;;
        scope) sed -n 's/.*"scope"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$2" | head -n 1 ;;
    esac
}

read_auth_value() {
    sed -n "s/^$1=//p" "$AUTH_FILE" 2>/dev/null | head -n 1
}

valid_profile_id() {
    case "${1:-}" in
        ''|*[!A-Za-z0-9._-]*) return 1 ;;
    esac
    [ "${#1}" -le 100 ]
}

save_tokens() {
    _access=$1 _refresh=$2 _expiry=$3 _issued=$4 _scope=$5 _profile_id=${6:-}
    _tmp="$AUTH_FILE.tmp.$$"
    {
        printf 'access_token=%s\n' "$_access"
        printf 'refresh_token=%s\n' "$_refresh"
        printf 'expires_at=%s\n' "$_expiry"
        printf 'authorized_at=%s\n' "$_issued"
        printf 'scope=%s\n' "$_scope"
        ! valid_profile_id "$_profile_id" || printf 'profile_id=%s\n' "$_profile_id"
    } > "$_tmp" || return 1
    chmod 600 "$_tmp" 2>/dev/null || true
    mv -f "$_tmp" "$AUTH_FILE" || { rm -f "$_tmp"; return 1; }
    chmod 600 "$AUTH_FILE" 2>/dev/null || true
}

check_credentials() {
    case "${SPOTIFY_CLIENT_ID:-}" in ''|*[!A-Za-z0-9_-]*)
        echo 'Нет корректного Spotify Client ID. Добавьте его через soloist setup.' >&2; return 1 ;;
    esac
    case "${SPOTIFY_CLIENT_SECRET:-}" in ''|*[!A-Za-z0-9_-]*)
        echo 'Нет корректного Spotify Client Secret. Добавьте его через soloist setup.' >&2; return 1 ;;
    esac
    return 0
}

api_error_tts_code() {
    _code=$1 _default=${2:-net}
    case "$_code" in
        403)
            if [ -f "$RESP_FILE" ] && grep -qi 'unavailable in this country' "$RESP_FILE" 2>/dev/null; then
                printf 'geo\n'
            else
                printf 'oauth\n'
            fi
            ;;
        401) printf 'oauth\n' ;;
        429) printf 'limit\n' ;;
        000|5??) printf 'net\n' ;;
        *) printf '%s\n' "$_default" ;;
    esac
}

refresh_access_token() {
    _TOKEN_ERR_TTS=cfg
    check_credentials || return 1
    _TOKEN_ERR_TTS=oauth
    _refresh=$(read_auth_value refresh_token)
    _issued=$(read_auth_value authorized_at)
    case "$_issued" in ''|*[!0-9]*) _issued=0 ;; esac
    _profile_id=$(read_auth_value profile_id)
    _now=$(date +%s) || { _TOKEN_ERR_TTS=net; return 1; }
    [ -n "$_refresh" ] || { echo 'Нет токена обновления. Запустите soloist auth.' >&2; return 1; }
    _http=$("$CURL_BIN" $CURL_OPTS -D "$HEAD_FILE" -o "$RESP_FILE" -w '%{http_code}' \
        -u "$SPOTIFY_CLIENT_ID:$SPOTIFY_CLIENT_SECRET" \
        --data-urlencode 'grant_type=refresh_token' --data-urlencode "refresh_token=$_refresh" \
        'https://accounts.spotify.com/api/token') || _http=000
    _access=$(json_string access_token "$RESP_FILE")
    if [ "$_http" != 200 ] || [ -z "$_access" ]; then
        _err=$(json_string error "$RESP_FILE")
        if [ "$_http" = 400 ] && [ "$_err" = invalid_grant ]; then
            # The refresh lock is held here, so this cannot delete a newer login.
            rm -f "$AUTH_FILE" || return 1
            _TOKEN_ERR_TTS=oauth
            echo 'Spotify больше не принимает сохранённое разрешение. Запустите soloist auth.' >&2
        else
            _TOKEN_ERR_TTS=$(api_error_tts_code "$_http" oauth)
            echo "Не удалось обновить разрешение Spotify (HTTP $_http)." >&2
        fi
        return 1
    fi
    _new_refresh=$(json_string refresh_token "$RESP_FILE")
    [ -n "$_new_refresh" ] || _new_refresh=$_refresh
    _seconds=$(json_string expires_in "$RESP_FILE")
    case "$_seconds" in ''|*[!0-9]*) _seconds=3600 ;; esac
    _expiry=$((_now + _seconds - 60))
    _scope=$(json_string scope "$RESP_FILE")
    [ -n "$_scope" ] || _scope=$(read_auth_value scope)
    save_tokens "$_access" "$_new_refresh" "$_expiry" "$_issued" "$_scope" "$_profile_id" || return 1
    ACCESS_TOKEN=$_access
}

get_access_token() {
    _TOKEN_ERR_TTS=cfg
    check_credentials || return 1
    _TOKEN_ERR_TTS=oauth
    [ -s "$AUTH_FILE" ] || { echo 'Spotify ещё не подключён. Запустите soloist auth.' >&2; return 1; }
    _expiry=$(read_auth_value expires_at)
    case "$_expiry" in ''|*[!0-9]*) _expiry=0 ;; esac
    _now=$(date +%s) || return 1
    ACCESS_TOKEN=$(read_auth_value access_token)
    if [ -n "$ACCESS_TOKEN" ] && [ "$_now" -lt "$_expiry" ]; then return 0; fi
    _rc=0
    (flock -x 7 || exit 1
     _expiry=$(read_auth_value expires_at)
     case "$_expiry" in ''|*[!0-9]*) _expiry=0 ;; esac
     if [ "$(date +%s)" -ge "$_expiry" ] || [ -z "$(read_auth_value access_token)" ]; then
         refresh_access_token || {
             printf '%s\n' "${_TOKEN_ERR_TTS:-oauth}" > "$AUTH_FILE.err.$$" 2>/dev/null || true
             exit 1
         }
     fi
    ) 7>"$DATA_ROOT/oauth.lock" || _rc=$?
    if [ "$_rc" != 0 ]; then
        if [ -f "$AUTH_FILE.err.$$" ]; then
            _TOKEN_ERR_TTS=$(cat "$AUTH_FILE.err.$$" 2>/dev/null || echo oauth)
            rm -f "$AUTH_FILE.err.$$"
        fi
        return 1
    fi
    ACCESS_TOKEN=$(read_auth_value access_token)
    [ -n "$ACCESS_TOKEN" ]
}

api_request() {
    HTTP_STATUS=$("$CURL_BIN" $CURL_OPTS -D "$HEAD_FILE" -o "$RESP_FILE" -w '%{http_code}' \
        -H "Authorization: Bearer $ACCESS_TOKEN" "$@") || HTTP_STATUS=000
    case "$HTTP_STATUS" in
        2??) return 0 ;;
        401) echo 'Spotify отклонил токен. Запустите soloist auth.' >&2; return 1 ;;
        429) echo 'Spotify просит подождать перед следующим запросом.' >&2; return 1 ;;
        000) printf '[spotify-library] Web API connection failed (HTTP 000)\n' >> "/tmp/soloist-library.log"; echo 'Не удалось подключиться к Spotify API.' >&2; return 1 ;;
        *) printf '[spotify-library] Web API request failed (HTTP %s)\n' "$HTTP_STATUS" >> "/tmp/soloist-library.log"; echo "Spotify API вернул HTTP $HTTP_STATUS." >&2; return 1 ;;
    esac
}

authorize() {
    check_credentials || return 1
    _state=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
    case "$_state" in *[!0-9a-f]*|'') echo 'Не удалось создать защитный код OAuth.' >&2; return 1 ;; esac
    _redirect_encoded='http%3A%2F%2F127.0.0.1%3A8888%2Fcallback'
    printf '\nSpotify OAuth подключение\n'
    printf 'В Spotify Developer Dashboard добавьте Redirect URI:\n  %s\n\n' "$REDIRECT_URI"
    printf 'Откройте эту ссылку в браузере и подтвердите доступ к библиотеке и чтению текущего трека в режиме пульта:\n\n'
    printf 'https://accounts.spotify.com/authorize?client_id=%s&response_type=code&redirect_uri=%s&scope=user-library-modify%%20user-library-read%%20user-read-currently-playing&state=%s&show_dialog=true\n\n' \
        "$SPOTIFY_CLIENT_ID" "$_redirect_encoded" "$_state"
    printf 'После перенаправления на 127.0.0.1 скопируйте весь URL из адресной строки и вставьте сюда.\n'
    printf 'Callback URL: '
    IFS= read -r _callback || return 1
    case "$_callback" in *\?*) ;; *) echo 'В URL не найдена query string от Spotify.' >&2; return 1 ;; esac
    _returned_state=$(printf '%s\n' "$_callback" | sed -n 's/.*[?&]state=\([^&]*\).*/\1/p')
    [ "$_returned_state" = "$_state" ] || { echo 'Проверка state не прошла; OAuth отменён.' >&2; return 1; }
    _code=$(printf '%s\n' "$_callback" | sed -n 's/.*[?&]code=\([^&]*\).*/\1/p')
    [ -n "$_code" ] || { echo 'Spotify не вернул код авторизации; проверьте, что вы разрешили доступ.' >&2; return 1; }
    _http=$("$CURL_BIN" $CURL_OPTS -D "$HEAD_FILE" -o "$RESP_FILE" -w '%{http_code}' \
        -u "$SPOTIFY_CLIENT_ID:$SPOTIFY_CLIENT_SECRET" \
        --data-urlencode 'grant_type=authorization_code' --data-urlencode "code=$_code" \
        --data-urlencode "redirect_uri=$REDIRECT_URI" \
        'https://accounts.spotify.com/api/token') || _http=000
    _access=$(json_string access_token "$RESP_FILE")
    _refresh=$(json_string refresh_token "$RESP_FILE")
    if [ "$_http" != 200 ] || [ -z "$_access" ] || [ -z "$_refresh" ]; then
        echo "Не удалось завершить авторизацию Spotify (HTTP $_http). Проверьте Client ID/Secret и Redirect URI." >&2
        return 1
    fi
    _seconds=$(json_string expires_in "$RESP_FILE")
    case "$_seconds" in ''|*[!0-9]*) _seconds=3600 ;; esac
    _now=$(date +%s) || return 1
    _scope=$(json_string scope "$RESP_FILE")
    [ -n "$_scope" ] || _scope='user-library-modify user-library-read user-read-currently-playing'
    _profile_id=
    ACCESS_TOKEN=$_access
    if api_request 'https://api.spotify.com/v1/me' 2>/dev/null; then
        _profile_id=$(SOLOIST_PROFILE_ID=1 LC_ALL=C awk -f "$BASE_DIR/scripts/spotify-search.awk" "$RESP_FILE" 2>/dev/null || true)
        valid_profile_id "$_profile_id" || _profile_id=
    fi
    (flock -x 7 && save_tokens "$_access" "$_refresh" "$((_now + _seconds - 60))" "$_now" "$_scope" "$_profile_id") 7>"$DATA_ROOT/oauth.lock" || return 1
    printf 'Spotify подключён. Токены сохранены в %s с правами только владельца файла.\n' "$AUTH_FILE"
}

disconnect() {
    (flock -x 7 && rm -f "$AUTH_FILE") 7>"$DATA_ROOT/oauth.lock" || return 1
    printf 'Доступ к библиотеке Spotify отключён.\n'
}

status_cmd() {
    if [ -s "$AUTH_FILE" ]; then
        _pid=$(read_auth_value profile_id)
        if valid_profile_id "$_pid"; then
            printf 'OAuth подключён (профиль: %s)\n' "$_pid"
        else
            printf 'OAuth подключён\n'
        fi
    else
        printf 'OAuth не подключён (запустите: soloist auth)\n'
    fi
}

resolve_current_track() {
    _current_scope=$(read_auth_value scope)
    _current_status=
    _uri=
    case " $_current_scope " in
        *' user-read-currently-playing '*)
            if api_request -G 'https://api.spotify.com/v1/me/player/currently-playing'; then
                _uri=$(SOLOIST_CURRENT_TRACK=1 LC_ALL=C awk -f "$BASE_DIR/scripts/spotify-search.awk" "$RESP_FILE" 2>/dev/null) || _uri=
            fi
            _current_status=$HTTP_STATUS
            ;;
    esac
    if [ -n "$_uri" ]; then
        _source=spotify-account
        return 0
    fi

    # Remote requests require the account's item. An inactive local daemon
    # may still report its last track after playback moved to another device.
    if [ "$REMOTE_MODE" != 1 ]; then
        _now_json=$(request_cli now --json 2>/dev/null) || _now_json=
        _uri=$(printf '%s\n' "$_now_json" |
            SOLOIST_CURRENT_TRACK=local LC_ALL=C awk -f "$BASE_DIR/scripts/spotify-search.awk" 2>/dev/null) || _uri=
        if [ -n "$_uri" ]; then
            _source=soloist
            return 0
        fi
    fi

    request_current || return 1
    case "$_current_status" in
        401|403) signal_tts oauth; echo 'Spotify не разрешил чтение текущего трека. Запустите soloist auth заново.' >&2 ;;
        429) signal_tts limit ;;
        000|5??) signal_tts net ;;
        '') if [ "$REMOTE_MODE" = 1 ]; then
                signal_tts oauth
                echo 'Для чтения трека в режиме пульта выполните soloist auth заново.' >&2
            else
                signal_tts notrack
            fi ;;
        *) signal_tts notrack ;;
    esac
    return 1
}

modify_library_track() {
    _method=$1 _already_re=$2 _already_tts=$3 _already_msg=$4 _done_re=$5 _done_tts=$6 _done_msg=$7 _done_led=${8:-} _log_tag=$9
    get_access_token || { signal_tts "${_TOKEN_ERR_TTS:-oauth}"; return 1; }
    resolve_current_track || return 1
    request_current || return 0
    _track_id=${_uri#spotify:track:}
    printf '[%s] track=%s source=%s\n' "$_log_tag" "$_uri" "$_source" >&2
    if ! api_request -G --data-urlencode "uris=$_uri" 'https://api.spotify.com/v1/me/library/contains'; then
        signal_tts "$(api_error_tts_code "$HTTP_STATUS" net)"
        return 1
    fi
    request_current || return 0
    if grep -Eq "$_already_re" "$RESP_FILE"; then
        signal_tts "$_already_tts"
        printf '%s: %s\n' "$_already_msg" "$_uri"
        return 0
    elif ! grep -Eq "$_done_re" "$RESP_FILE" && ! grep -Eq '^[[:space:]]*\[(true|false)\][[:space:]]*$' "$RESP_FILE"; then
        signal_tts net
        echo 'Spotify вернул неожиданный статус любимого трека.' >&2
        return 1
    fi

    request_current || return 0
    if ! api_request -X "$_method" -H "Content-Length: 0" "https://api.spotify.com/v1/me/library?uris=spotify%3Atrack%3A$_track_id"; then
        signal_tts "$(api_error_tts_code "$HTTP_STATUS" net)"
        return 1
    fi

    # Spotify's library endpoint returns an empty success response. Confirm the
    # membership change before reporting success to the user.
    _confirmed=0
    _attempt=1
    while [ "$_attempt" -le 3 ]; do
        request_current || return 0
        if api_request -G --data-urlencode "uris=$_uri" 'https://api.spotify.com/v1/me/library/contains'; then
            if grep -Eq "$_done_re" "$RESP_FILE"; then
                _confirmed=1
                break
            elif ! grep -Eq '^[[:space:]]*\[(true|false)\][[:space:]]*$' "$RESP_FILE"; then
                signal_tts net
                echo 'Spotify вернул неожиданный статус после обновления библиотеки.' >&2
                return 1
            fi
        else
            signal_tts "$(api_error_tts_code "$HTTP_STATUS" net)"
            return 1
        fi
        [ "$_attempt" -ge 3 ] || sleep 1
        _attempt=$((_attempt + 1))
    done
    if [ "$_confirmed" != 1 ]; then
        echo "[$_log_tag] Spotify accepted the request but did not confirm $_uri state; success TTS suppressed." >&2
        return 1
    fi
    signal_tts "$_done_tts"
    [ -z "$_done_led" ] || signal_led "$_done_led"
    printf '%s: %s\n' "$_done_msg" "$_uri"
}

like_current() {
    modify_library_track \
        PUT \
        '^[[:space:]]*\[[[:space:]]*true[[:space:]]*\][[:space:]]*$' already_liked 'Уже в любимых' \
        '^[[:space:]]*\[[[:space:]]*true[[:space:]]*\][[:space:]]*$' liked 'Добавлен в любимые' \
        play spotify-like
}

unlike_current() {
    modify_library_track \
        DELETE \
        '^[[:space:]]*\[[[:space:]]*false[[:space:]]*\][[:space:]]*$' not_liked 'Уже отсутствует в любимых' \
        '^[[:space:]]*\[[[:space:]]*false[[:space:]]*\][[:space:]]*$' unliked 'Убран из любимых' \
        '' spotify-unlike
}

emit_play_tts() {
    signal_tts "$1"
    _PLAY_TTS_SENT=1
}

play_liked_collection() {
    _PLAY_TTS_SENT=0
    _profile_id=$(read_auth_value profile_id)
    if ! valid_profile_id "$_profile_id"; then
        get_access_token || { emit_play_tts "${_TOKEN_ERR_TTS:-oauth}"; return 1; }
        if ! api_request 'https://api.spotify.com/v1/me'; then
            emit_play_tts "$(api_error_tts_code "$HTTP_STATUS" playerr)"
            return 1
        fi
        _profile_id=$(SOLOIST_PROFILE_ID=1 LC_ALL=C awk -f "$BASE_DIR/scripts/spotify-search.awk" "$RESP_FILE" 2>/dev/null) || {
            emit_play_tts playerr
            return 1
        }
        valid_profile_id "$_profile_id" || { emit_play_tts playerr; return 1; }
        (
            flock -x 7 || exit 0
            [ -s "$AUTH_FILE" ] || exit 0
            save_tokens "$(read_auth_value access_token)" "$(read_auth_value refresh_token)" \
                "$(read_auth_value expires_at)" "$(read_auth_value authorized_at)" \
                "$(read_auth_value scope)" "$_profile_id" || true
        ) 7>"$DATA_ROOT/oauth.lock" 2>/dev/null || true
    fi
    _collection="spotify:user:$_profile_id:collection"
    request_current || return 1
    _dispatch_rc=0
    request_play_context "$START_FIRST" "$REMOTE_MODE" "$_collection" || _dispatch_rc=$?
    install_library_traps
    if [ "$_dispatch_rc" != 0 ]; then
        case "$(request_cli status 2>/dev/null || true)" in
            *'logged in: no'*) emit_play_tts auth ;;
            *)
                if [ "$REMOTE_MODE" = 1 ]; then
                    emit_play_tts nodev
                else
                    emit_play_tts playerr
                fi
                ;;
        esac
        return 1
    fi

    # ctl acknowledges dispatch before Connect switches the playing context.
    _poll=0
    while [ "$_poll" -lt 16 ] && request_current; do
        if _playback=$(request_cli now --json 2>/dev/null) &&
            printf '%s\n' "$_playback" |
                LC_ALL=C awk -v collection="$_collection" -f "$BASE_DIR/scripts/spotify-search.awk"; then
            return 0
        fi
        _poll=$((_poll + 1))
        sleep 0.25
    done
    return 1
}

play_liked() {
    _PLAY_TTS_SENT=0
    [ -s "$AUTH_FILE" ] || { signal_tts oauth; signal_led err; return 1; }
    if play_liked_collection; then
        signal_led play
        return 0
    fi
    request_current || return 0
    [ "$_PLAY_TTS_SENT" = 1 ] || signal_tts playerr
    signal_led err
    return 1
}

signal_tts() {
    [ -n "${STATE_DIR:-}" ] || return 0
    if [ -n "${GENERATION:-}" ]; then request_current || return 0; fi
    _tmp="$STATE_DIR/tts.$$"
    printf '%s\n' "$1" > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$STATE_DIR/tts" 2>/dev/null || rm -f "$_tmp"
}

signal_led() {
    [ -n "${STATE_DIR:-}" ] || return 0
    if [ -n "${GENERATION:-}" ]; then request_current || return 0; fi
    _tmp="$STATE_DIR/led_fx.$$"
    printf '%s\n' "$1" > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$STATE_DIR/led_fx" 2>/dev/null || rm -f "$_tmp"
}

install_library_traps() {
    trap 'request_cleanup; rm -f "$RESP_FILE" "$HEAD_FILE" "$AUTH_FILE.err.$$"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

load_request_state() {
    . "$BASE_DIR/scripts/request_state.sh"
    install_library_traps
}

case "${1:-}" in
    auth)
        authorize
        ;;
    off|disconnect|logout)
        disconnect
        ;;
    status|st)
        status_cmd
        ;;
    play-liked)
        load_request_state
        GENERATION="${2:-$(cat "$STATE_DIR/generation" 2>/dev/null)}"
        REMOTE_MODE="${3:-0}"
        START_FIRST="${4:-0}"
        request_current || exit 0
        play_liked
        ;;
    like-current|unlike-current)
        load_request_state
        GENERATION="${2:-$(cat "$STATE_DIR/generation" 2>/dev/null)}"
        case "${3:-}" in
            0|1) REMOTE_MODE=$3 ;;
            *) REMOTE_MODE=0
               case "$(cat "$STATE_DIR/mode_state" 2>/dev/null)" in remote) REMOTE_MODE=1 ;; esac ;;
        esac
        request_current || exit 0
        if [ "$1" = like-current ]; then like_current; else unlike_current; fi
        ;;
    *)
        echo 'Использование: spotify-library.sh [auth|off|status|play-liked|like-current|unlike-current]' >&2
        exit 2
        ;;
esac
