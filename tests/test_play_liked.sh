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
SPOTIFY_CLIENT_ID=test
SPOTIFY_CLIENT_SECRET=test
EOF
cat > "$app/bin/curl" <<'EOF'
#!/bin/sh
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) output=$2; shift ;;
        https://*) url=$1 ;;
    esac
    shift
done
case "$url" in
    https://api.spotify.com/v1/me)
        [ "$LIBRARY_MODE" != unavailable ] || exit 1
        printf '%s\n' '{"id":"account_123","account_id":"different-stable-id"}' > "$output";;
    *) exit 1;;
esac
printf 200
EOF
cat > "$app/bin/soloist" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$CONTROLS"
case "$*" in
    *' play spotify:user:'*)
        [ "$LIBRARY_MODE" != rejected ] || exit 3;;
    *' status')
        printf 'logged in: yes\n';;
    *' now --json')
        printf '%s\n' '{"status":"playing","item":{"uri":"spotify:track:1111111111111111111111"},"context":{"uri":"spotify:user:account_123:collection"},"options":{"shuffle":false}}';;
esac
EOF
chmod +x "$app/bin/curl" "$app/bin/soloist"
export CONTROLS="$tmp/controls"
for mode in local remote; do
    printf 'access_token=test\nexpires_at=%s\n' "$(( $(date +%s) + 3600 ))" > "$app/data/spotify_oauth.conf"
    set --
    : > "$tmp/activation"
    if [ "$mode" = local ]; then
        echo 'ctl -w 127.0.0.1:9090 activate' > "$tmp/activation"
    else
        set -- --remote
    fi
    LIBRARY_MODE=native
    export LIBRARY_MODE
    : > "$CONTROLS"
    cp "$tmp/activation" "$tmp/expected"
    cat >> "$tmp/expected" <<'EOF'
ctl -w 127.0.0.1:9090 play spotify:user:account_123:collection
ctl -w 127.0.0.1:9090 now --json
EOF
    sh "$app/scripts/search_and_play.sh" "$@" 'включи любимые треки'
    diff -u "$tmp/expected" "$CONTROLS"
    echo "$mode: native collection verified"

    : > "$CONTROLS"
    cp "$tmp/activation" "$tmp/expected"
    cat >> "$tmp/expected" <<'EOF'
ctl -w 127.0.0.1:9090 shuffle off
ctl -w 127.0.0.1:9090 now --json
ctl -w 127.0.0.1:9090 play spotify:user:account_123:collection
ctl -w 127.0.0.1:9090 now --json
EOF
    sh "$app/scripts/search_and_play.sh" "$@" 'включи любимые треки с первого трека'
    diff -u "$tmp/expected" "$CONTROLS"
    echo "$mode: start at first track preserves the Liked Songs context"

    rm -f "$app/data/spotify_oauth.conf"
    printf 'access_token=test\nexpires_at=%s\n' "$(( $(date +%s) + 3600 ))" > "$app/data/spotify_oauth.conf"
    LIBRARY_MODE=unavailable
    : > "$CONTROLS"
    if sh "$app/scripts/search_and_play.sh" "$@" 'включи любимые треки'; then exit 1; fi
    [ ! -s "$CONTROLS" ]
    [ "$(cat "$app/data/requests/tts")" = net ]

    LIBRARY_MODE=rejected
    : > "$CONTROLS"
    cp "$tmp/activation" "$tmp/expected"
    echo 'ctl -w 127.0.0.1:9090 play spotify:user:account_123:collection' >> "$tmp/expected"
    echo 'ctl -w 127.0.0.1:9090 status' >> "$tmp/expected"
    if sh "$app/scripts/search_and_play.sh" "$@" 'включи любимые треки'; then exit 1; fi
    diff -u "$tmp/expected" "$CONTROLS"
    if [ "$mode" = remote ]; then
        [ "$(cat "$app/data/requests/tts")" = nodev ]
    else
        [ "$(cat "$app/data/requests/tts")" = playerr ]
    fi
    echo "$mode: no tracks queued after profile or playback failure"
done
