#!/bin/sh
export PATH="/bin:/usr/bin:/sbin:/usr/sbin:$PATH"
unset LD_LIBRARY_PATH LD_PRELOAD

QUEUE=0
REMOTE=0
while [ $# -gt 0 ]; do
    case "${1:-}" in
        --queue) QUEUE=1; shift ;;
        --remote) REMOTE=1; shift ;;
        *) break ;;
    esac
done

QUERY="${1:-}"
if [ -z "$QUERY" ]; then
    exit 0
fi

LOG="/tmp/soloist-search.log"
printf "[search] ===== Incoming query: '%s' =====\n" "$QUERY" >> "$LOG"

# Base directory detection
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
CURL_BIN="$BASE_DIR/bin/curl"
[ -x "$CURL_BIN" ] || CURL_BIN="curl"

if [ -f "$BASE_DIR/scripts/request_state.sh" ]; then
    . "$BASE_DIR/scripts/request_state.sh"
elif [ -f "$BASE_DIR/bin/request_state.sh" ]; then
    . "$BASE_DIR/bin/request_state.sh"
else
    . /data/opt/soloist/scripts/request_state.sh
fi

API_CONF="$YAM_CONF_DIR/spotify_api.conf"
[ -f "$API_CONF" ] || API_CONF="$BASE_DIR/spotify_api.conf"
[ -f "$API_CONF" ] || API_CONF="/data/opt/soloist/spotify_api.conf"
CENSOR_FILE="$YAM_DATA_ROOT/censorship"
[ -f "$CENSOR_FILE" ] || CENSOR_FILE="$BASE_DIR/data/censorship"
[ -f "$CENSOR_FILE" ] || CENSOR_FILE="/data/opt/soloist/data/censorship"
GENERATION="$2"
[ -n "$GENERATION" ] || request_begin || exit 1
request_current || exit 0

signal_led_fx() {
    request_current || return 0
    _fx_tmp="$STATE_DIR/led_fx.$$"
    if printf '%s\n' "$1" > "$_fx_tmp" 2>/dev/null; then
        mv -f "$_fx_tmp" "$STATE_DIR/led_fx" 2>/dev/null || rm -f "$_fx_tmp"
    fi
}

signal_tts() {
    request_current || return 0
    _tts_tmp="$STATE_DIR/tts.$$"
    if printf '%s\n' "$1" > "$_tts_tmp" 2>/dev/null; then
        mv -f "$_tts_tmp" "$STATE_DIR/tts" 2>/dev/null || rm -f "$_tts_tmp"
    fi
}

check_auth_error_tts() {
    _st=$(request_cli status 2>/dev/null || true)
    case "$_st" in
        *'logged in: no'*)
            signal_tts auth
            return 0
            ;;
    esac
    return 1
}

dispatch_play_fx() {
    _rc=0
    if [ "$QUEUE" = 1 ]; then
        request_dispatch add-to-queue "$@" || _rc=$?
    else
        request_play_context "${START_FIRST:-0}" "$REMOTE" "$@" || _rc=$?
    fi
    if [ "$_rc" -eq 0 ]; then
        signal_led_fx play
        if [ "$QUEUE" = 1 ]; then signal_tts queued; fi
    else
        if ! check_auth_error_tts; then
            if [ "$REMOTE" = 1 ]; then
                signal_tts nodev
            elif [ "$QUEUE" = 1 ]; then
                signal_tts queueerr
            elif [ "${START_FIRST:-0}" = 1 ] || [ -n "${PLAYLIST_SHORTCUT:-}" ]; then
                signal_tts playerr
            fi
        fi
        signal_led_fx err
    fi
    return "$_rc"
}

# Normalize whitespace (replaces `xargs`, which chokes on quotes: "Don't Stop Me Now")
squeeze() {
    sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/[[:space:]][[:space:]]*/ /g'
}

# Clean Alice greetings and filler words. Only LEADING fillers (and a trailing "пожалуйста")
# are removed, so titles like "Давай поговорим" or the band "Алиса" survive.
CLEAN=$(printf '%s\n' "$QUERY" | tr '[:upper:]' '[:lower:]' | squeeze | \
    sed -E -e 's/^((алиса,?|давай|пожалуйста)[[:space:]]+)+//' -e 's/[[:space:]]+пожалуйста$//')

# Compatibility path for a bridge binary predating the like-current controller action.
case "$CLEAN" in
    'поставь лайк'*|'поставить лайк'*|'лайкни'*|'поставь сердечко'*|\
    'добавь в любимые'*|'добавь в любимое'*|'добавь в избранное'*|'добавь в понравившиеся'*|\
    'добавь трек в любимые'*|'добавь песню в любимые'*|\
    'добавь текущий трек в любим'*|'добавь текущую песню в любим'*|\
    'добавь этот трек в любим'*|'добавь эту песню в любим'*|\
    'добавь этот трек в избранное'*|'добавь эту песню в избранное'*|\
    'добавь этот трек в понравившиеся'*|'добавь эту песню в понравившиеся'*|\
    'сохрани этот трек'*|'сохрани эту песню'*|'сохрани текущий трек'*|'сохрани текущую песню'*|\
    'мне нравится этот трек'*|'мне нравится эта песня'*|'сердечко этому треку'*|'сердечко этой песне'*)
        exec 8>&-
        exec env SOLOIST_BASE_DIR="$BASE_DIR" SOLOIST_CONF_DIR="$YAM_CONF_DIR" \
            SOLOIST_DATA_ROOT="$YAM_DATA_ROOT" \
            sh "$BASE_DIR/scripts/spotify-library.sh" like-current "$GENERATION" "$REMOTE"
        ;;
esac

# Strip leading action verb
TERM=$(printf '%s\n' "$CLEAN" | sed -E 's/^(включи|поставь|сыграй|запусти|найди|слушать|вруби)[[:space:]]+//' | squeeze)

personal_error() {
    printf '[search] %s; playback unchanged\n' "$1" >> "$LOG"
    signal_led_fx err
    exit 1
}

valid_id() {
    case "$1" in ''|*[!A-Za-z0-9]*) return 1;; esac
    [ "${#1}" -eq 22 ]
}

RADIO=0
START_FIRST=0
PLAYLIST_SHORTCUT=
if [ "$QUEUE" = 0 ]; then
FIRST_TERM=$(printf '%s\n' "$TERM" |
    sed -E 's/[[:space:]]+(с первого трека|с первой песни|с самого начала|с начала|сначала)[.!?]*$//')
PLAYLIST_TERM=${FIRST_TERM#плейлист }
URI=
case "$PLAYLIST_TERM" in
    'любимые треки'|'мои любимые треки'|'понравившиеся треки'|'мне нравится'|'избранное'|'мое избранное'|'моё избранное'|'избранные треки')
        [ "$FIRST_TERM" = "$TERM" ] || START_FIRST=1
        OAUTH_FILE="$YAM_DATA_ROOT/spotify_oauth.conf"
        [ -f "$OAUTH_FILE" ] || OAUTH_FILE="$BASE_DIR/data/spotify_oauth.conf"
        if [ -s "$OAUTH_FILE" ]; then
            exec 8>&-
            exec env SOLOIST_BASE_DIR="$BASE_DIR" SOLOIST_CONF_DIR="$YAM_CONF_DIR" \
                SOLOIST_DATA_ROOT="$YAM_DATA_ROOT" \
                sh "$BASE_DIR/scripts/spotify-library.sh" play-liked "$GENERATION" "$REMOTE" "$START_FIRST"
        fi
        FAVORITES="$YAM_DATA_ROOT/favorites.uri"
        [ -f "$FAVORITES" ] || FAVORITES="$BASE_DIR/data/favorites.uri"
        [ -f "$FAVORITES" ] || personal_error 'Liked Songs not configured (favorites.uri)'
        [ "$(wc -c < "$FAVORITES")" -le 128 ] || personal_error 'Invalid Liked Songs URI'
        URI=$(cat "$FAVORITES") || personal_error 'Could not read Liked Songs URI'
        case "$URI" in
            spotify:playlist:*)
                valid_id "${URI#spotify:playlist:}" || personal_error 'Invalid Liked Songs URI' ;;
            spotify:user:*:collection)
                collection_user=${URI#spotify:user:}
                collection_user=${collection_user%:collection}
                case "$collection_user" in
                    ''|*[!A-Za-z0-9._-]*) personal_error 'Invalid Liked Songs URI' ;;
                esac ;;
            *) personal_error 'Invalid Liked Songs URI' ;;
        esac
        dispatch_play_fx "$URI"
        exit $? ;;
    daylist|'дейлист'|'дэйлист'|'дей лист'|'дневной плейлист'|'мой дейлист')
        [ ! -f "$CENSOR_FILE" ] || personal_error 'Cannot filter explicit tracks in a playlist context'
        PLAYLIST_SHORTCUT=daylist
        [ "$FIRST_TERM" = "$TERM" ] || START_FIRST=1
        dispatch_play_fx 'spotify:playlist:37i9dQZF1EP6YuccBxUcC1'
        exit $? ;;
esac
if [ "$FIRST_TERM" != "$TERM" ]; then
    case "$FIRST_TERM" in
        'плейлист')
            [ ! -f "$CENSOR_FILE" ] || personal_error 'Cannot filter explicit tracks in a playlist context'
            START_FIRST=1
            NOW_STATE=$(request_cli now --json) || personal_error 'Could not read the current Spotify context'
            URI=$(printf '%s\n' "$NOW_STATE" |
                SOLOIST_PLAYLIST_CONTEXT=1 LC_ALL=C awk -f "$BASE_DIR/scripts/spotify-search.awk") ||
                { signal_tts noplaylist; personal_error 'No current Spotify playlist context'; }
            dispatch_play_fx "$URI"
            exit $? ;;
        'плейлист '*)
            START_FIRST=1
            TERM="$FIRST_TERM" ;;
    esac
fi
case "$TERM" in
    'волну'|'радио'|'волну по этому треку'|'волну по текущему треку'|'радио по этому треку'|'радио по текущему треку')
        NOW_STATE=$(request_cli now --json) || { request_report radio now "$?"; signal_led_fx err; exit 1; }
        # shortcut: Soloist emits item.uri first; recheck this shape when upgrading its CLI.
        URI=$(printf '%s\n' "$NOW_STATE" | sed -n 's/.*"item"[[:space:]]*:[[:space:]]*{[[:space:]]*"uri"[[:space:]]*:[[:space:]]*"\(spotify:track:[A-Za-z0-9]*\)".*/\1/p')
        valid_id "${URI#spotify:track:}" || personal_error 'No current track for radio'
        dispatch_play_fx "spotify:station:track:${URI#spotify:track:}"
        exit $?;;
    'волну по'|'радио по') personal_error 'Missing radio seed track';;
    'волну по '*|'радио по '*)
        RADIO=1
        TERM=$(printf '%s\n' "$TERM" | sed -E 's/^(волну|радио) по (треку |песне |песни )?//')
        case "$TERM" in ''|треку|песне|песни) personal_error 'Missing radio seed track';; esac;;
esac
fi

if [ "$QUEUE" = 0 ] && [ "$RADIO" = 0 ] && [ -f "$BASE_DIR/scripts/spotify-release.sh" ]; then
    . "$BASE_DIR/scripts/spotify-release.sh"
    release_parse "$TERM"
fi

# Detect search type hint from the FIRST word only ("песню Группа крови" is a track, not an artist)
TYPE="track"
EXPLICIT_TYPE=0
ARTIST=""
ALLOW_GENERIC=0
case "$TERM" in
    "плейлист")
        personal_error 'Missing playlist name' ;;
    "плейлист "*)
        [ "$RADIO" = 0 ] || personal_error 'Radio needs a track name'
        TYPE="playlist"; EXPLICIT_TYPE=1; TERM="${TERM#* }" ;;
    "альбом "*)
        TYPE="album"; EXPLICIT_TYPE=1; TERM="${TERM#* }" ;;
    "группу "*|"группа "*|"исполнителя "*|"исполнитель "*|"артиста "*|"артист "*|"певца "*|"певицу "*)
        TYPE="artist"; EXPLICIT_TYPE=1; TERM="${TERM#* }" ;;
    "песню "*|"песня "*|"трек "*)
        TYPE="track"; EXPLICIT_TYPE=1; TERM="${TERM#* }" ;;
esac
queue_artist=off
if [ "$QUEUE" = 1 ]; then
    if [ "$TYPE" = artist ]; then
        queue_artist=required
    elif [ "$EXPLICIT_TYPE" = 0 ]; then
        queue_artist=fallback
    fi
fi
if [ "$RADIO" = 1 ] || [ "$QUEUE" = 1 ]; then
    TYPE=track
fi
[ "$QUEUE" = 0 ] || [ -n "$TERM" ] || personal_error 'Missing queue track query'
if [ "$TYPE" = track ] && { [ "$EXPLICIT_TYPE" = 1 ] || [ "$RADIO" = 1 ]; }; then
    case "$TERM" in
        *' исполнителя '*)
            ARTIST=${TERM#* исполнителя }
            TERM=${TERM%% исполнителя *}
            ;;
        *' группы '*)
            ARTIST=${TERM#* группы }
            TERM=${TERM%% группы *}
            ;;
    esac
fi

if [ -n "${RELEASE_GROUP:-}" ]; then
    TYPE=album
    EXPLICIT_TYPE=1
fi

echo "[search] Cleaned search term: '$TERM' (preferred type: $TYPE)" >> "$LOG"

# If search term is empty or generic 'музыку' -> resume or play default
if [ "$QUEUE" = 0 ] && [ "$RADIO" = 0 ] && [ "$EXPLICIT_TYPE" = 0 ] &&
   { [ -z "$TERM" ] || [ "$TERM" = "музыку" ] || [ "$TERM" = "что-нибудь" ]; }; then
    if [ "$REMOTE" = 1 ]; then
        echo "[search] Generic remote resume request..." >> "$LOG"
        dispatch_play_fx
        exit $?
    fi
    echo "[search] Generic play request, resuming..." >> "$LOG"
    request_dispatch play || { check_auth_error_tts; signal_led_fx err; exit 1; }
    _resume_tries=0
    while [ "$_resume_tries" -lt 8 ]; do
        sleep 0.3
        request_current || exit 0
        NOW_STATE=$(request_cli now) || { request_report play now "$?"; signal_led_fx err; exit 1; }
        if printf '%s\n' "$NOW_STATE" | grep -qiE 'playing|buffering' && ! printf '%s\n' "$NOW_STATE" | grep -qi 'nothing'; then
            exit 0
        fi
        _resume_tries=$((_resume_tries + 1))
    done
    # If device is active with a loaded track still transitioning, do not clobber it with 'top hits'
    NOW_JSON=$(request_cli now --json 2>/dev/null || true)
    if printf '%s' "$NOW_JSON" | grep -q '"is_active":true' && printf '%s' "$NOW_JSON" | grep -q '"uri":"spotify:track:'; then
        exit 0
    fi
    # If nothing was playing, fall through and search popular hits
    TERM="top hits"
    TYPE="track"
    ALLOW_GENERIC=1
    echo "[search] Nothing was active, searching '$TERM'..." >> "$LOG"
fi

# The catalog search cannot guarantee the contents of a full context.
CENSORSHIP=0
if [ -f "$CENSOR_FILE" ]; then
    CENSORSHIP=1
    echo "[search] Censorship filter ACTIVE (filtering explicit tracks)" >> "$LOG"
    case "$TYPE" in
        playlist) personal_error 'Cannot filter explicit tracks in a playlist context' ;;
        album|artist) personal_error 'Cannot filter explicit tracks in an album or artist context' ;;
    esac
fi

# Spotify API Configuration
if [ ! -f "$API_CONF" ]; then
    echo "[search] Missing API configuration; playback unchanged" >> "$LOG"
    signal_tts cfg
    signal_led_fx err
    exit 1
fi

. "$API_CONF"
if [ -z "$SPOTIFY_CLIENT_ID" ] || [ -z "$SPOTIFY_CLIENT_SECRET" ]; then
    echo "[search] Spotify API keys not set in $API_CONF" >> "$LOG"
    signal_tts cfg
    signal_led_fx err
    exit 1
fi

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

API_PROXY=""
if [ -n "${SPOTIFY_API_PROXY:-}" ]; then
    if valid_api_proxy "$SPOTIFY_API_PROXY"; then
        API_PROXY="$SPOTIFY_API_PROXY"
    else
        echo "[search] Ignoring invalid SPOTIFY_API_PROXY value" >> "$LOG"
    fi
fi

CURL_OPTS="-sS --connect-timeout 5 --max-time 15"
_network_helper="$BASE_DIR/scripts/spotify-network.sh"
if [ -n "${SOLOIST_NET_CONF:-}" ]; then
    NET_CONF="$SOLOIST_NET_CONF"
elif [ -f "$YAM_CONF_DIR/spotify-network.conf" ]; then
    NET_CONF="$YAM_CONF_DIR/spotify-network.conf"
else
    NET_CONF="$BASE_DIR/spotify-network.conf"
fi
NET_STATE="${SOLOIST_NET_STATE:-$YAM_DATA_ROOT}"
NET_LOG="${SOLOIST_NET_LOG:-/tmp/soloist-network.log}"
if [ -n "$API_PROXY" ]; then
    CURL_OPTS="--proxy $API_PROXY $CURL_OPTS"
elif [ -n "${https_proxy:-}${HTTPS_PROXY:-}" ]; then
    :
else
    _proxy_ip=""
    if [ -f "$_network_helper" ]; then
        _proxy_ip=$(SOLOIST_NET_BASE="$BASE_DIR" sh "$_network_helper" current 2>/dev/null || true)
    elif grep -q "5.175.161.40" /etc/hosts 2>/dev/null; then
        _proxy_ip=5.175.161.40
    fi
    case "$_proxy_ip" in
        ''|*[!0-9.]*) ;;
        *) CURL_OPTS="--resolve api.spotify.com:443:$_proxy_ip --resolve accounts.spotify.com:443:$_proxy_ip $CURL_OPTS" ;;
    esac
fi

trigger_network_check() {
    [ -z "$API_PROXY" ] && [ -z "${https_proxy:-}${HTTPS_PROXY:-}" ] || return 0
    [ -f "$_network_helper" ] || return 0
    [ -f "$NET_CONF" ] || return 0
    grep -qE '^SOLOIST_NETWORK_MODE="?auto"?$' "$NET_CONF" 2>/dev/null || return 0
    _nc_now=$(date +%s 2>/dev/null || echo 0)
    _nc_last=$(cat "$STATE_DIR/net_check_at" 2>/dev/null || echo 0)
    case "$_nc_now" in ''|*[!0-9]*) _nc_now=0;; esac
    case "$_nc_last" in ''|*[!0-9]*) _nc_last=0;; esac
    _nc_cd="${SOLOIST_NET_TRIGGER_COOLDOWN:-30}"
    case "$_nc_cd" in ''|*[!0-9]*) _nc_cd=30;; esac
    if [ "$_nc_now" -gt 0 ] && [ "$_nc_last" -gt 0 ] && [ "$_nc_now" -ge "$_nc_last" ] && [ $((_nc_now - _nc_last)) -lt "$_nc_cd" ]; then
        return 0
    fi
    [ "$_nc_now" -le 0 ] || printf '%s\n' "$_nc_now" > "$STATE_DIR/net_check_at" 2>/dev/null || true
    (
        trap - EXIT HUP INT TERM
        exec 8>&- 9>&-
        umask 022
        SOLOIST_NET_BASE="$BASE_DIR" \
        SOLOIST_NET_STATE="$NET_STATE" \
        SOLOIST_NET_CONF="$NET_CONF" \
        exec sh "$_network_helper" check >> "$NET_LOG" 2>&1
    ) </dev/null >/dev/null 2>&1 &
}

# A separate API lock serializes token refresh and cooldown without blocking pause.
exec 9>"$STATE_DIR/api.lock"
request_lock 9 600 || exit 1
request_current || exit 0

api_request() {
    request_current || return 1
    NOW=$(date +%s) || return 1
    UNTIL=$(cat "$STATE_DIR/cooldown" 2>/dev/null)
    case "$UNTIL" in ''|*[!0-9]*) UNTIL=0;; esac
    if [ "$NOW" -lt "$UNTIL" ]; then
        echo "[search] Spotify cooldown active; request discarded" >> "$LOG"
        signal_tts limit
        return 1
    fi
    HTTP_STATUS=$("$CURL_BIN" $CURL_OPTS -D "$STATE_DIR/headers.$$" -o "$STATE_DIR/body.$$" -w '%{http_code}' "$@") || {
        echo "[search] HTTP transport failed; playback unchanged" >> "$LOG"
        signal_tts net
        trigger_network_check
        return 1
    }
    if [ "$HTTP_STATUS" = 429 ]; then
        NOW=$(date +%s) || return 1
        RETRY=$(awk 'tolower($1)=="retry-after:" {gsub(/\r/,"",$2); value=$2}
            END {if(value ~ /^[0-9]+$/ && length(value)<=9) printf "%.0f",value+0; else print 60}' "$STATE_DIR/headers.$$")
        printf '%s\n' "$((NOW + RETRY))" > "$STATE_DIR/cooldown"
        signal_tts limit
    fi
    case "$HTTP_STATUS" in
        2??)
            if grep -qE '"error"[[:space:]]*:' "$STATE_DIR/body.$$"; then
                echo "[search] API error body; playback unchanged" >> "$LOG"
                return 1
            fi
            cat "$STATE_DIR/body.$$";;
        400|401)
            [ "$HTTP_STATUS" != 401 ] || rm -f "$STATE_DIR/token" "$STATE_DIR/token_exp"
            echo "[search] HTTP $HTTP_STATUS; playback unchanged" >> "$LOG"
            return 2;;
        403|5??)
            if [ "$HTTP_STATUS" = 403 ] && grep -qi 'unavailable in this country' "$STATE_DIR/body.$$" 2>/dev/null; then
                echo "[search] HTTP 403 (Spotify is unavailable in this country); playback unchanged" >> "$LOG"
                signal_tts geo
            else
                echo "[search] HTTP $HTTP_STATUS; playback unchanged" >> "$LOG"
                signal_tts net
            fi
            trigger_network_check
            return 1;;
        *)
            echo "[search] HTTP $HTTP_STATUS; playback unchanged" >> "$LOG"
            return 1;;
    esac
}

# The cache is read only after taking the API lock; racing workers share one refresh.
NOW=$(date +%s) || exit 1
EXP=$(cat "$STATE_DIR/token_exp" 2>/dev/null)
case "$EXP" in ''|*[!0-9]*) EXP=0;; esac
TOKEN=""
[ "$NOW" -ge "$EXP" ] || TOKEN=$(cat "$STATE_DIR/token" 2>/dev/null)
if [ -z "$TOKEN" ]; then
    _arc=0
    AUTH_RESP=$(api_request -X POST "https://accounts.spotify.com/api/token" \
        -H "Content-Type: application/x-www-form-urlencoded" \
        --data-urlencode "grant_type=client_credentials" \
        --data-urlencode "client_id=$SPOTIFY_CLIENT_ID" \
        --data-urlencode "client_secret=$SPOTIFY_CLIENT_SECRET") || _arc=$?
    if [ "$_arc" -ne 0 ]; then
        [ "$_arc" -ne 2 ] || signal_tts cfg
        signal_led_fx err
        exit 1
    fi
    TOKEN=$(printf '%s' "$AUTH_RESP" | sed -n 's/.*"access_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    case "$TOKEN" in ''|*[!A-Za-z0-9._~+/=-]*)
        echo "[search] Invalid token response; playback unchanged" >> "$LOG"; signal_led_fx err; exit 1;;
    esac
    EXPIRES=$(printf '%s' "$AUTH_RESP" | grep -oE '"expires_in"[[:space:]]*:[[:space:]]*[0-9]+' | grep -oE '[0-9]+$' |
        awk '{value=$0+0} END {if(value>0 && value<=86400) printf "%.0f",value; else print 3600}')
    [ "$EXPIRES" -gt 60 ] && EXPIRES=$((EXPIRES - 60))
    printf '%s\n' "$TOKEN" > "$STATE_DIR/token"
    printf '%s\n' "$((NOW + EXPIRES))" > "$STATE_DIR/token_exp"
fi
request_current || exit 0

echo "[search] Querying Spotify API: term='$TERM', type='$TYPE'..." >> "$LOG"

MARKET=$(printf '%s' "${SPOTIFY_MARKET:-}" | LC_ALL=C tr '[:lower:]' '[:upper:]')
case "$MARKET" in
    [A-Z][A-Z]) ;;
    *) MARKET="" ;;
esac

search_catalog() {
    query=$1
    types=$2
    contexts=$3
    set -- -G --compressed --max-time 40 --max-filesize 524288 --data-urlencode "q=$query" --data-urlencode "type=$types" --data-urlencode 'limit=10'
    if [ -n "$MARKET" ]; then
        set -- "$@" --data-urlencode "market=$MARKET"
    fi
    response=$(api_request "$@" -H "Authorization: Bearer $TOKEN" 'https://api.spotify.com/v1/search') ||
        return 1
    request_current || return 1
    printf '%s' "$response" |
        LC_ALL=C SOLOIST_SEARCH_TERM="$TERM" SOLOIST_SEARCH_ARTIST="$ARTIST" \
            awk -v queue_artist="$queue_artist" -v type="$TYPE" -v contexts="$contexts" -v censor="$CENSORSHIP" \
            -v allow_generic="$ALLOW_GENERIC" -f "$BASE_DIR/scripts/spotify-search.awk"
}

if [ -n "${RELEASE_GROUP:-}" ]; then
    URI=$(release_resolve) || personal_error 'No verified release for this artist'
    flock -u 9
    request_current || exit 0
    dispatch_play_fx "$URI"
    exit $?
fi

CONTEXTS=0
TYPES=$TYPE
if [ "$QUEUE" = 0 ] && [ "$EXPLICIT_TYPE" = 0 ] && [ "$RADIO" = 0 ] && [ "$CENSORSHIP" = 0 ] &&
   [ "$ALLOW_GENERIC" = 0 ] && [ -z "$ARTIST" ]; then
    CONTEXTS=1
    TYPES=track,artist,album
fi

SEARCH_QUERY=$TERM
if [ -n "$ARTIST" ]; then
    case "$TERM$ARTIST" in
        *'"'*) SEARCH_QUERY="$TERM $ARTIST" ;;
        *) SEARCH_QUERY="track:\"$TERM\" artist:\"$ARTIST\"" ;;
    esac
fi
URI=$(search_catalog "$SEARCH_QUERY" "$TYPES" "$CONTEXTS") || { signal_led_fx err; exit 1; }
if [ -z "$URI" ] && [ -n "$ARTIST" ] && [ "$SEARCH_QUERY" != "$TERM $ARTIST" ]; then
    URI=$(search_catalog "$TERM $ARTIST" "$TYPES" "$CONTEXTS") || { signal_led_fx err; exit 1; }
fi
if [ -z "$URI" ]; then
    COMPACT_NUM_QUERY=$(printf '%s\n' "$SEARCH_QUERY" | LC_ALL=C awk '{
        out = ""
        n = length($0)
        for (i = 1; i <= n; i++) {
            c = substr($0, i, 1)
            if (c == " " && i > 1 && i < n && substr($0, i - 1, 1) ~ /^[0-9]$/ && substr($0, i + 1, 1) ~ /^[0-9]$/) continue
            out = out c
        }
        print out
    }')
    if [ -n "$COMPACT_NUM_QUERY" ] && [ "$COMPACT_NUM_QUERY" != "$SEARCH_QUERY" ]; then
        URI=$(search_catalog "$COMPACT_NUM_QUERY" "$TYPES" "$CONTEXTS") || { signal_led_fx err; exit 1; }
    fi
fi

flock -u 9
if [ "$RADIO" = 1 ]; then
    case "$URI" in spotify:track:*) valid_id "${URI#spotify:track:}" || personal_error 'No usable radio seed track';;
        *) personal_error 'No usable radio seed track';; esac
    # shortcut: station URIs work with the bundled Soloist; recheck after player upgrades.
    URI="spotify:station:track:${URI#spotify:track:}"
fi
if [ -n "$URI" ]; then
    echo "[search] Found a catalog URI; checking current request before playback" >> "$LOG"
    dispatch_play_fx "$URI"
    exit $?
else
    [ "$TYPE" != playlist ] || personal_error 'Playlist name not found or ambiguous'
    echo "[search] No usable match; playback unchanged" >> "$LOG"
    if [ "$QUEUE" = 1 ]; then signal_tts queuenomatch; fi
    signal_led_fx err
    exit 1
fi
