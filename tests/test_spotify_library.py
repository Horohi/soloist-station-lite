#!/usr/bin/env python3
"""Exercise library writes, track selection, and token errors with fake Spotify endpoints."""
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
    (app / "spotify_api.conf").write_text(
        "SPOTIFY_OAUTH_ENABLED=on\nSPOTIFY_CLIENT_ID=test\nSPOTIFY_CLIENT_SECRET=test\n"
    )
    auth = app / "data/spotify_oauth.conf"
    calls = app / "calls"
    saved = app / "saved"
    requests = app / "data/requests"
    executable(app / "bin/soloist", r'''#!/bin/sh
echo local-cli >> "$TEST_CALLS"
printf '{"status":"paused","is_active":%s,"item":{"uri":"spotify:track:%s"}}\n' "$TEST_LOCAL_ACTIVE" "$TEST_TRACK"
''')
    executable(app / "bin/curl", r'''#!/bin/sh
while [ "$#" -gt 0 ]; do
    case "$1" in -o) shift; dst=$1;; -X) shift; method=$1;; https:*) url=$1;; esac
    shift
done
case "$url" in
    */api/token)
        echo refresh >> "$TEST_CALLS"
        printf '{"error":"invalid_grant"}' > "$dst"
        printf %s "$TEST_REFRESH_STATUS";;
    */currently-playing)
        echo account >> "$TEST_CALLS"
        printf '{"item":{"uri":"spotify:track:%s"}}' "$TEST_TRACK" > "$dst"
        printf %s "$TEST_ACCOUNT_HTTP";;
    */library/contains)
        if [ -f "$TEST_SAVED" ]; then printf '[true]'; else printf '[false]'; fi > "$dst"
        printf 200;;
    */library?uris=*)
        echo "$method" >> "$TEST_CALLS"
        case "$method" in PUT) touch "$TEST_SAVED";; DELETE) rm -f "$TEST_SAVED";; esac
        : > "$dst"
        printf 204;;
    *) exit 1;;
esac
''')

    def authorize(expires_at):
        auth.write_text(
            "access_token=test\nrefresh_token=test\n"
            f"expires_at={expires_at}\n"
            "scope=user-library-modify user-library-read user-read-currently-playing\n"
        )

    def run(command, mode, account_http="403", local_active="false", refresh_status="400"):
        env = {
            **os.environ, "TEST_CALLS": str(calls), "TEST_SAVED": str(saved),
            "TEST_TRACK": TRACK_ID, "TEST_ACCOUNT_HTTP": account_http,
            "TEST_LOCAL_ACTIVE": local_active, "TEST_REFRESH_STATUS": refresh_status,
        }
        return subprocess.run(["sh", str(app / "scripts/control.sh"), command, mode],
                              env=env, capture_output=True, text=True, timeout=8)

    authorize(int(time.time()) + 3600)
    for command in ("like-current", "unlike-current"):
        for mode in ("0", "1"):
            calls.write_text("")
            result = run(command, mode)
            expected = ["account", "local-cli"] if mode == "0" else ["account"]
            assert result.returncode != 0 and calls.read_text().splitlines() == expected
            assert (requests / "tts").read_text() == "oauth\n"
    print("PASS both library actions reject an unknown current item and an inactive local player")

    assert run("like-current", "0", local_active="true").returncode == 0
    assert saved.exists() and (requests / "tts").read_text() == "liked\n"
    assert run("unlike-current", "1", account_http="200").returncode == 0
    assert not saved.exists() and (requests / "tts").read_text() == "unliked\n"
    print("PASS active local fallback and confirmed remote track both update the library")

    authorize(1)
    calls.write_text("")
    assert run("like-current", "1", refresh_status="500").returncode != 0
    assert auth.exists(), "transient token errors must preserve authorization"
    assert run("like-current", "1").returncode != 0
    assert not auth.exists(), "HTTP 400 invalid_grant must discard the rejected refresh token"
    assert run("unlike-current", "1").returncode != 0
    assert calls.read_text().splitlines() == ["refresh", "refresh"]
    print("PASS invalid_grant discards the saved login and subsequent requests do not retry it")
