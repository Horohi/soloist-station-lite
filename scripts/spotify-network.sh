#!/bin/sh
# Spotify-only SNI proxy selection. Never changes the system DNS resolver.
set -u
export PATH="/bin:/usr/bin:/sbin:/usr/sbin:$PATH"
unset LD_LIBRARY_PATH LD_PRELOAD

BASE_DIR="${SOLOIST_NET_BASE:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}"
STATE_DIR="${SOLOIST_NET_STATE:-$BASE_DIR/data}"
CONF_FILE="${SOLOIST_NET_CONF:-$BASE_DIR/spotify-network.conf}"
HOSTS_FILE="${SOLOIST_HOSTS_FILE:-/etc/hosts}"
CURL_BIN="${SOLOIST_NET_CURL:-$BASE_DIR/bin/curl}"
[ -x "$CURL_BIN" ] || CURL_BIN=curl
BEGIN='# BEGIN SOLOIST SPOTIFY PROXY'
END='# END SOLOIST SPOTIFY PROXY'
CANDIDATES="${SOLOIST_NET_CANDIDATES:-5.175.161.40 107.175.76.134 192.255.159.240 192.255.159.241 192.3.233.253 193.233.112.67 193.233.112.88 5.175.161.3 37.221.93.141 37.221.93.128 45.13.237.213 31.25.239.132 143.20.64.192 193.233.112.68 159.194.200.33 37.230.192.51 217.144.190.216 109.120.187.249 179.236.130.10 179.236.130.11 91.218.247.249 164.5.224.81 179.254.166.171 143.20.64.55 31.58.216.201 91.108.243.78 178.18.158.197 153.80.200.170 45.15.184.29 31.31.207.68}"

API_CONF="${SOLOIST_NET_API_CONF:-}"
if [ -z "$API_CONF" ]; then
    _conf_dir=$(dirname "$CONF_FILE" 2>/dev/null || true)
    if [ -n "$_conf_dir" ] && [ -f "$_conf_dir/spotify_api.conf" ]; then
        API_CONF="$_conf_dir/spotify_api.conf"
    elif [ -f "$BASE_DIR/spotify_api.conf" ]; then
        API_CONF="$BASE_DIR/spotify_api.conf"
    else
        case "$BASE_DIR" in
            */pkgs/horohi/soloist/*/share/horohi.soloist)
                _yr="${BASE_DIR%/pkgs/horohi/soloist/*/share/horohi.soloist}"
                [ -f "${YAM_ETC:-$_yr/etc}/horohi.soloist/spotify_api.conf" ] &&
                    API_CONF="${YAM_ETC:-$_yr/etc}/horohi.soloist/spotify_api.conf"
                ;;
            */share/horohi.soloist)
                _yr="${BASE_DIR%/share/horohi.soloist}"
                [ -f "${YAM_ETC:-$_yr/etc}/horohi.soloist/spotify_api.conf" ] &&
                    API_CONF="${YAM_ETC:-$_yr/etc}/horohi.soloist/spotify_api.conf"
                ;;
        esac
    fi
fi

read_api_conf_kv() {
    [ -r "$API_CONF" ] || return 0
    LC_ALL=C awk -v key="$1" '
        $0 ~ "^[ \t]*(export[ \t]+)?" key "=" {
            v = substr($0, index($0, "=") + 1)
            sub(/[ \t]*#.*$/, "", v)
            gsub(/^[ \t]+|[ \t\r]+$/, "", v)
            if ((v ~ /^".*"$/ || v ~ /^\047.*\047$/) && length(v) >= 2)
                v = substr(v, 2, length(v) - 2)
            val = v
        }
        END { if (val != "") print val }
    ' "$API_CONF" 2>/dev/null || true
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
        *://*:*@*|*://*@*) printf '%s://***@%s' "${1%%://*}" "${1#*@}" ;;
        *) printf '%s' "$1" ;;
    esac
}

API_CLIENT_ID=$(read_api_conf_kv SPOTIFY_CLIENT_ID)
API_CLIENT_SECRET=$(read_api_conf_kv SPOTIFY_CLIENT_SECRET)
API_PROXY=$(read_api_conf_kv SPOTIFY_API_PROXY)
valid_api_proxy "$API_PROXY" || API_PROXY=""
if [ -z "$API_PROXY" ]; then
    _env_proxy=$(read_api_conf_kv https_proxy)
    [ -n "$_env_proxy" ] || _env_proxy=$(read_api_conf_kv HTTPS_PROXY)
    valid_api_proxy "$_env_proxy" && API_PROXY="$_env_proxy" || true
fi
_SEARCH_TOKEN=""

valid_ip() {
    printf '%s\n' "$1" | awk -F. 'NF != 4 { exit 1 } {for (i=1; i<=4; i++) if ($i !~ /^[0-9]+$/ || $i > 255) exit 1}'
}

probe_endpoint() {
    ip=${1:-}
    host=$2
    url=$3
    expected=$4
    if [ -n "$ip" ]; then
        valid_ip "$ip" || return 1
        status=$("$CURL_BIN" --noproxy '*' -sS -o /dev/null --connect-timeout 2 --max-time 4 \
            --resolve "$host:443:$ip" -w '%{http_code}' "$url" 2>/dev/null) || return 1
    else
        status=$("$CURL_BIN" --noproxy '*' -sS -o /dev/null --connect-timeout 2 --max-time 4 \
            -w '%{http_code}' "$url" 2>/dev/null) || return 1
    fi
    case "$expected" in
        *"|$status|"*) return 0 ;;
        *) return 1 ;;
    esac
}

read_dns_server() {
    awk '/^[[:space:]]*nameserver[[:space:]]+([0-9]+\.){3}[0-9]+([[:space:]]|$)/ {
        print $2
        exit
    }' "${SOLOIST_RESOLV_CONF:-/etc/resolv.conf}" 2>/dev/null
}

resolve_direct_ip() {
    _host=$1
    _exclude=${2:-}
    _nslookup="${SOLOIST_NET_NSLOOKUP:-nslookup}"
    _dns=$(read_dns_server)
    if [ -n "$_dns" ]; then
        _out=$("$_nslookup" "$_host" "$_dns" 2>/dev/null || true)
    else
        _out=$("$_nslookup" "$_host" 2>/dev/null || true)
    fi
    printf '%s\n' "$_out" | awk -v excl="$_exclude" '
        function is_ipv4(s,   a, n, i) {
            n = split(s, a, ".")
            if (n != 4) return 0
            for (i = 1; i <= 4; i++) if (a[i] !~ /^[0-9]+$/ || a[i] + 0 > 255) return 0
            return 1
        }
        /^Name:/ { in_ans = 1; next }
        in_ans && /^Address(es)?([[:space:]]+[0-9]+)?:/ {
            for (i = 2; i <= NF; i++) {
                cand = $i
                sub(/[:#][0-9]+$/, "", cand)
                if (is_ipv4(cand) && cand != excl) {
                    print cand
                    exit 0
                }
            }
        }
    '
}

probe_search_catalog() {
    _acc_ip=${1:-}
    _api_ip=${2:-}
    [ -n "$API_CLIENT_ID" ] && [ -n "$API_CLIENT_SECRET" ] || return 0
    [ -z "$API_PROXY" ] || return 0
    _net_tmp="${TMPDIR:-/tmp}/soloist-net-probe.$$"
    if [ -z "$_SEARCH_TOKEN" ]; then
        if [ -n "$_acc_ip" ]; then
            valid_ip "$_acc_ip" || return 1
            _tok_code=$("$CURL_BIN" --noproxy '*' -sS -o "$_net_tmp" --connect-timeout 2 --max-time 4 \
                --resolve "accounts.spotify.com:443:$_acc_ip" \
                -w '%{http_code}' -X POST \
                -H 'Content-Type: application/x-www-form-urlencoded' \
                --data-urlencode 'grant_type=client_credentials' \
                --data-urlencode "client_id=$API_CLIENT_ID" \
                --data-urlencode "client_secret=$API_CLIENT_SECRET" \
                'https://accounts.spotify.com/api/token' 2>/dev/null) || { rm -f "$_net_tmp"; return 1; }
        else
            _tok_code=$("$CURL_BIN" --noproxy '*' -sS -o "$_net_tmp" --connect-timeout 2 --max-time 4 \
                -w '%{http_code}' -X POST \
                -H 'Content-Type: application/x-www-form-urlencoded' \
                --data-urlencode 'grant_type=client_credentials' \
                --data-urlencode "client_id=$API_CLIENT_ID" \
                --data-urlencode "client_secret=$API_CLIENT_SECRET" \
                'https://accounts.spotify.com/api/token' 2>/dev/null) || { rm -f "$_net_tmp"; return 1; }
        fi
        case "$_tok_code" in
            200)
                _SEARCH_TOKEN=$(sed -n 's/.*"access_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_net_tmp" 2>/dev/null | head -n 1)
                rm -f "$_net_tmp"
                case "$_SEARCH_TOKEN" in
                    ''|*[!A-Za-z0-9._~+/=-]*) _SEARCH_TOKEN=""; return 0 ;;
                esac
                ;;
            403|5??|000|'')
                rm -f "$_net_tmp"
                return 1
                ;;
            *)
                rm -f "$_net_tmp"
                return 0
                ;;
        esac
    fi
    if [ -n "$_api_ip" ]; then
        valid_ip "$_api_ip" || return 1
        _srch_code=$("$CURL_BIN" --noproxy '*' -sS -o "$_net_tmp" --connect-timeout 2 --max-time 4 \
            --resolve "api.spotify.com:443:$_api_ip" \
            -w '%{http_code}' -H "Authorization: Bearer $_SEARCH_TOKEN" \
            'https://api.spotify.com/v1/search?q=a&type=track&limit=1' 2>/dev/null) || { rm -f "$_net_tmp"; return 1; }
    else
        _srch_code=$("$CURL_BIN" --noproxy '*' -sS -o "$_net_tmp" --connect-timeout 2 --max-time 4 \
            -w '%{http_code}' -H "Authorization: Bearer $_SEARCH_TOKEN" \
            'https://api.spotify.com/v1/search?q=a&type=track&limit=1' 2>/dev/null) || { rm -f "$_net_tmp"; return 1; }
    fi
    rm -f "$_net_tmp"
    case "$_srch_code" in
        200|429) return 0 ;;
        403)
            echo "[network] Spotify catalog search blocked (HTTP 403) via ${_api_ip:-direct}" >&2
            return 1
            ;;
        *) return 1 ;;
    esac
}

probe_direct() {
    _exclude=${1:-}
    if [ "$HOSTS_FILE" != /etc/hosts ] && [ -z "${SOLOIST_RESOLV_CONF:-}" ] && [ "${SOLOIST_NET_RESOLVE_DIRECT:-0}" != 1 ]; then
        probe
        return $?
    fi
    _ip_api=$(resolve_direct_ip api.spotify.com "$_exclude")
    _ip_acc=$(resolve_direct_ip accounts.spotify.com "$_exclude")
    _ip_spc=$(resolve_direct_ip spclient.wg.spotify.com "$_exclude")
    [ -n "$_ip_api" ] && [ -n "$_ip_acc" ] && [ -n "$_ip_spc" ] || return 1
    probe_endpoint "$_ip_api" api.spotify.com 'https://api.spotify.com/v1/me' '|200|401|' &&
    probe_endpoint "$_ip_acc" accounts.spotify.com 'https://accounts.spotify.com/api/token' '|200|400|401|405|' &&
    probe_endpoint "$_ip_spc" spclient.wg.spotify.com 'https://spclient.wg.spotify.com/' '|200|401|404|' &&
    probe_search_catalog "$_ip_acc" "$_ip_api"
}

probe() {
    ip=${1:-}
    probe_endpoint "$ip" api.spotify.com 'https://api.spotify.com/v1/me' '|200|401|' &&
    probe_endpoint "$ip" accounts.spotify.com 'https://accounts.spotify.com/api/token' '|200|400|401|405|' &&
    probe_endpoint "$ip" spclient.wg.spotify.com 'https://spclient.wg.spotify.com/' '|200|401|404|' &&
    probe_search_catalog "$ip" "$ip"
}

current_ip() {
    awk -v begin="$BEGIN" -v end="$END" '
        $0==begin {managed=1; next} $0==end {managed=0; next}
        /^# Spotify SNI Proxy \(Bypass 403 geoblock\)$/ {legacy=1; next}
        (managed || (legacy && $1=="5.175.161.40")) && $2=="api.spotify.com" {print $1; exit}
    ' "$HOSTS_FILE" 2>/dev/null
}

read_mode() {
    sed -n 's/^SOLOIST_NETWORK_MODE="\{0,1\}\([a-z]*\)"\{0,1\}$/\1/p' "$CONF_FILE" 2>/dev/null | head -n 1
}

write_hosts() {
    selected=${1:-}
    [ -z "$selected" ] || valid_ip "$selected" || return 1
    [ -f "$HOSTS_FILE" ] || return 1
    remounted=0
    if [ "$HOSTS_FILE" = /etc/hosts ] && [ "${SOLOIST_NET_ROOT_WRITABLE:-0}" != 1 ]; then
        root_mode=$(awk '$2=="/" {print "," $4 ","; exit}' /proc/mounts)
        case "$root_mode" in *,ro,*) mount -o remount,rw / 2>/dev/null && remounted=1 || true;; esac
    fi
    if [ "$remounted" = 1 ]; then
        trap 'mount -o remount,ro / 2>/dev/null || true' EXIT
        trap 'exit 1' HUP INT TERM
    fi
    temp=$(mktemp "${HOSTS_FILE}.soloist.XXXXXX") || {
        [ "$remounted" = 0 ] || mount -o remount,ro / 2>/dev/null || true
        return 1
    }
    if ! awk -v begin="$BEGIN" -v end="$END" '
        $0==begin {if (managed || seen) exit 2; managed=1; seen=1; next}
        $0==end {if (!managed) exit 2; managed=0; next}
        managed {next}
        /^# Spotify SNI Proxy \(Bypass 403 geoblock\)$/ {legacy=1; next}
        legacy && $1=="5.175.161.40" && NF==2 && ($2=="accounts.spotify.com" || $2=="api.spotify.com" || $2=="open.spotify.com" || $2=="spclient.wg.spotify.com") {next}
        {print}
        END {if (managed) exit 2}
    ' "$HOSTS_FILE" > "$temp"; then
        rm -f "$temp"
        [ "$remounted" = 0 ] || mount -o remount,ro / 2>/dev/null || true
        return 1
    fi
    if [ -n "$selected" ]; then
        # Do not override custom user mappings for these names.
        if awk '($1 !~ /^#/ && NF>=2) {for(i=2;i<=NF;i++) if ($i=="accounts.spotify.com" || $i=="api.spotify.com" || $i=="open.spotify.com" || $i=="spclient.wg.spotify.com") exit 1}' "$temp"; then :
        else
            echo '[network] Existing custom Spotify hosts entries; leaving them unchanged.' >&2
            rm -f "$temp"
            [ "$remounted" = 0 ] || mount -o remount,ro / 2>/dev/null || true
            return 1
        fi
        {
            printf '%s\n' "$BEGIN"
            for domain in accounts.spotify.com api.spotify.com open.spotify.com spclient.wg.spotify.com; do
                printf '%s %s\n' "$selected" "$domain"
            done
            printf '%s\n' "$END"
        } >> "$temp"
    fi
    chmod 644 "$temp" 2>/dev/null || true
    if ! mv -f "$temp" "$HOSTS_FILE"; then
        rm -f "$temp"
        [ "$remounted" = 0 ] || mount -o remount,ro / 2>/dev/null || true
        return 1
    fi
    [ "$remounted" = 0 ] || mount -o remount,ro / 2>/dev/null || true
}

check() {
    mkdir -p "$STATE_DIR" || return 1
    exec 9>"$STATE_DIR/spotify-network.lock" || return 1
    flock -n 9 || return 0
    mode=$(read_mode)
    [ "$mode" = auto ] || return 0
    existing=$(current_ip)
    if [ -n "$existing" ] && probe "$existing"; then
        echo "[network] Current Spotify proxy $existing is available."
        return 0
    fi
    if [ -z "$existing" ] && probe; then
        echo '[network] Current network reaches Spotify; existing settings are unchanged.'
        return 0
    fi
    for ip in $CANDIDATES; do
        [ "$(read_mode)" = auto ] || return 0
        [ "$ip" != "$existing" ] || continue
        if probe "$ip"; then
            [ "$(read_mode)" = auto ] || return 0
            if write_hosts "$ip"; then
                echo "[network] Selected Spotify proxy $ip."
                return 0
            fi
            return 1
        fi
    done
    if [ -n "$existing" ]; then
        [ "$(read_mode)" = auto ] || return 0
        if probe_direct "$existing"; then
            [ "$(read_mode)" = auto ] || return 0
            if write_hosts ''; then
                echo "[network] Cleared dead Spotify proxy $existing; direct network reaches Spotify."
                return 0
            fi
        fi
    fi
    echo '[network] No Spotify proxy passed the check; existing entries are unchanged.' >&2
    return 1
}

status_cmd() {
    mode=$(read_mode)
    [ -n "$mode" ] || mode=off
    ip=$(current_ip || true)
    printf 'mode=%s\nproxy=%s\n' "$mode" "${ip:-none}"
    [ -z "$API_PROXY" ] || printf 'api_proxy=%s\n' "$(mask_proxy_url "$API_PROXY")"
}

case "${1:-check}" in
    check) check ;;
    probe) probe "${2:-}" ;;
    current) current_ip ;;
    status) status_cmd ;;
    recommend)
        if probe; then echo current; exit 0; fi
        for ip in $CANDIDATES; do
            if probe "$ip"; then echo proxy; exit 0; fi
        done
        echo unavailable
        ;;
    off)
        if ! grep -Fxq "$BEGIN" "$HOSTS_FILE" 2>/dev/null &&
           ! grep -Fxq '# Spotify SNI Proxy (Bypass 403 geoblock)' "$HOSTS_FILE" 2>/dev/null; then
            exit 0
        fi
        mkdir -p "$STATE_DIR" || exit 1
        exec 9>"$STATE_DIR/spotify-network.lock" || exit 1
        _tries=0
        until flock -n 9; do
            _tries=$((_tries + 1))
            [ "$_tries" -lt 20 ] || { echo '[network] Network check is busy; retry disabling.' >&2; exit 1; }
            sleep 0.5
        done
        write_hosts '' ;;
    *) echo 'Usage: spotify-network.sh {check|probe [IP]|current|recommend|status|off}' >&2; exit 2 ;;
esac
