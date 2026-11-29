#!/bin/sh
# Run against the working scripts, or pass the scripts directory from a YAM package.
set -eu
scripts=${1:-"$(dirname "$0")/../scripts"}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
app="$tmp/app"
mkdir -p "$app/scripts" "$app/bin" "$app/data"
cp "$scripts/request_state.sh" "$scripts/spotify-search.awk" "$scripts/spotify-library.sh" "$app/scripts/"
sed "s|/tmp/soloist-search.log|$tmp/search.log|g" "$scripts/search_and_play.sh" > "$app/scripts/search_and_play.sh"
unset SOLOIST_BIN YAM_ROOT YAM_ETC YAM_VAR YAM_PKG SOLOIST_STATE_DIR
cat > "$app/spotify_api.conf" <<'EOF'
SPOTIFY_OAUTH_ENABLED=on
SPOTIFY_CLIENT_ID=test
SPOTIFY_CLIENT_SECRET=test
EOF
printf 'access_token=test\nexpires_at=%s\n' "$(( $(date +%s) + 3600 ))" > "$app/data/spotify_oauth.conf"
cat > "$app/bin/curl" <<'EOF'
#!/bin/sh
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) output=$2; shift ;;
        https://*) url=$1 ;;
    esac
    shift
done
[ "$url" = https://api.spotify.com/v1/me/tracks ] || exit 1
printf '%s\n' '{"total":2,"items":[{"track":{"name":"First","uri":"spotify:track:1111111111111111111111"}},{"track":{"name":"Next","uri":"spotify:track:2222222222222222222222"}}]}' > "$output"
printf 200
EOF
cat > "$app/bin/soloist" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$CONTROLS"
EOF
chmod +x "$app/bin/curl" "$app/bin/soloist"
export CONTROLS="$tmp/controls"
for mode in local remote; do
    set --
    : > "$tmp/expected"
    : > "$CONTROLS"
    if [ "$mode" = local ]; then
        echo 'ctl -w 127.0.0.1:9090 activate' > "$tmp/expected"
    else
        set -- --remote
    fi
    cat >> "$tmp/expected" <<'EOF'
ctl -w 127.0.0.1:9090 play spotify:track:1111111111111111111111
ctl -w 127.0.0.1:9090 add-to-queue spotify:track:2222222222222222222222
EOF
    sh "$app/scripts/search_and_play.sh" "$@" 'включи любимые треки' || {
        cat "$app/data/requests/control.log" >&2
        exit 1
    }
    diff -u "$tmp/expected" "$CONTROLS"
    echo "$mode: play and queue verified"
done
