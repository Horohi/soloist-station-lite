#!/bin/sh
# Optional user-authorized Spotify library actions (likes and saved-track playback).
export PATH="/data/opt/bin:/opt/bin:/bin:/usr/bin:/sbin:/usr/sbin:$PATH"
unset LD_LIBRARY_PATH LD_PRELOAD
umask 077

BASE_DIR="${SOLOIST_BASE_DIR:-}"
if [ -z "$BASE_DIR" ]; then BASE_DIR="$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)"; fi
SOLOIST_BIN="$BASE_DIR/bin/soloist"
CONF_DIR="${SOLOIST_CONF_DIR:-${YAM_CONF_DIR:-$BASE_DIR}}"
DATA_ROOT="${SOLOIST_DATA_ROOT:-${YAM_DATA_ROOT:-$BASE_DIR/data}}"
API_CONF="$CONF_DIR/spotify_api.conf"
AUTH_FILE="$DATA_ROOT/spotify_oauth.conf"
CURL_BIN="$BASE_DIR/bin/curl"
[ -x "$CURL_BIN" ] || CURL_BIN="curl"
REDIRECT_URI='http://127.0.0.1:8888/callback'
RESP_FILE="$DATA_ROOT/spotify-library-response.$$"
HEAD_FILE="$DATA_ROOT/spotify-library-headers.$$"

mkdir -p "$DATA_ROOT" || exit 1
trap 'rm -f "$RESP_FILE" "$HEAD_FILE"' EXIT HUP INT TERM

if [ -f "$API_CONF" ]; then
    . "$API_CONF"
fi

if [ -f "$BASE_DIR/scripts/spotify-network.sh" ]; then
    _proxy_ip=$(SOLOIST_NET_BASE="$BASE_DIR" sh "$BASE_DIR/scripts/spotify-network.sh" current 2>/dev/null || true)
elif grep -q '5.175.161.40' /etc/hosts 2>/dev/null; then
    _proxy_ip=5.175.161.40
else
    _proxy_ip=
fi
CURL_OPTS='-sS --connect-timeout 5 --max-time 20'
case "$_proxy_ip" in
    ''|*[!0-9.]*) ;;
    *) CURL_OPTS="--resolve api.spotify.com:443:$_proxy_ip --resolve accounts.spotify.com:443:$_proxy_ip $CURL_OPTS" ;;
esac

json_string() {
    case "$1" in
        access_token) sed -n 's/.*"access_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$2" | head -n 1 ;;
        refresh_token) sed -n 's/.*"refresh_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$2" | head -n 1 ;;
        error) sed -n 's/.*"error"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$2" | head -n 1 ;;
        expires_in) grep -oE '"expires_in"[[:space:]]*:[[:space:]]*[0-9]+' "$2" | grep -oE '[0-9]+$' | head -n 1 ;;
        scope) sed -n 's/.*"scope"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$2" | head -n 1 ;;
        total) grep -oE '"total"[[:space:]]*:[[:space:]]*[0-9]+' "$2" | grep -oE '[0-9]+$' | head -n 1 ;;
    esac
}

read_auth_value() {
    sed -n "s/^$1=//p" "$AUTH_FILE" 2>/dev/null | head -n 1
}

auth_enabled() {
    case "${SPOTIFY_OAUTH_ENABLED:-off}" in 1|on|yes|true) return 0;; esac
    return 1
}

save_tokens() {
    _access=$1 _refresh=$2 _expiry=$3 _issued=$4 _scope=$5
    _tmp="$AUTH_FILE.tmp.$$"
    {
        printf 'access_token=%s\n' "$_access"
        printf 'refresh_token=%s\n' "$_refresh"
        printf 'expires_at=%s\n' "$_expiry"
        printf 'authorized_at=%s\n' "$_issued"
        printf 'scope=%s\n' "$_scope"
    } > "$_tmp" || return 1
    chmod 600 "$_tmp" 2>/dev/null || true
    mv -f "$_tmp" "$AUTH_FILE" || { rm -f "$_tmp"; return 1; }
    chmod 600 "$AUTH_FILE" 2>/dev/null || true
}

check_credentials() {
    case "${SPOTIFY_CLIENT_ID:-}" in ''|*[!A-Za-z0-9_-]*)
        echo 'Нет корректного Spotify Client ID. Добавьте его через soloist setup.' >&2; return 1;;
    esac
    case "${SPOTIFY_CLIENT_SECRET:-}" in ''|*[!A-Za-z0-9_-]*)
        echo 'Нет корректного Spotify Client Secret. Добавьте его через soloist setup.' >&2; return 1;;
    esac
    return 0
}

check_enabled() {
    auth_enabled || { echo 'Доступ к библиотеке Spotify выключен. Включите его через soloist setup.' >&2; return 1; }
    check_credentials
}

refresh_access_token() {
    check_credentials || return 1
    _refresh=$(read_auth_value refresh_token)
    _issued=$(read_auth_value authorized_at)
    case "$_issued" in ''|*[!0-9]*) _issued=0;; esac
    _now=$(date +%s) || return 1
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
            echo 'Spotify больше не принимает сохранённое разрешение. Запустите soloist auth.' >&2
        else
            echo "Не удалось обновить разрешение Spotify (HTTP $_http)." >&2
        fi
        return 1
    fi
    _new_refresh=$(json_string refresh_token "$RESP_FILE")
    [ -n "$_new_refresh" ] || _new_refresh=$_refresh
    _seconds=$(json_string expires_in "$RESP_FILE")
    case "$_seconds" in ''|*[!0-9]*) _seconds=3600;; esac
    _expiry=$((_now + _seconds - 60))
    _scope=$(json_string scope "$RESP_FILE")
    [ -n "$_scope" ] || _scope=$(read_auth_value scope)
    save_tokens "$_access" "$_new_refresh" "$_expiry" "$_issued" "$_scope" || return 1
    ACCESS_TOKEN=$_access
}

get_access_token() {
    check_enabled || return 1
    [ -f "$AUTH_FILE" ] || { echo 'Spotify ещё не подключён. Запустите soloist auth.' >&2; return 1; }
    _expiry=$(read_auth_value expires_at)
    case "$_expiry" in ''|*[!0-9]*) _expiry=0;; esac
    _now=$(date +%s) || return 1
    ACCESS_TOKEN=$(read_auth_value access_token)
    if [ -n "$ACCESS_TOKEN" ] && [ "$_now" -lt "$_expiry" ]; then return 0; fi
    (flock -x 7 || exit 1
     _expiry=$(read_auth_value expires_at)
     case "$_expiry" in ''|*[!0-9]*) _expiry=0;; esac
     if [ "$(date +%s)" -ge "$_expiry" ] || [ -z "$(read_auth_value access_token)" ]; then
         refresh_access_token || exit 1
     fi
    ) 7>"$DATA_ROOT/oauth.lock" || return 1
    ACCESS_TOKEN=$(read_auth_value access_token)
    [ -n "$ACCESS_TOKEN" ]
}

api_request() {
    HTTP_STATUS=$("$CURL_BIN" $CURL_OPTS -D "$HEAD_FILE" -o "$RESP_FILE" -w '%{http_code}' \
        -H "Authorization: Bearer $ACCESS_TOKEN" "$@") || HTTP_STATUS=000
    case "$HTTP_STATUS" in
        2??) return 0;;
        401) echo 'Spotify отклонил токен. Запустите soloist auth.' >&2; return 1;;
        429) echo 'Spotify просит подождать перед следующим запросом.' >&2; return 1;;
        000) printf '[spotify-library] Web API connection failed (HTTP 000)\n' >> "/tmp/soloist-library.log"; echo 'Не удалось подключиться к Spotify API.' >&2; return 1;;
        *) printf '[spotify-library] Web API request failed (HTTP %s)\n' "$HTTP_STATUS" >> "/tmp/soloist-library.log"; echo "Spotify API вернул HTTP $HTTP_STATUS." >&2; return 1;;
    esac
}

authorize() {
    check_enabled || return 1
    _state=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
    case "$_state" in *[!0-9a-f]*|'') echo 'Не удалось создать защитный код OAuth.' >&2; return 1;; esac
    _redirect_encoded='http%3A%2F%2F127.0.0.1%3A8888%2Fcallback'
    printf '\nSpotify OAuth подключение\n'
    printf 'В Spotify Developer Dashboard добавьте Redirect URI:\n  %s\n\n' "$REDIRECT_URI"
    printf 'Откройте эту ссылку в браузере и подтвердите доступ к библиотеке и чтению текущего трека в режиме пульта:\n\n'
    printf 'https://accounts.spotify.com/authorize?client_id=%s&response_type=code&redirect_uri=%s&scope=user-library-modify%%20user-library-read%%20user-read-currently-playing&state=%s&show_dialog=true\n\n' \
        "$SPOTIFY_CLIENT_ID" "$_redirect_encoded" "$_state"
    printf 'После перенаправления на 127.0.0.1 скопируйте весь URL из адресной строки и вставьте сюда.\n'
    printf 'Callback URL: '
    IFS= read -r _callback || return 1
    case "$_callback" in *\?*) ;; *) echo 'В URL не найдена query string от Spotify.' >&2; return 1;; esac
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
    case "$_seconds" in ''|*[!0-9]*) _seconds=3600;; esac
    _now=$(date +%s) || return 1
    _scope=$(json_string scope "$RESP_FILE")
    [ -n "$_scope" ] || _scope='user-library-modify user-library-read user-read-currently-playing'
    (flock -x 7 && save_tokens "$_access" "$_refresh" "$((_now + _seconds - 60))" "$_now" "$_scope") 7>"$DATA_ROOT/oauth.lock" || return 1
    printf 'Spotify подключён. Токены сохранены в %s с правами только владельца файла.\n' "$AUTH_FILE"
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
        401|403) signal_tts oauth; echo 'Spotify не разрешил чтение текущего трека. Запустите soloist auth заново.' >&2;;
        429) signal_tts limit;;
        000|5??) signal_tts net;;
        '') if [ "$REMOTE_MODE" = 1 ]; then
                signal_tts oauth
                echo 'Для чтения трека в режиме пульта выполните soloist auth заново.' >&2
            else
                signal_tts notrack
            fi;;
        *) signal_tts notrack;;
    esac
    return 1
}

like_current() {
    get_access_token || { signal_tts oauth; return 1; }
    resolve_current_track || return 1
    request_current || return 0
    _track_id=${_uri#spotify:track:}
    if ! api_request -G --data-urlencode "uris=$_uri" 'https://api.spotify.com/v1/me/library/contains'; then
        case "$HTTP_STATUS" in
            401|403) signal_tts oauth;;
            429) signal_tts limit;;
            *) signal_tts net;;
        esac
        return 1
    fi
    request_current || return 0
    if grep -Eq '^[[:space:]]*\[[[:space:]]*true[[:space:]]*\][[:space:]]*$' "$RESP_FILE"; then
        signal_tts already_liked
        printf 'Уже в любимых: %s\n' "$_uri"
        return 0
    elif ! grep -Eq '^[[:space:]]*\[[[:space:]]*false[[:space:]]*\][[:space:]]*$' "$RESP_FILE"; then
        signal_tts net
        echo 'Spotify вернул неожиданный статус любимого трека.' >&2
        return 1
    fi
    request_current || return 0
    printf '[spotify-like] track=%s source=%s\n' "$_uri" "$_source" >&2
    if ! api_request -X PUT "https://api.spotify.com/v1/me/library?uris=spotify%3Atrack%3A$_track_id"; then
        case "$HTTP_STATUS" in
            401|403) signal_tts oauth;;
            429) signal_tts limit;;
            000) signal_tts net;;
            *) signal_tts net;;
        esac
        return 1
    fi

    # Spotify's save endpoint returns an empty success response. Confirm the
    # item is actually in this account's library before reporting success.
    _saved=0
    _attempt=1
    while [ "$_attempt" -le 3 ]; do
        if api_request -G --data-urlencode "uris=$_uri" 'https://api.spotify.com/v1/me/library/contains'; then
            if grep -Eq '^[[:space:]]*\[[[:space:]]*true[[:space:]]*\][[:space:]]*$' "$RESP_FILE"; then
                _saved=1
                break
            fi
        else
            case "$HTTP_STATUS" in
                401|403) signal_tts oauth; return 1;;
                429) signal_tts limit; return 1;;
                000) signal_tts net; return 1;;
            esac
        fi
        [ "$_attempt" -ge 3 ] || sleep 1
        _attempt=$((_attempt + 1))
    done
    if [ "$_saved" != 1 ]; then
        echo "[spotify-like] Spotify accepted the save request but did not confirm $_uri in the library; success TTS suppressed." >&2
        return 1
    fi
    signal_tts liked
    signal_led play
    printf 'Добавлен в любимые: %s\n' "$_uri"
}

unlike_current() {
    get_access_token || { signal_tts oauth; return 1; }
    resolve_current_track || return 1
    request_current || return 0
    _track_id=${_uri#spotify:track:}
    printf '[spotify-unlike] track=%s source=%s\n' "$_uri" "$_source" >&2
    if ! api_request -G --data-urlencode "uris=$_uri" 'https://api.spotify.com/v1/me/library/contains'; then
        case "$HTTP_STATUS" in
            401|403) signal_tts oauth;;
            429) signal_tts limit;;
            *) signal_tts net;;
        esac
        return 1
    fi
    request_current || return 0
    if grep -Eq '^[[:space:]]*\[[[:space:]]*false[[:space:]]*\][[:space:]]*$' "$RESP_FILE"; then
        signal_tts not_liked
        printf 'Уже отсутствует в любимых: %s\n' "$_uri"
        return 0
    elif ! grep -Eq '^[[:space:]]*\[[[:space:]]*true[[:space:]]*\][[:space:]]*$' "$RESP_FILE"; then
        signal_tts net
        echo 'Spotify вернул неожиданный статус любимого трека.' >&2
        return 1
    fi

    request_current || return 0
    if ! api_request -X DELETE "https://api.spotify.com/v1/me/library?uris=spotify%3Atrack%3A$_track_id"; then
        case "$HTTP_STATUS" in
            401|403) signal_tts oauth;;
            429) signal_tts limit;;
            *) signal_tts net;;
        esac
        return 1
    fi

    _removed=0
    _attempt=1
    while [ "$_attempt" -le 3 ]; do
        request_current || return 0
        if api_request -G --data-urlencode "uris=$_uri" 'https://api.spotify.com/v1/me/library/contains'; then
            if grep -Eq '^[[:space:]]*\[[[:space:]]*false[[:space:]]*\][[:space:]]*$' "$RESP_FILE"; then
                _removed=1
                break
            elif ! grep -Eq '^[[:space:]]*\[[[:space:]]*true[[:space:]]*\][[:space:]]*$' "$RESP_FILE"; then
                signal_tts net
                echo 'Spotify вернул неожиданный статус после снятия лайка.' >&2
                return 1
            fi
        else
            case "$HTTP_STATUS" in
                401|403) signal_tts oauth; return 1;;
                429) signal_tts limit; return 1;;
                *) signal_tts net; return 1;;
            esac
        fi
        [ "$_attempt" -ge 3 ] || sleep 1
        _attempt=$((_attempt + 1))
    done
    if [ "$_removed" != 1 ]; then
        echo "[spotify-unlike] Spotify accepted the removal request but did not confirm $_uri was removed." >&2
        return 1
    fi
    signal_tts unliked
    printf 'Убран из любимых: %s\n' "$_uri"
}

play_liked_collection() {
    # Connect can load the collection URI using the logged-in account. The
    # profile ID identifies that collection even when another device is active.
    api_request 'https://api.spotify.com/v1/me' || return 1
    _profile_id=$(SOLOIST_PROFILE_ID=1 LC_ALL=C awk -f "$BASE_DIR/scripts/spotify-search.awk" "$RESP_FILE") || return 1
    _collection="spotify:user:$_profile_id:collection"
    _play_action=play
    [ "$REMOTE_MODE" != 1 ] || _play_action=play-remote
    request_current || return 1
    dispatch_library "$_play_action" "$_collection" || return 1

    # ctl acknowledges dispatch before Connect switches the playing context.
    _poll=0
    while [ "$_poll" -lt 8 ] && request_current; do
        if _playback=$(request_cli now --json) &&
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
    get_access_token || { signal_tts oauth; return 1; }
    if play_liked_collection; then
        signal_led play
        return 0
    fi
    request_current || return 0
    signal_tts playerr
    signal_led err
    return 1
}

signal_tts() {
    [ -n "${STATE_DIR:-}" ] || return 0
    _tmp="$STATE_DIR/tts.$$"
    printf '%s\n' "$1" > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$STATE_DIR/tts" 2>/dev/null || rm -f "$_tmp"
}

signal_led() {
    [ -n "${STATE_DIR:-}" ] || return 0
    _tmp="$STATE_DIR/led_fx.$$"
    printf '%s\n' "$1" > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$STATE_DIR/led_fx" 2>/dev/null || rm -f "$_tmp"
}

install_library_traps() {
    trap 'request_cleanup; rm -f "$RESP_FILE" "$HEAD_FILE"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

dispatch_library() {
    request_dispatch "$@"
    _dispatch_rc=$?
    install_library_traps
    return "$_dispatch_rc"
}

load_request_state() {
    . "$BASE_DIR/scripts/request_state.sh"
    install_library_traps
}

case "${1:-}" in
    auth)
        authorize
        ;;
    play-liked)
        load_request_state
        GENERATION="${2:-$(cat "$STATE_DIR/generation" 2>/dev/null)}"
        REMOTE_MODE="${3:-0}"
        request_current || exit 0
        play_liked
        ;;
    like-current|unlike-current)
        load_request_state
        GENERATION="${2:-$(cat "$STATE_DIR/generation" 2>/dev/null)}"
        case "${3:-}" in
            0|1) REMOTE_MODE=$3;;
            *) REMOTE_MODE=0
               case "$(cat "$STATE_DIR/mode_state" 2>/dev/null)" in remote) REMOTE_MODE=1;; esac;;
        esac
        request_current || exit 0
        if [ "$1" = like-current ]; then like_current; else unlike_current; fi
        ;;
    *)
        echo 'Использование: spotify-library.sh [auth|play-liked|like-current|unlike-current]' >&2
        exit 2
        ;;
esac
