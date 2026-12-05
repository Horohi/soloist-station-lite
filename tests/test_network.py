#!/usr/bin/env python3
"""Exercise Spotify proxy switching without changing host DNS or using a network."""
import fcntl
import os
import pathlib
import shutil
import subprocess
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts/spotify-network.sh"


def main():
    with tempfile.TemporaryDirectory(prefix="soloist-network-") as d:
        tmp = pathlib.Path(d)
        hosts = tmp / "hosts"
        config = tmp / "spotify-network.conf"
        health = tmp / "healthy"
        calls = tmp / "calls"
        fake_curl = tmp / "curl"
        fake_curl.write_text('''#!/bin/sh
ip=direct
url=''
while [ "$#" -gt 0 ]; do
    if [ "$1" = --resolve ]; then ip=${2##*:}; shift; fi
    url=$1
    shift
done
printf '%s\\n' "$ip" >> "$TEST_CALLS"
if [ "${TEST_PAUSE_IP:-}" = "$ip" ]; then
    touch "$TEST_STARTED"
    while [ ! -f "$TEST_RELEASE" ]; do sleep 0.05; done
fi
if [ -n "${TEST_FAIL_RULE:-}" ] && [ "$ip" = "${TEST_FAIL_RULE%%:*}" ] && printf '%s\\n' "$url" | grep -Fq "${TEST_FAIL_RULE#*:}"; then
    printf 403
elif grep -Fxq "$ip" "$TEST_HEALTH"; then
    printf 401
else
    printf 403
fi
''')
        fake_curl.chmod(0o755)
        config.write_text('SOLOIST_NETWORK_MODE="auto"\n')
        env = {**os.environ, "SOLOIST_HOSTS_FILE": str(hosts), "SOLOIST_NET_CONF": str(config),
               "SOLOIST_NET_STATE": str(tmp / "state"), "SOLOIST_NET_CURL": str(fake_curl),
               "SOLOIST_NET_CANDIDATES": "5.175.161.40 37.221.93.141 193.233.112.67",
               "TEST_HEALTH": str(health), "TEST_CALLS": str(calls)}

        def invoke(action="check"):
            return subprocess.run(["sh", str(HELPER), action], env=env, text=True, capture_output=True)

        legacy = ("127.0.0.1 localhost\n# Spotify SNI Proxy (Bypass 403 geoblock)\n"
                  "5.175.161.40 accounts.spotify.com\n5.175.161.40 api.spotify.com\n"
                  "5.175.161.40 open.spotify.com\n5.175.161.40 spclient.wg.spotify.com\n"
                  "10.0.0.4 my-home-device\n")
        hosts.write_text(legacy)
        health.write_text("5.175.161.40\n37.221.93.141\n")
        assert invoke().returncode == 0 and hosts.read_text() == legacy
        assert calls.read_text().splitlines() == ["5.175.161.40"] * 3

        health.write_text("37.221.93.141\n")
        assert invoke().returncode == 0
        selected = hosts.read_text()
        assert "37.221.93.141 api.spotify.com" in selected
        assert "5.175.161.40 api.spotify.com" not in selected
        assert "10.0.0.4 my-home-device" in selected
        assert "# BEGIN SOLOIST SPOTIFY PROXY" in selected

        health.write_text("")
        before_fail_inode = hosts.stat().st_ino
        assert invoke().returncode != 0 and hosts.read_text() == selected
        assert hosts.stat().st_ino == before_fail_inode

        # While probing direct route, existing hosts proxy entry must remain intact (no temporary wipe).
        pause_direct_env = {**env, "TEST_PAUSE_IP": "direct",
                            "TEST_STARTED": str(tmp / "dstarted"), "TEST_RELEASE": str(tmp / "drelease")}
        dchild = subprocess.Popen(["sh", str(HELPER), "check"], env=pause_direct_env,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 5
            while not (tmp / "dstarted").exists() and time.monotonic() < deadline:
                time.sleep(0.05)
            assert (tmp / "dstarted").exists(), "direct probe did not start"
            assert hosts.read_text() == selected and hosts.stat().st_ino == before_fail_inode
            (tmp / "drelease").touch()
            dchild.communicate(timeout=5)
            assert dchild.returncode != 0 and hosts.read_text() == selected
        finally:
            if dchild.poll() is None:
                dchild.kill()
                dchild.wait()

        # Upstream DNS nslookup path resolves direct IPs excluding dead proxy before clearing hosts.
        resolv_conf = tmp / "resolv.conf"
        resolv_conf.write_text("nameserver 1.1.1.1\n")
        fake_nslookup = tmp / "nslookup"
        fake_nslookup.write_text(
            "#!/bin/sh\n"
            "printf 'Server: 1.1.1.1\\nAddress 1: 1.1.1.1\\n\\n"
            "Name: %s\\nAddress 1: 37.221.93.141\\nAddress 2: 198.51.100.10\\n' \"$1\"\n"
        )
        fake_nslookup.chmod(0o755)
        health.write_text("198.51.100.10\n")
        dns_env = {**env, "SOLOIST_RESOLV_CONF": str(resolv_conf), "SOLOIST_NET_NSLOOKUP": str(fake_nslookup),
                   "SOLOIST_NET_RESOLVE_DIRECT": "1"}
        dns_res = subprocess.run(["sh", str(HELPER), "check"], env=dns_env, text=True, capture_output=True, check=True)
        assert "Cleared dead Spotify proxy 37.221.93.141" in dns_res.stdout, dns_res.stdout
        assert "api.spotify.com" not in hosts.read_text()

        # Half-broken proxy (api works, accounts fails) must be replaced.
        hosts.write_text(legacy)
        health.write_text("5.175.161.40\n37.221.93.141\n")
        half_res = subprocess.run(["sh", str(HELPER), "check"],
                                  env={**env, "TEST_FAIL_RULE": "5.175.161.40:accounts.spotify.com"},
                                  text=True, capture_output=True)
        assert half_res.returncode == 0 and "37.221.93.141 api.spotify.com" in hosts.read_text(), half_res.stdout + half_res.stderr

        # Dead managed proxy must be cleared when direct network works cleanly.
        hosts.write_text(selected)
        health.write_text("direct\n")
        rec_res = invoke()
        assert rec_res.returncode == 0 and "Cleared dead Spotify proxy 37.221.93.141" in rec_res.stdout
        assert "api.spotify.com" not in hosts.read_text() and "10.0.0.4 my-home-device" in hosts.read_text()

        health.write_text("direct\n37.221.93.141\n")
        hosts.write_text("127.0.0.1 localhost\n")
        assert invoke().returncode == 0 and hosts.read_text() == "127.0.0.1 localhost\n"
        assert invoke("recommend").stdout.strip() == "current"
        health.write_text("37.221.93.141\n")
        assert invoke("recommend").stdout.strip() == "proxy"
        health.write_text("")
        assert invoke("recommend").stdout.strip() == "unavailable"

        # A third party's explicit mapping is never overwritten on failover.
        hosts.write_text("127.0.0.1 localhost\n192.0.2.10 api.spotify.com\n")
        health.write_text("37.221.93.141\n")
        before = hosts.read_text()
        assert invoke().returncode != 0 and hosts.read_text() == before

        config.write_text('SOLOIST_NETWORK_MODE="off"\n')
        calls.write_text("")
        assert invoke().returncode == 0 and calls.read_text() == ""
        untouched_inode = hosts.stat().st_ino
        assert invoke("off").returncode == 0 and hosts.stat().st_ino == untouched_inode
        hosts.write_text(selected)
        assert invoke("off").returncode == 0
        assert "api.spotify.com" not in hosts.read_text() and "my-home-device" in hosts.read_text()

        # Disabling auto while a probe is in progress must cancel the pending switch.
        hosts.write_text(legacy)
        config.write_text('SOLOIST_NETWORK_MODE="auto"\n')
        health.write_text("37.221.93.141\n")
        race_env = {**env, "TEST_PAUSE_IP": "37.221.93.141",
                    "TEST_STARTED": str(tmp / "started"), "TEST_RELEASE": str(tmp / "release")}
        child = subprocess.Popen(["sh", str(HELPER), "check"], env=race_env,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 5
            while not (tmp / "started").exists() and time.monotonic() < deadline:
                time.sleep(0.05)
            assert (tmp / "started").exists(), "probe did not start"
            config.write_text('SOLOIST_NETWORK_MODE="off"\n')
            (tmp / "release").touch()
            stdout, stderr = child.communicate(timeout=5)
            assert child.returncode == 0 and hosts.read_text() == legacy, (stdout, stderr)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()

        # A real setup invocation, with fake Spotify probes and sandboxed files,
        # selects auto only when a working proxy was actually found.
        app = tmp / "app"
        (app / "scripts").mkdir(parents=True)
        (app / "bin").mkdir()
        (app / "scripts/spotify-network.sh").write_text(HELPER.read_text())
        (app / "scripts/soloist-cli").write_text((ROOT / "scripts/soloist-cli").read_text())
        (app / "start.sh").write_text('#!/bin/sh\nAPI_KEY="spak_existing"\n    -n "Station" \\\n')
        hosts.write_text("127.0.0.1 localhost\n")
        health.write_text("37.221.93.141\n")
        setup_env = {**env, "INSTALL_DIR": str(app), "SOLOIST_SETUP_NO_RESTART": "1"}
        setup = subprocess.run(["sh", str(app / "scripts/soloist-cli"), "setup"],
                               input="\n" * 5, env=setup_env, text=True, capture_output=True, timeout=10)
        assert setup.returncode == 0, setup.stdout + setup.stderr
        assert 'SOLOIST_NETWORK_MODE="auto"' in (app / "spotify-network.conf").read_text()
        assert "37.221.93.141 api.spotify.com" in hosts.read_text(), hosts.read_text()
        assert "найден рабочий прокси" in setup.stdout

        # Test spotify-network.sh status and soloist-cli network subcommands.
        net_stat = subprocess.run(["sh", str(HELPER), "status"],
                                  env={**env, "SOLOIST_NET_CONF": str(app / "spotify-network.conf")},
                                  text=True, capture_output=True, check=True)
        assert "mode=auto" in net_stat.stdout and "proxy=37.221.93.141" in net_stat.stdout, net_stat.stdout
        cli_stat = subprocess.run(["sh", str(app / "scripts/soloist-cli"), "network", "status"],
                                  env=setup_env, text=True, capture_output=True, check=True)
        assert "auto" in cli_stat.stdout and "37.221.93.141" in cli_stat.stdout, cli_stat.stdout
        subprocess.run(["sh", str(app / "scripts/soloist-cli"), "network", "off"],
                       env=setup_env, text=True, capture_output=True, check=True)
        assert 'SOLOIST_NETWORK_MODE="off"' in (app / "spotify-network.conf").read_text()
        assert "api.spotify.com" not in hosts.read_text()
        subprocess.run(["sh", str(app / "scripts/soloist-cli"), "network", "auto"],
                       env=setup_env, text=True, capture_output=True, check=True)
        assert 'SOLOIST_NETWORK_MODE="auto"' in (app / "spotify-network.conf").read_text()
        assert "37.221.93.141 api.spotify.com" in hosts.read_text()

        # Verify default SNI candidates match all 30 geohide-toggle servers.
        helper_src = HELPER.read_text()
        cand_line = next(l for l in helper_src.splitlines() if l.startswith("CANDIDATES="))
        candidates = cand_line.split(":-", 1)[1].rstrip('"}').split()
        expected = [
            "5.175.161.40", "107.175.76.134", "192.255.159.240", "192.255.159.241",
            "192.3.233.253", "193.233.112.67", "193.233.112.88", "5.175.161.3",
            "37.221.93.141", "37.221.93.128", "45.13.237.213", "31.25.239.132",
            "143.20.64.192", "193.233.112.68", "159.194.200.33", "37.230.192.51",
            "217.144.190.216", "109.120.187.249", "179.236.130.10", "179.236.130.11",
            "91.218.247.249", "164.5.224.81", "179.254.166.171", "143.20.64.55",
            "31.58.216.201", "91.108.243.78", "178.18.158.197", "153.80.200.170",
            "45.15.184.29", "31.31.207.68",
        ]
        assert candidates == expected and len(set(candidates)) == 30, candidates

        test_search_failover(tmp, fake_curl, legacy)
        test_geo_block_and_web_api_proxy(tmp, legacy)

    print("PASS Spotify proxy selection preserves current, handles failures and protects custom hosts")


def wait_until(pred, timeout=5.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if pred():
            return True
        time.sleep(0.05)
    return pred()


def wait_lock_free(lock_path, timeout=5.0):
    if not lock_path.exists():
        return True
    with lock_path.open("a+") as handle:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                fcntl.flock(handle, fcntl.LOCK_UN)
                return True
            except BlockingIOError:
                time.sleep(0.05)
    return False


def make_search_sandbox(root_dir, log_path, probe_curl):
    (root_dir / "scripts").mkdir(parents=True)
    (root_dir / "bin").mkdir()
    for name in ("search_and_play.sh", "request_state.sh", "spotify-network.sh", "spotify-search.awk"):
        shutil.copy2(ROOT / "scripts" / name, root_dir / "scripts" / name)
    search_script = root_dir / "scripts/search_and_play.sh"
    search_script.write_text(search_script.read_text().replace("/tmp/soloist-search.log", str(log_path)))

    soloist_bin = root_dir / "bin/soloist"
    soloist_bin.write_text("#!/bin/sh\necho 'logged in: yes'\n")
    soloist_bin.chmod(0o755)

    search_curl = root_dir / "bin/curl"
    search_curl.write_text('''#!/usr/bin/env python3
import os, pathlib, sys
args = sys.argv[1:]
mode = pathlib.Path(os.environ["TEST_SEARCH_MODE"]).read_text().strip()
headers_path = pathlib.Path(args[args.index("-D") + 1])
body_path = pathlib.Path(args[args.index("-o") + 1])
url = next((a for a in args if a.startswith("https://")), args[-1])
if "api/token" in url:
    headers_path.write_text("HTTP/1.1 200\\r\\n")
    body_path.write_text('{"access_token":"fake-token","expires_in":3600}')
    print("200", end="")
    sys.exit(0)
if mode == "transport":
    sys.exit(28)
if mode == "429":
    headers_path.write_text("HTTP/1.1 429\\r\\nRetry-After: 1\\r\\n")
    body_path.write_text('{"error":{"status":429}}')
    print("429", end="")
    sys.exit(0)
headers_path.write_text(f"HTTP/1.1 {mode}\\r\\n")
body_path.write_text(f'{{"error":{{"status":{mode}}}}}')
print(mode, end="")
''')
    search_curl.chmod(0o755)


def clean_yam_env(extra):
    env = dict(os.environ)
    for k in ("YAM_ROOT", "YAM_ETC", "YAM_VAR", "YAM_PKG", "YAM_RUN",
              "SOLOIST_NET_CONF", "SOLOIST_NET_STATE", "SOLOIST_STATE_DIR",
              "SOLOIST_NET_TRIGGER_COOLDOWN"):
        env.pop(k, None)
    env.update(extra)
    return env


def test_search_failover(tmp, fake_probe_curl, legacy):
    app = tmp / "search-app"
    search_log = tmp / "search.log"
    make_search_sandbox(app, search_log, fake_probe_curl)
    (app / "data").mkdir()
    (app / "spotify_api.conf").write_text("SPOTIFY_CLIENT_ID=test-id\nSPOTIFY_CLIENT_SECRET=test-secret\n")
    net_conf = app / "spotify-network.conf"
    hosts = tmp / "search-hosts"
    health = tmp / "search-health"
    calls = tmp / "search-calls"
    mode_file = tmp / "search-mode"
    net_log = tmp / "search-net.log"
    state_dir = app / "data/requests"

    base_env = clean_yam_env({
        "SOLOIST_HOSTS_FILE": str(hosts),
        "SOLOIST_NET_CURL": str(fake_probe_curl),
        "SOLOIST_NET_CANDIDATES": "5.175.161.40 37.221.93.141",
        "SOLOIST_NET_LOG": str(net_log),
        "TEST_HEALTH": str(health),
        "TEST_CALLS": str(calls),
        "TEST_SEARCH_MODE": str(mode_file),
    })

    # 1. Transport failure in auto mode runs check in background, does not block stdout or hold flock FDs.
    hosts.write_text(legacy)
    net_conf.write_text('SOLOIST_NETWORK_MODE="auto"\n')
    health.write_text("37.221.93.141\n")
    calls.write_text("")
    mode_file.write_text("transport")
    started = tmp / "search-started"
    release = tmp / "search-release"
    pause_env = {**base_env, "TEST_PAUSE_IP": "37.221.93.141", "TEST_STARTED": str(started), "TEST_RELEASE": str(release)}

    t0 = time.monotonic()
    res = subprocess.run(["sh", str(app / "scripts/search_and_play.sh"), "включи песню Test"],
                         env=pause_env, text=True, capture_output=True, timeout=5)
    elapsed = time.monotonic() - t0
    assert res.returncode != 0 and elapsed < 2.0, f"search blocked or returned 0: rc={res.returncode}, elapsed={elapsed:.2f}s"
    assert (state_dir / "tts").read_text().strip() == "net"
    assert wait_until(started.exists, timeout=3.0), "background network check did not start"

    # Locks 8 (control.lock) and 9 (api.lock) must be free while background check is still blocked.
    for lock_name in ("control.lock", "api.lock"):
        with (state_dir / lock_name).open("a+") as lf:
            fcntl.flock(lf, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(lf, fcntl.LOCK_UN)

    release.touch()
    assert wait_until(lambda: "37.221.93.141 api.spotify.com" in hosts.read_text(), timeout=5.0), hosts.read_text()
    assert wait_lock_free(app / "data/spotify-network.lock"), "network lock did not clear"
    assert "Selected Spotify proxy 37.221.93.141" in net_log.read_text()

    # 2. Immediate repeat within default 30s cooldown must not respawn a probe.
    calls.write_text("")
    hosts.write_text(legacy)
    res_cd = subprocess.run(["sh", str(app / "scripts/search_and_play.sh"), "включи песню Test"],
                            env=base_env, text=True, capture_output=True, timeout=5)
    assert res_cd.returncode != 0
    time.sleep(0.3)
    assert calls.read_text() == "", f"cooldown failed, calls={calls.read_text()!r}"
    assert hosts.read_text() == legacy

    # 3. HTTP 403 and 502 trigger failover when cooldown allows.
    for code in ("403", "502"):
        (state_dir / "net_check_at").unlink(missing_ok=True)
        hosts.write_text(legacy)
        calls.write_text("")
        mode_file.write_text(code)
        r = subprocess.run(["sh", str(app / "scripts/search_and_play.sh"), "включи песню Test"],
                           env=base_env, text=True, capture_output=True, timeout=5)
        assert r.returncode != 0
        assert (state_dir / "tts").read_text().strip() == "net"
        assert wait_until(lambda: "37.221.93.141 api.spotify.com" in hosts.read_text(), timeout=5.0), (code, hosts.read_text())
        assert wait_lock_free(app / "data/spotify-network.lock")

    # 4. Negative cases: mode=off, missing conf, HTTP 429, and HTTP 401 never trigger failover.
    for neg_name, conf_state, search_mode in (
        ("mode=off", "off", "transport"),
        ("missing conf", None, "transport"),
        ("http 429", "auto", "429"),
        ("http 401", "auto", "401"),
    ):
        (state_dir / "net_check_at").unlink(missing_ok=True)
        (state_dir / "cooldown").unlink(missing_ok=True)
        (state_dir / "tts").unlink(missing_ok=True)
        hosts.write_text(legacy)
        calls.write_text("")
        if conf_state is None:
            net_conf.unlink(missing_ok=True)
        else:
            net_conf.write_text(f'SOLOIST_NETWORK_MODE="{conf_state}"\n')
        mode_file.write_text(search_mode)
        r = subprocess.run(["sh", str(app / "scripts/search_and_play.sh"), "включи песню Test"],
                           env=base_env, text=True, capture_output=True, timeout=5)
        assert r.returncode != 0, neg_name
        time.sleep(0.3)
        assert calls.read_text() == "", f"{neg_name} unexpectedly probed: {calls.read_text()!r}"
        assert hosts.read_text() == legacy, neg_name
        if search_mode == "429":
            assert (state_dir / "tts").read_text().strip() == "limit"

    # 5. YAM v2 layout auto-discovery (no SOLOIST_NET_CONF / SOLOIST_NET_STATE needed).
    yam = tmp / "yam"
    yam_share = yam / "share/horohi.soloist"
    yam_etc = yam / "etc/horohi.soloist"
    yam_var = yam / "var/horohi.soloist"
    yam_etc.mkdir(parents=True)
    yam_var.mkdir(parents=True)
    make_search_sandbox(yam_share, tmp / "yam-search.log", fake_probe_curl)
    (yam_etc / "spotify_api.conf").write_text("SPOTIFY_CLIENT_ID=test-id\nSPOTIFY_CLIENT_SECRET=test-secret\n")
    (yam_etc / "spotify-network.conf").write_text('SOLOIST_NETWORK_MODE="auto"\n')
    hosts.write_text(legacy)
    calls.write_text("")
    mode_file.write_text("transport")
    yam_env = clean_yam_env({
        "SOLOIST_HOSTS_FILE": str(hosts),
        "SOLOIST_NET_CURL": str(fake_probe_curl),
        "SOLOIST_NET_CANDIDATES": "5.175.161.40 37.221.93.141",
        "SOLOIST_NET_LOG": str(tmp / "yam-net.log"),
        "TEST_HEALTH": str(health),
        "TEST_CALLS": str(calls),
        "TEST_SEARCH_MODE": str(mode_file),
    })
    yr = subprocess.run(["sh", str(yam_share / "scripts/search_and_play.sh"), "включи песню Test"],
                        env=yam_env, text=True, capture_output=True, timeout=5)
    assert yr.returncode != 0
    assert wait_until(lambda: "37.221.93.141 api.spotify.com" in hosts.read_text(), timeout=5.0), hosts.read_text()
    assert wait_lock_free(yam_var / "spotify-network.lock")
    assert (yam_var / "spotify-network.lock").exists()


def test_geo_block_and_web_api_proxy(tmp, legacy):
    # 1. Geo-blocked direct /v1/search (HTTP 403 while /v1/me returns 401 and /api/token returns 200)
    # must fail direct probe and select a working SNI proxy when keys exist in spotify_api.conf.
    gapp = tmp / "geo-app"
    (gapp / "scripts").mkdir(parents=True)
    (gapp / "bin").mkdir()
    (gapp / "data/requests").mkdir(parents=True)
    for name in ("search_and_play.sh", "request_state.sh", "spotify-network.sh", "spotify-search.awk"):
        shutil.copy2(ROOT / "scripts" / name, gapp / "scripts" / name)
    search_script = gapp / "scripts/search_and_play.sh"
    search_script.write_text(search_script.read_text().replace("/tmp/soloist-search.log", str(tmp / "geo-search.log")))
    (gapp / "bin/soloist").write_text("#!/bin/sh\necho 'logged in: yes'\n")
    (gapp / "bin/soloist").chmod(0o755)
    (gapp / "spotify_api.conf").write_text("SPOTIFY_CLIENT_ID=cid\nSPOTIFY_CLIENT_SECRET=sec\n")
    net_conf = gapp / "spotify-network.conf"
    net_conf.write_text('SOLOIST_NETWORK_MODE="auto"\n')
    hosts = tmp / "geo-hosts"
    hosts.write_text("127.0.0.1 localhost\n")
    curl_log = tmp / "geo-curl.log"

    geo_curl = gapp / "bin/curl"
    geo_curl.write_text('''#!/usr/bin/env python3
import os, pathlib, sys
args = sys.argv[1:]
ip = "direct"
proxy = ""
dst = None
i = 0
while i < len(args):
    if args[i] == "--resolve" and i + 1 < len(args):
        ip = args[i + 1].rsplit(":", 1)[-1]
        i += 2
        continue
    if args[i] == "--proxy" and i + 1 < len(args):
        proxy = args[i + 1]
        i += 2
        continue
    if args[i] == "-o" and i + 1 < len(args):
        dst = pathlib.Path(args[i + 1])
        i += 2
        continue
    i += 1
url = next((a for a in args if a.startswith("https://")), args[-1])
with open(os.environ["GEO_CURL_LOG"], "a") as fh:
    fh.write(f"{ip}|{proxy}|{url}\\n")

def reply(code, body=""):
    if dst is not None and str(dst) != "/dev/null":
        dst.write_text(body)
    print(code, end="")
    sys.exit(0)

if "/api/token" in url:
    reply(200, '{"access_token":"tok123","expires_in":3600}')
if "/v1/me" in url:
    reply(401, '{"error":{"status":401}}')
if "/v1/search" in url:
    if proxy == "socks5h://user:secret@127.0.0.1:18081" or ip == "37.221.93.141":
        reply(200, '{"tracks":{"items":[{"uri":"spotify:track:1111111111111111111111","name":"Test","explicit":false}]}}')
    reply(403, '{"error":{"status":403,"message":"Spotify is unavailable in this country"}}')
reply(404, "")
''')
    geo_curl.chmod(0o755)
    geno = clean_yam_env({
        "SOLOIST_HOSTS_FILE": str(hosts),
        "SOLOIST_NET_BASE": str(gapp),
        "SOLOIST_NET_STATE": str(gapp / "data"),
        "SOLOIST_NET_CONF": str(net_conf),
        "SOLOIST_NET_CURL": str(geo_curl),
        "SOLOIST_NET_CANDIDATES": "5.175.161.40 37.221.93.141",
        "SOLOIST_NET_LOG": str(tmp / "geo-net.log"),
        "GEO_CURL_LOG": str(curl_log),
    })
    rec = subprocess.run(["sh", str(gapp / "scripts/spotify-network.sh"), "recommend"],
                         env=geno, text=True, capture_output=True, check=True)
    assert rec.stdout.strip() == "proxy", (rec.stdout, rec.stderr)
    chk = subprocess.run(["sh", str(gapp / "scripts/spotify-network.sh"), "check"],
                         env=geno, text=True, capture_output=True, check=True)
    assert "37.221.93.141 api.spotify.com" in hosts.read_text(), chk.stdout + chk.stderr

    # 2. Direct search HTTP 403 unavailable in country writes tts='geo' and triggers SNI failover cleanly
    hosts.write_text("127.0.0.1 localhost\n")
    (gapp / "data/requests/tts").unlink(missing_ok=True)
    (gapp / "data/requests/net_check_at").unlink(missing_ok=True)
    sr_geo = subprocess.run(["sh", str(gapp / "scripts/search_and_play.sh"), "включи песню Test"],
                            env=geno, text=True, capture_output=True, timeout=5)
    assert sr_geo.returncode != 0
    assert (gapp / "data/requests/tts").read_text().strip() == "geo"
    assert wait_until(lambda: "37.221.93.141 api.spotify.com" in hosts.read_text(), timeout=5.0), hosts.read_text()
    assert wait_lock_free(gapp / "data/spotify-network.lock")

    # 3. SPOTIFY_API_PROXY passes --proxy without --resolve, allows search to succeed, and masks credentials in status
    hosts.write_text(legacy)
    (gapp / "spotify_api.conf").write_text(
        "SPOTIFY_CLIENT_ID=cid\nSPOTIFY_CLIENT_SECRET=sec\n"
        "SPOTIFY_API_PROXY='socks5h://user:secret@127.0.0.1:18081'\n"
    )
    curl_log.write_text("")
    sr_ok = subprocess.run(["sh", str(gapp / "scripts/search_and_play.sh"), "включи песню Test"],
                           env=geno, text=True, capture_output=True, timeout=5)
    assert sr_ok.returncode == 0, sr_ok.stdout + sr_ok.stderr
    logged = curl_log.read_text().splitlines()
    assert logged and all(line.startswith("direct|socks5h://user:secret@127.0.0.1:18081|") for line in logged), logged
    # Failure under custom SPOTIFY_API_PROXY must not trigger SNI hosts rewrite
    (gapp / "data/requests/net_check_at").unlink(missing_ok=True)
    (gapp / "spotify_api.conf").write_text(
        "SPOTIFY_CLIENT_ID=cid\nSPOTIFY_CLIENT_SECRET=sec\n"
        "SPOTIFY_API_PROXY='socks5h://127.0.0.1:19999'\n"
    )
    curl_log.write_text("")
    sr_badpx = subprocess.run(["sh", str(gapp / "scripts/search_and_play.sh"), "включи песню Test"],
                              env=geno, text=True, capture_output=True, timeout=5)
    assert sr_badpx.returncode != 0
    time.sleep(0.25)
    assert hosts.read_text() == legacy
    st_px = subprocess.run(["sh", str(gapp / "scripts/spotify-network.sh"), "status"],
                           env={**geno, "SOLOIST_NET_CONF": str(net_conf)}, text=True, capture_output=True, check=True)
    # Restore credentialed proxy to verify masking in status output
    (gapp / "spotify_api.conf").write_text(
        "SPOTIFY_CLIENT_ID=cid\nSPOTIFY_CLIENT_SECRET=sec\n"
        "SPOTIFY_API_PROXY='socks5h://user:secret@127.0.0.1:18081'\n"
    )
    st_px = subprocess.run(["sh", str(gapp / "scripts/spotify-network.sh"), "status"],
                           env=geno, text=True, capture_output=True, check=True)
    assert "api_proxy=socks5h://***@127.0.0.1:18081" in st_px.stdout and "secret" not in st_px.stdout, st_px.stdout
    print("PASS geo-block 403 detection and SPOTIFY_API_PROXY routing")


if __name__ == "__main__":
    main()
