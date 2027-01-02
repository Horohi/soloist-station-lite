# Parse only release requests with an explicit date or recency modifier.
release_parse() {
    RELEASE_GROUP=
    RELEASE_YEAR=
    RELEASE_ARTIST=
    release_term=$(printf '%s\n' "$1" | sed -E 's/[.!?]+$//')
    release_term=${release_term#самый }
    case "$release_term" in
        'новый альбом '*|'последний альбом '*|'свежий альбом '*|'новейший альбом '*)
            RELEASE_GROUP=album
            RELEASE_ARTIST=${release_term#* альбом } ;;
        'новый сингл '*|'последний сингл '*|'свежий сингл '*|'новейший сингл '*)
            RELEASE_GROUP=single
            RELEASE_ARTIST=${release_term#* сингл } ;;
        'альбом '*)
            RELEASE_YEAR=$(printf '%s\n' "$release_term" |
                sed -nE 's/^альбом .+ (за|от) ([0-9]{4})( год| года| г)?$/\2/p')
            if [ -n "$RELEASE_YEAR" ]; then
                RELEASE_GROUP=album
                RELEASE_ARTIST=$(printf '%s\n' "$release_term" |
                    sed -E 's/^альбом (.+) (за|от) [0-9]{4}( год| года| г)?$/\1/')
            fi ;;
    esac
    case "$RELEASE_ARTIST" in
        'исполнителя '*|'артиста '*|'группы '*|'от '*) RELEASE_ARTIST=${RELEASE_ARTIST#* } ;;
    esac
    [ -n "$RELEASE_ARTIST" ] || RELEASE_GROUP=
}

release_artist_forms() {
    printf '%s\n' "$1"
    # Artist names in voice commands are often inflected in the genitive.
    case "$1" in
        *ы) printf '%sа\n' "${1%ы}" ;;
        *и) printf '%sя\n%sа\n' "${1%и}" "${1%и}" ;;
        *а) printf '%s\n' "${1%а}" ;;
        *я) printf '%sй\n%sь\n' "${1%я}" "${1%я}" ;;
    esac
}

release_metadata() {
    api_request -G --max-filesize 524288 "$@" -H "Authorization: Bearer $TOKEN"
}

release_awk() {
    LC_ALL=C awk "$@" -f "$BASE_DIR/scripts/spotify-release.awk" -f "$BASE_DIR/scripts/spotify-search.awk"
}

release_find_artist() (
    queries=$(release_artist_forms "$RELEASE_ARTIST")
    export RELEASE_ARTIST_FORMS="$queries"
    while IFS= read -r artist_query; do
        [ -n "$artist_query" ] || continue
        result=$(release_metadata --data-urlencode "q=$artist_query" --data-urlencode 'type=artist' \
            --data-urlencode 'limit=10' 'https://api.spotify.com/v1/search') || return 1
        match_status=0
        artist_id=$(printf '%s\n' "$result" | release_awk -v release_stage=artist) || match_status=$?
        case "$match_status" in
            0) printf '%s\n' "$artist_id"; return 0 ;;
            1) ;;
            *) return 1 ;;
        esac
    done <<EOF
$queries
EOF
    return 1
)

release_resolve() (
    artist_id=$(release_find_artist) || return 1
    valid_id "$artist_id" || return 1
    best_date=0
    best_uri=
    offset=0
    page_size=10
    while request_current; do
        set -- --data-urlencode "include_groups=$RELEASE_GROUP" --data-urlencode "limit=$page_size" \
            --data-urlencode "offset=$offset"
        if [ -n "$MARKET" ]; then
            set -- "$@" --data-urlencode "market=$MARKET"
        fi
        result=$(release_metadata "$@" "https://api.spotify.com/v1/artists/$artist_id/albums") || return 1
        page=$(printf '%s\n' "$result" | release_awk -v release_stage=album -v release_artist_id="$artist_id" \
            -v release_group="$RELEASE_GROUP" -v release_year="$RELEASE_YEAR") || return 1
        IFS=' ' read -r has_next page_date page_uri <<EOF
$page
EOF
        if [ "$page_date" -gt "$best_date" ]; then
            best_date=$page_date
            best_uri=$page_uri
        fi
        if [ "$has_next" = 0 ]; then
            [ -n "$best_uri" ] && printf '%s\n' "$best_uri"
            return $?
        fi
        offset=$((offset + page_size))
        [ "$offset" -lt 10000 ] || return 1
    done
    return 1
)
