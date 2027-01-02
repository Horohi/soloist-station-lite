# Load before spotify-search.awk. Its input rule collects JSON for both selectors.
# This END rule handles releases before the regular search selector runs.
END {
    if (oversized) exit 2
    pos = 1
    release_root = read_value(0)
    skip_space()
    if (!is_object(release_root) || pos <= length(json) || member(release_root, "error")) exit 2

    if (release_stage == "artist") exit release_select_artist(release_root)
    if (release_stage == "album") exit release_select_album(release_root)
    exit 2
}

function release_select_artist(root,    candidates, forms, count, items, item, name, uri, j, score, best, best_score, tied) {
    count = split(ENVIRON["RELEASE_ARTIST_FORMS"], forms, "\n")
    for (j = 1; j <= count; j++) {
        name = normalize(forms[j])
        if (name != "" && !(name in candidates)) candidates[name] = (j == 1 ? 2 : 1)
    }
    items = member(member(root, "artists"), "items")
    if (!is_array(items)) return 2
    for (item = items + 1; item < after[items]; item = after[item]) {
        uri = field(item, "uri")
        if (uri !~ /^spotify:artist:[A-Za-z0-9]+$/ || length(uri) != 37) continue
        name = normalize(field(item, "name"))
        score = candidates[name] + 0
        if (score > best_score) {
            best = uri
            best_score = score
            tied = 0
        } else if (score > 0 && score == best_score && best != uri) {
            tied = 1
        }
    }
    if (tied) return 3
    if (best == "") return 1
    print substr(best, length("spotify:artist:") + 1)
    return 0
}

function release_select_album(root,    items, item, uri, date, compact_date, best_date, best_uri, next_page) {
    items = member(root, "items")
    if (!is_array(items)) return 2
    next_page = member(root, "next")
    if (kind[next_page] != "\"" && !flag_is(root, "next", "null")) return 2
    for (item = items + 1; item < after[items]; item = after[item]) {
        if (field(item, "album_type") != release_group) continue
        if (field(item, "album_group") != "" && field(item, "album_group") != release_group) continue
        if (!release_has_artist(item, release_artist_id)) continue
        if (field(member(item, "restrictions"), "reason") != "" || flag_is(item, "is_playable", "false")) continue
        uri = field(item, "uri")
        if (uri !~ /^spotify:album:[A-Za-z0-9]+$/ || length(uri) != 36) continue
        date = field(item, "release_date")
        if (date !~ /^[0-9][0-9][0-9][0-9](-[0-9][0-9](-[0-9][0-9])?)?$/) continue
        if (release_year != "" && substr(date, 1, 4) != release_year) continue
        compact_date = date
        gsub(/-/, "", compact_date)
        compact_date = substr(compact_date "0000", 1, 8) + 0
        if (compact_date > best_date) {
            best_date = compact_date
            best_uri = uri
        }
    }
    printf "%d %d %s\n", (string_value(next_page) != ""), best_date, best_uri
    return 0
}

function release_has_artist(item, expected_id,    artists, artist) {
    artists = member(item, "artists")
    if (!is_array(artists)) return 0
    for (artist = artists + 1; artist < after[artists]; artist = after[artist]) {
        if (field(artist, "id") == expected_id) return 1
    }
    return 0
}
