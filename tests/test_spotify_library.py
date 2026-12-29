#!/usr/bin/env python3
"""Exercise OAuth library actions, profile caching, error TTS mapping, and token handling."""
import os
import pathlib
import shutil
import subprocess
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
TRACK_ID = "1111111111111111111111"


def executable(path, text):
    path.write_text(text)
    path.chmod(0o755)


with tempfile.TemporaryDirectory(prefix="soloist-oauth-") as d:
    app = pathlib.Path(d)
    for folder in ("bin", "scripts", "data/requests"):
        (app / folder).mkdir(parents=True)
    for name in ("control.sh", "request_state.sh", "spotify-library.sh", "spotify-search.awk"):
        shutil.copyfile(ROOT / "scripts" / name, app / "scripts" / name)
    (app / "scripts" / "spotify-library.sh").chmod(0o755)
    # Note: no SPOTIFY_OAUTH_ENABLED flag needed; presence of spotify_oauth.conf enables OAuth.
    (app / "spotify_api.conf").write_text(
        "SPOTIFY_CLIENT_ID=test\nSPOTIFY_CLIENT_SECRET=test\n"
    )
    auth = app / "data/spotify_oauth.conf"
    calls = app / "calls"
    saved = app / "saved"
    requests = app / "data/requests"

    executable(app / "bin/soloist", r'''#!/bin/sh
echo "local-cli:$*" >> "$TEST_CALLS"
case "$*" in
    *' status')
        printf 'logged in: %s\n' "${TEST_LOGGED_IN:-yes}"
        ;;
    *' play spotify:user:'*)
        [ "${TEST_PLAY_RC:-0}" = 0 ] || exit "${TEST_PLAY_RC}"
        ;;
    *' now --json')
        _ctx="${TEST_NOW_CTX:-spotify:track:other}"
        _st="${TEST_NOW_STATUS:-playing}"
        printf '{"status":"%s","is_active":%s,"context":{"uri":"%s"},"item":{"uri":"spotify:track:%s"},"options":{"shuffle":false}}\n' \
            "$_st" "${TEST_LOCAL_ACTIVE:-false}" "$_ctx" "$TEST_TRACK"
        ;;
esac
''')
    executable(app / "bin/curl", r'''#!/bin/sh
method=GET
empty_body_header=0
[ -z "${TEST_CURL_ARGS:-}" ] || printf '%s\n' "$*" >> "$TEST_CURL_ARGS"
while [ "$#" -gt 0 ]; do
    case "$1" in
        -H) shift; [ "$1" != "Content-Length: 0" ] || empty_body_header=1;;
        -o) shift; dst=$1;;
        -X) shift; method=$1;;
        https:*) url=$1;;
    esac
    shift
done
case "$url" in
    */api/token)
        echo refresh >> "$TEST_CALLS"
        printf '{"error":"invalid_grant"}' > "$dst"
        printf '%s' "${TEST_REFRESH_STATUS:-400}";;
    */currently-playing)
        echo account >> "$TEST_CALLS"
        printf '{"item":{"uri":"spotify:track:%s"}}' "$TEST_TRACK" > "$dst"
        printf '%s' "${TEST_ACCOUNT_HTTP:-200}";;
    */v1/me)
        echo me >> "$TEST_CALLS"
        if [ "${TEST_ME_HTTP:-200}" = "403" ] && [ -n "${TEST_GEO_BODY:-}" ]; then
            printf '{"error":{"status":403,"message":"Spotify is unavailable in this country"}}' > "$dst"
        else
            printf '{"id":"cached_user_99"}' > "$dst"
        fi
        printf '%s' "${TEST_ME_HTTP:-200}";;
    */library/contains)
        if [ -f "$TEST_SAVED" ]; then printf '[true]'; else printf '[false]'; fi > "$dst"
        printf 200;;
    */library?uris=*)
        if [ "$empty_body_header" != 1 ]; then : > "$dst"; printf 411; exit 0; fi
        echo "$method" >> "$TEST_CALLS"
        case "$method" in PUT) touch "$TEST_SAVED";; DELETE) rm -f "$TEST_SAVED";; esac
        : > "$dst"
        printf 204;;
    *) exit 1;;
esac
''')

    def authorize(expires_at, profile_id=None):
        lines = [
            "access_token=test",
            "refresh_token=test",
            f"expires_at={expires_at}",
            "scope=user-library-modify user-library-read user-read-currently-playing",
        ]
        if profile_id:
            lines.append(f"profile_id={profile_id}")
        auth.write_text("\n".join(lines) + "\n")

    def make_env(**extra):
        env = {
            **os.environ,
            "TEST_CALLS": str(calls),
            "TEST_SAVED": str(saved),
            "TEST_TRACK": TRACK_ID,
            "TEST_ACCOUNT_HTTP": "403",
            "TEST_LOCAL_ACTIVE": "false",
            "TEST_REFRESH_STATUS": "400",
            "TEST_ME_HTTP": "200",
            "TEST_LOGGED_IN": "yes",
            "TEST_PLAY_RC": "0",
            "TEST_NOW_CTX": "spotify:track:other",
            "TEST_NOW_STATUS": "playing",
        }
        env.update(extra)
        return env

    def run_ctl(command, mode, **extra):
        return subprocess.run(
            ["sh", str(app / "scripts/control.sh"), command, mode],
            env=make_env(**extra), capture_output=True, text=True, timeout=8,
        )

    def run_lib(*args, **extra):
        return subprocess.run(
            ["sh", str(app / "scripts/spotify-library.sh"), *args],
            env=make_env(**extra), capture_output=True, text=True, timeout=8,
        )

    authorize(int(time.time()) + 3600)
    for command in ("like-current", "unlike-current"):
        for mode in ("0", "1"):
            calls.write_text("")
            result = run_ctl(command, mode)
            cli_lines = [l for l in calls.read_text().splitlines() if l.startswith("local-cli:")]
            other_lines = [l for l in calls.read_text().splitlines() if not l.startswith("local-cli:")]
            assert result.returncode != 0
            assert other_lines == ["account"]
            assert len(cli_lines) == (1 if mode == "0" else 0)
            assert (requests / "tts").read_text() == "oauth\n"
    print("PASS both library actions reject an unknown current item and an inactive local player")

    assert run_ctl("like-current", "0", TEST_LOCAL_ACTIVE="true").returncode == 0
    assert saved.exists() and (requests / "tts").read_text() == "liked\n"
    assert run_ctl("like-current", "0", TEST_LOCAL_ACTIVE="true").returncode == 0
    assert (requests / "tts").read_text() == "already_liked\n"
    assert run_ctl("unlike-current", "1", TEST_ACCOUNT_HTTP="200").returncode == 0
    assert not saved.exists() and (requests / "tts").read_text() == "unliked\n"
    assert run_ctl("unlike-current", "1", TEST_ACCOUNT_HTTP="200").returncode == 0
    assert (requests / "tts").read_text() == "not_liked\n"
    print("PASS active local fallback and confirmed remote track both update the library")

    # play-liked: cached profile_id skips /v1/me; missing profile_id fetches /v1/me and caches it
    calls.write_text("")
    authorize(int(time.time()) + 3600, profile_id="fast_user")
    gen = (requests / "generation").read_text().strip()
    assert run_lib("play-liked", gen, "0", "0", TEST_NOW_CTX="spotify:user:fast_user:collection").returncode == 0
    call_lines = calls.read_text().splitlines()
    assert "me" not in call_lines, call_lines
    assert any("play spotify:user:fast_user:collection" in l for l in call_lines), call_lines
    print("PASS cached profile_id plays Liked Songs without calling /v1/me")

    calls.write_text("")
    authorize(int(time.time()) + 3600, profile_id=None)
    assert run_lib("play-liked", gen, "0", "0", TEST_NOW_CTX="spotify:user:cached_user_99:collection", TEST_NOW_STATUS="buffering").returncode == 0
    assert "me" in calls.read_text().splitlines()
    assert "profile_id=cached_user_99" in auth.read_text().splitlines()
    print("PASS /v1/me fallback caches profile_id and accepts buffering playback")

    # Error TTS preservation for play-liked
    for http_code, expected_tts in (("401", "oauth"), ("403", "oauth"), ("429", "limit"), ("000", "net")):
        authorize(int(time.time()) + 3600, profile_id=None)
        (requests / "tts").unlink(missing_ok=True)
        res = run_lib("play-liked", gen, "0", "0", TEST_ME_HTTP=http_code)
        assert res.returncode != 0
        assert (requests / "tts").read_text().strip() == expected_tts, (http_code, (requests / "tts").read_text())
    authorize(int(time.time()) + 3600, profile_id="fast_user")
    for remote_flag, logged_in, exp_tts in (("1", "yes", "nodev"), ("0", "yes", "playerr"), ("0", "no", "auth")):
        (requests / "tts").unlink(missing_ok=True)
        res = run_lib("play-liked", gen, remote_flag, "0", TEST_PLAY_RC="3", TEST_LOGGED_IN=logged_in)
        assert res.returncode != 0
        assert (requests / "tts").read_text().strip() == exp_tts
    print("PASS play-liked preserves oauth/limit/net/nodev/auth/playerr error TTS codes")

    # status must report state without leaking tokens; off removes auth file
    st = run_lib("status")
    assert st.returncode == 0 and "fast_user" in st.stdout and "access_token" not in st.stdout
    assert run_lib("off").returncode == 0 and not auth.exists()
    st_off = run_lib("status")
    assert st_off.returncode == 0 and "soloist auth" in st_off.stdout
    print("PASS status and off manage spotify_oauth.conf without token leakage")

    # Token refresh error handling
    authorize(1)
    calls.write_text("")
    assert run_ctl("like-current", "1", TEST_REFRESH_STATUS="500").returncode != 0
    assert auth.exists(), "transient token errors must preserve authorization"
    assert (requests / "tts").read_text().strip() == "net"
    assert run_ctl("like-current", "1", TEST_REFRESH_STATUS="400").returncode != 0
    assert not auth.exists(), "HTTP 400 invalid_grant must discard the rejected refresh token"
    assert (requests / "tts").read_text().strip() == "oauth"
    assert run_ctl("unlike-current", "1").returncode != 0
    assert calls.read_text().splitlines() == ["refresh", "refresh"]
    print("PASS invalid_grant discards saved login and subsequent requests do not retry it")

    # SPOTIFY_API_PROXY passes --proxy without --resolve, and geo 403 maps to geo TTS
    curl_args = app / "curl_args"
    hosts_geo = app / "hosts_geo"
    hosts_geo.write_text("# BEGIN SOLOIST SPOTIFY PROXY\n5.175.161.40 api.spotify.com\n# END SOLOIST SPOTIFY PROXY\n")
    (app / "spotify-network.sh-unused").write_text("")
    shutil.copyfile(ROOT / "scripts/spotify-network.sh", app / "scripts/spotify-network.sh")
    (app / "spotify_api.conf").write_text(
        "SPOTIFY_CLIENT_ID=test\nSPOTIFY_CLIENT_SECRET=test\n"
        "SPOTIFY_API_PROXY='socks5h://127.0.0.1:18081'\n"
    )
    authorize(int(time.time()) + 3600)
    gen = (requests / "generation").read_text().strip()
    (requests / "tts").unlink(missing_ok=True)
    res_geo = run_lib(
        "play-liked", gen, "0", "0",
        TEST_ME_HTTP="403", TEST_GEO_BODY="1",
        TEST_CURL_ARGS=str(curl_args),
        SOLOIST_HOSTS_FILE=str(hosts_geo),
    )
    assert res_geo.returncode != 0
    assert (requests / "tts").read_text().strip() == "geo", (requests / "tts").read_text()
    assert auth.exists(), "geo 403 must keep saved OAuth login"
    cargs = curl_args.read_text()
    assert "--proxy socks5h://127.0.0.1:18081" in cargs and "--resolve" not in cargs, cargs
    print("PASS library SPOTIFY_API_PROXY and geo 403 TTS mapping")
