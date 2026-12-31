#!/usr/bin/env python3
"""Verify YAM v2 path resolution across soloist-bridge C code and shell scripts."""
import os
import pathlib
import signal
import subprocess
import tarfile
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "src/soloist-bridge.c").read_text()
TEXT_SOURCE = (ROOT / "src/text-json.h").read_text()

part_paths = SOURCE[
    SOURCE.index("static int is_yam_mode = 0;") :
    SOURCE.index("#ifndef LED_FX_NONE")
]
part_mem = TEXT_SOURCE[
    TEXT_SOURCE.index("static int mem_equal") :
    TEXT_SOURCE.index("/* Word-boundary helpers.")
]
part_init = SOURCE[
    SOURCE.index("static void join_path(char *dst, unsigned long max, const char *a, const char *b) {") :
    SOURCE.index("void _start(void)")
]

C_PREFIX = r"""
#define _POSIX_C_SOURCE 200809L
#define SOLOIST_HOST_TEST 1
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static long sys_clone(unsigned long f, void *s) { (void)f; (void)s; return fork(); }
static long sys_wait4(int p, int *s, int o, void *r) { (void)r; long n = waitpid(p, s, o); return n < 0 ? -errno : n; }
static int sys_execve(const char *p, const char *const a[], const char *const e[]) { return execve(p, (char *const *)a, (char *const *)e); }
static void sys_exit(int n) { _exit(n); }
static int sys_open(const char *p, int f, int m) { return open(p, f, m); }
static long sys_read(int f, void *b, unsigned long n) { long r = read(f, b, n); return r < 0 ? -errno : r; }
static long sys_write(int f, const void *b, unsigned long n) { return write(f, b, n); }
static int sys_close(int f) { return close(f); }
static int sys_rename(const char *a, const char *b) { return rename(a, b); }
static int sys_mkdir(const char *p, int m) { return mkdir(p, m); }
static int sys_signal_default(int s) { return signal(s, SIG_DFL) == SIG_ERR ? -1 : 0; }
static int sys_pipe(int f[2]) { if (pipe(f) < 0) return -1; fcntl(f[0], F_SETFL, O_NONBLOCK); return 0; }
static int sys_dup3(int from, int to) { return dup2(from, to); }
static long sys_readlinkat(const char *path, char *buf, unsigned long sz) { return readlink(path, buf, sz); }
static unsigned long str_len(const char *s) { return s ? strlen(s) : 0; }
static int str_equal(const char *a, const char *b) { return !strcmp(a, b); }
static int str_contains(const char *h, const char *n) { return (h && n && strstr(h, n)) ? 1 : 0; }
static void log_msg(const char *s) { fputs(s, stderr); }
static int64_t now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000 + t.tv_nsec / 1000000; }
"""

C_DRIVER = r"""
int main(void) {
    init_runtime_paths();
    printf("MODE=%d\n", is_yam_mode);
    printf("CTRL=%s\n", get_controller_sh());
    printf("CENSOR=%s\n", get_censor_path());
    printf("REQ=%s\n", get_requests_dir());
    printf("CONF=%s\n", get_conf_path());
    printf("LED_STATE=%s\n", get_led_state_path());
    printf("LED_REQ=%s\n", get_led_req_path());
    printf("TRACK=%s\n", g_track_path);
    run_controller("shuffle", "on");
    struct timespec tick = {0, 20000000};
    for (int i = 0; i < 40; i++) {
        service_controllers();
        nanosleep(&tick, 0);
    }
    return 0;
}
"""


def test_c_yam_paths():
    with tempfile.TemporaryDirectory(prefix="soloist-yam-c-") as d:
        tmp = pathlib.Path(d)
        yam_root = tmp / "yam"
        pkg_dir = yam_root / "pkgs/horohi/soloist/1.3.6"
        pkg_share = pkg_dir / "share/horohi.soloist"
        etc_dir = yam_root / "etc"
        var_dir = yam_root / "var"
        run_dir = tmp / "run"

        (pkg_share / "scripts").mkdir(parents=True)
        etc_dir.mkdir(parents=True)
        var_dir.mkdir(parents=True)
        run_dir.mkdir(parents=True)

        env_capture = tmp / "captured_env"
        (pkg_share / "scripts/control.sh").write_text(
            f"""#!/bin/sh
printf '%s\\n' \
  "YAM_ROOT=${{YAM_ROOT-}}" \
  "YAM_PKG=${{YAM_PKG-}}" \
  "YAM_ETC=${{YAM_ETC-}}" \
  "YAM_VAR=${{YAM_VAR-}}" \
  "YAM_RUN=${{YAM_RUN-}}" \
  "LD_LIBRARY_PATH=${{LD_LIBRARY_PATH-unset}}" \
  "LD_PRELOAD=${{LD_PRELOAD-unset}}" > "{env_capture}"
[ "${{SOLOIST_BRIDGE_ADMISSION:-}}" != 1 ] || printf A >&3
"""
        )

        # Strip unused helper stub lines beyond init_runtime_paths if present
        c_src = C_PREFIX + part_paths + part_mem + part_init + C_DRIVER
        (tmp / "test_yam.c").write_text(c_src)
        exe = tmp / "test_yam"
        subprocess.run(
            ["cc", "-std=c99", "-Wno-unused-function", str(tmp / "test_yam.c"), "-o", str(exe)],
            check=True,
        )

        env = {
            "PATH": os.environ.get("PATH", "/bin:/usr/bin"),
            "YAM_ROOT": str(yam_root),
            "YAM_PKG": str(pkg_dir),
            "YAM_ETC": str(etc_dir),
            "YAM_VAR": str(var_dir),
            "YAM_RUN": str(run_dir),
            "LD_LIBRARY_PATH": "/evil/lib64",
            "LD_PRELOAD": "/evil/duck.so",
        }
        res = subprocess.run([str(exe)], env=env, capture_output=True, text=True, check=True)
        lines = dict(line.split("=", 1) for line in res.stdout.strip().splitlines() if "=" in line)

        assert lines["MODE"] == "1", lines
        assert lines["CTRL"] == str(pkg_share / "scripts/control.sh"), lines
        assert lines["CENSOR"] == str(var_dir / "horohi.soloist/censorship"), lines
        assert lines["REQ"] == str(var_dir / "horohi.soloist/requests"), lines
        assert lines["CONF"] == str(etc_dir / "horohi.soloist/spotify_api.conf"), lines
        assert lines["LED_STATE"] == str(var_dir / "horohi.soloist/requests/led_state"), lines
        assert lines["LED_REQ"] == str(var_dir / "horohi.soloist/requests/led"), lines
        assert lines["TRACK"] == str(var_dir / "horohi.soloist/requests/track"), lines
        assert (var_dir / "horohi.soloist/requests").is_dir()

        captured = env_capture.read_text()
        assert f"YAM_PKG={pkg_dir}" in captured, captured
        assert f"YAM_VAR={var_dir}" in captured, captured
        assert f"YAM_ETC={etc_dir}" in captured, captured
        assert "LD_LIBRARY_PATH=unset" in captured, captured
        assert "LD_PRELOAD=unset" in captured, captured
        print("PASS C bridge YAM v2 /proc/self/environ path & child envp tests")


def test_shell_yam_layout():
    with tempfile.TemporaryDirectory(prefix="soloist-yam-sh-") as d:
        tmp = pathlib.Path(d)
        yam_root = tmp / "yam"
        pkg_dir = yam_root / "pkgs/horohi/soloist/1.3.6"
        pkg_share = pkg_dir / "share/horohi.soloist"
        (pkg_dir / "bin").mkdir(parents=True)
        (pkg_share / "bin").mkdir(parents=True)
        (pkg_share / "scripts").mkdir(parents=True)
        (pkg_share / "lib64").mkdir(parents=True)
        (yam_root / "bin").mkdir(parents=True)
        (yam_root / "share").mkdir(parents=True)

        for name in (
            "control.sh",
            "request_state.sh",
            "search_and_play.sh",
            "soloist-cli",
            "yam-postinstall.sh",
        ):
            dst = pkg_share / "scripts" / name
            dst.write_text((ROOT / "scripts" / name).read_text())
            dst.chmod(0o755)

        (pkg_share / "config.env.example").write_text((ROOT / "config.env.example").read_text())
        (pkg_share / "spotify_api.conf.example").write_text((ROOT / "spotify_api.conf.example").read_text())
        (pkg_share / "version").write_text("v1.3.6\n")

        # Mock soloist & curl inside pkg_share/bin
        mock_soloist = pkg_share / "bin/soloist"
        mock_soloist.write_text('#!/bin/sh\necho "$@" >> "${0%/bin/soloist}/calls"\n')
        mock_soloist.chmod(0o755)

        # Install YAM-style symlinks: bin/soloist -> cli, share/horohi.soloist -> pkg_share
        (pkg_dir / "bin/soloist").write_text((ROOT / "scripts/soloist-cli").read_text())
        (pkg_dir / "bin/soloist").chmod(0o755)
        (pkg_dir / "bin/soloist-postinstall").write_text((ROOT / "scripts/yam-postinstall.sh").read_text())
        (pkg_dir / "bin/soloist-postinstall").chmod(0o755)
        (yam_root / "bin/soloist").symlink_to(pkg_dir / "bin/soloist")
        (yam_root / "share/horohi.soloist").symlink_to(pkg_share)

        env = {
            "PATH": "/bin:/usr/bin",
            "YAM_ROOT": str(yam_root),
            "YAM_PKG": str(pkg_dir),
            "YAM_ETC": "/data/yam/etc",  # intentionally mimics stock platform YAML during --root sandbox
            "YAM_VAR": "/data/yam/var",
            "YAM_RUN": str(tmp / "run"),
        }
        # 1. Sandbox postinstall must honor YAM_ROOT instead of writing /data/yam
        subprocess.run([str(pkg_dir / "bin/soloist-postinstall")], env=env, check=True)
        assert (yam_root / "etc/horohi.soloist/config.env").is_file()
        assert (yam_root / "etc/horohi.soloist/spotify_api.conf.example").is_file()
        assert (yam_root / "var/horohi.soloist/requests").is_dir()

        # 2. Invoking symlinked $YAM_ROOT/bin/soloist without YAM_* env writes to $YAM_ROOT/var/horohi.soloist/requests/led
        clean_env = {"PATH": "/bin:/usr/bin"}
        subprocess.run([str(yam_root / "bin/soloist"), "led", "on"], env=clean_env, check=True)
        assert (yam_root / "var/horohi.soloist/requests/led").read_text() == "1\n"

        # 3. control.sh writes generation & lock into $YAM_ROOT/var/horohi.soloist/requests
        subprocess.run(
            ["/bin/sh", str(yam_root / "share/horohi.soloist/scripts/control.sh"), "shuffle", "on"],
            env=clean_env,
            check=True,
        )
        assert (yam_root / "var/horohi.soloist/requests/control.lock").exists()

        # 4. search_and_play.sh reads favorites.uri from $YAM_ROOT/var/horohi.soloist and spotify_api.conf from $YAM_ROOT/etc/horohi.soloist
        (yam_root / "var/horohi.soloist/favorites.uri").write_text("spotify:playlist:37i9dQZF1DXcBWIGoYBM5M\n")
        subprocess.run(
            ["/bin/sh", str(yam_root / "share/horohi.soloist/scripts/search_and_play.sh"), "включи любимые треки"],
            env=clean_env,
            check=True,
        )
        calls = (pkg_share / "calls").read_text()
        assert "play spotify:playlist:37i9dQZF1DXcBWIGoYBM5M" in calls, calls
        print("PASS shell YAM v2 sandbox postinstall, CLI symlink, control.sh, and favorites.uri tests")


def test_soloist_setup():
    with tempfile.TemporaryDirectory(prefix="soloist-setup-test-") as d:
        tmp = pathlib.Path(d)
        yam_root = tmp / "yam"
        pkg_dir = yam_root / "pkgs/horohi/soloist/1.3.7"
        pkg_share = pkg_dir / "share/horohi.soloist"
        (pkg_dir / "bin").mkdir(parents=True)
        (pkg_share / "bin").mkdir(parents=True)
        (pkg_share / "scripts").mkdir(parents=True)
        (pkg_share / "lib64").mkdir(parents=True)
        (yam_root / "bin").mkdir(parents=True)
        (yam_root / "share").mkdir(parents=True)
        (yam_root / "etc/horohi.soloist").mkdir(parents=True)
        (yam_root / "var/horohi.soloist/requests").mkdir(parents=True)

        (pkg_share / "bin/soloist").write_text("#!/bin/sh\nexit 0\n")
        (pkg_share / "bin/soloist").chmod(0o755)
        (pkg_dir / "bin/soloist").write_text((ROOT / "scripts/soloist-cli").read_text())
        (pkg_dir / "bin/soloist").chmod(0o755)
        (pkg_share / "scripts/soloist-cli").write_text((ROOT / "scripts/soloist-cli").read_text())
        (pkg_share / "scripts/soloist-cli").chmod(0o755)
        (yam_root / "bin/soloist").symlink_to(pkg_dir / "bin/soloist")
        (yam_root / "share/horohi.soloist").symlink_to(pkg_share)

        hosts_file = tmp / "hosts"
        hosts_file.write_text("127.0.0.1 localhost\n")

        setup_env = {
            "PATH": "/bin:/usr/bin",
            "SOLOIST_HOSTS_FILE": str(hosts_file),
            "SOLOIST_SETUP_NO_RESTART": "1",
        }

        # 1. EOF with no configured key must exit non-zero cleanly without hanging
        res_eof = subprocess.run(
            [str(yam_root / "bin/soloist"), "setup"],
            env=setup_env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=5,
        )
        assert res_eof.returncode != 0, res_eof.stdout + res_eof.stderr

        # 2. First interactive setup: invalid key rejected -> valid key accepted, Spotify URL normalized, hosts updated
        wizard_input = "\n".join([
            "bad key!",
            "spak_test123456",
            "Гостиная Станция",
            "cid_abc123",
            "sec_xyz789",
            "https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M?si=demo",
            "y",
            "",
        ])
        res = subprocess.run(
            [str(yam_root / "bin/soloist"), "setup"],
            env=setup_env,
            input=wizard_input,
            capture_output=True,
            text=True,
            check=True,
        )
        assert "Недопустимые символы" in res.stdout, res.stdout
        cfg = (yam_root / "etc/horohi.soloist/config.env").read_text()
        assert cfg == 'API_KEY="spak_test123456"\nDEVICE_NAME="Гостиная Станция"\n', cfg
        assert ((yam_root / "etc/horohi.soloist/config.env").stat().st_mode & 0o777) == 0o600
        api_cfg = (yam_root / "etc/horohi.soloist/spotify_api.conf").read_text()
        assert api_cfg == "SPOTIFY_CLIENT_ID='cid_abc123'\nSPOTIFY_CLIENT_SECRET='sec_xyz789'\n", api_cfg
        assert ((yam_root / "etc/horohi.soloist/spotify_api.conf").stat().st_mode & 0o777) == 0o600
        assert (yam_root / "var/horohi.soloist/favorites.uri").read_text() == "spotify:playlist:37i9dQZF1DXcBWIGoYBM5M\n"
        hosts_txt = hosts_file.read_text()
        assert "5.175.161.40 accounts.spotify.com" in hosts_txt, hosts_txt

        # 3. Re-run keeping existing secrets and the market, and disabling SNI proxy
        api_cfg += "SPOTIFY_MARKET='DE'\nVOICE_MODE='remote'\n"
        (yam_root / "etc/horohi.soloist/spotify_api.conf").write_text(api_cfg)
        rerun_input = "\n".join(["", "", "", "", "n", ""])
        subprocess.run(
            [str(yam_root / "bin/soloist"), "setup"],
            env=setup_env,
            input=rerun_input,
            capture_output=True,
            text=True,
            check=True,
        )
        assert (yam_root / "etc/horohi.soloist/config.env").read_text() == cfg
        assert (yam_root / "etc/horohi.soloist/spotify_api.conf").read_text() == api_cfg
        assert (yam_root / "var/horohi.soloist/favorites.uri").read_text() == "spotify:playlist:37i9dQZF1DXcBWIGoYBM5M\n"
        hosts_after = hosts_file.read_text()
        assert "5.175.161.40" not in hosts_after and "127.0.0.1 localhost" in hosts_after, hosts_after
        assert (hosts_file.stat().st_mode & 0o777) == 0o644

        # 4. Empty usernames are rejected and an account collection is saved intact.
        favorites_input = "\n".join(["", "", "", "spotify:user::collection",
                                      "spotify:user:account_123-example.4:collection", "n", ""])
        result = subprocess.run(
            [str(yam_root / "bin/soloist"), "setup"],
            env=setup_env,
            input=favorites_input,
            capture_output=True,
            text=True,
            timeout=5,
            check=True,
        )
        assert "Не удалось распознать URI избранного" in result.stdout, result.stdout
        assert (yam_root / "var/horohi.soloist/favorites.uri").read_text() == "spotify:user:account_123-example.4:collection\n"

        # 5. Standalone /data/opt/soloist start.sh update mode
        sa_dir = tmp / "standalone"
        (sa_dir / "bin").mkdir(parents=True)
        (sa_dir / "scripts").mkdir(parents=True)
        (sa_dir / "data/requests").mkdir(parents=True)
        (sa_dir / "bin/soloist").write_text("#!/bin/sh\nexit 0\n")
        (sa_dir / "scripts/soloist-cli").write_text((ROOT / "scripts/soloist-cli").read_text())
        (sa_dir / "scripts/soloist-cli").chmod(0o755)
        (sa_dir / "start.sh").write_text(
            '#!/bin/sh\nAPI_KEY="spak_oldkey"\nnohup /data/opt/soloist/bin/soloist \\\n    -n "Old Model" \\\n    -k "$API_KEY" &\n'
        )
        (sa_dir / "start.sh").chmod(0o755)
        sa_env = dict(setup_env)
        sa_env["INSTALL_DIR"] = str(sa_dir)
        subprocess.run(
            [str(sa_dir / "scripts/soloist-cli"), "setup"],
            env=sa_env,
            input="spak_newkey\nNew Station\n\n\nn\n",
            capture_output=True,
            text=True,
            check=True,
        )
        new_start = (sa_dir / "start.sh").read_text()
        assert 'API_KEY="spak_newkey"' in new_start, new_start
        assert '-n "New Station" \\' in new_start, new_start
        assert '-k "$API_KEY"' in new_start, new_start
        print("PASS soloist setup interactive wizard (YAM v2 + Standalone + EOF + preserve)")


def test_auto_repeat_and_stale_pid_status():
    # 1. Verify C repeat_mode parsing from WS JSON options.repeat
    with tempfile.TemporaryDirectory(prefix="soloist-repeat-test-") as d:
        tmp = pathlib.Path(d)
        # Filter out run_controller/selection declarations if already in part_paths
        c_file = tmp / "test_rep.c"
        exe = tmp / "test_rep"
        # part_paths defines selection/run_controller helpers, extract through track_observation_revision or keep clean slice
        vol_source = (ROOT / "src/quasar-volume.h").read_text()
        globals_slice = SOURCE[SOURCE.index("static int spotify_is_active = 0;") : SOURCE.index('#include "text-json.h"')]
        track_slice = TEXT_SOURCE[TEXT_SOURCE.index("static void append_artist_name") : TEXT_SOURCE.index("#endif")]
        vol_slice = vol_source[vol_source.index("static int quasar_vol = -1;") : vol_source.index("#endif")]
        fx_start = SOURCE.index("#ifndef LED_FX_NONE")
        ws_slice = SOURCE[fx_start : SOURCE.index("#ifdef __aarch64__", fx_start)]
        stub_head = C_PREFIX + part_mem + globals_slice + vol_slice + track_slice + r"""
static int is_yam_mode = 0;
static int spotify_is_active_dummy = 0;
static const char *get_requests_dir(void) { return "/tmp"; }
static void run_controller(const char *a, const char *b) { (void)a; (void)b; }
static int selection_needs_observation(void) { return 0; }
static void publish_track(const char *u) { (void)u; }
""" + ws_slice + r"""
int main(void) {
    handle_soloist_ws_json("{\"type\":\"playback_state\",\"options\":{\"shuffle\":false,\"repeat\":\"track\"}}");
    if (repeat_mode != 2) return 1;
    handle_soloist_ws_json("{\"type\":\"playback_state\",\"options\":{\"shuffle\":false,\"repeat\":\"context\"}}");
    if (repeat_mode != 1) return 2;
    handle_soloist_ws_json("{\"type\":\"playback_state\",\"options\":{\"shuffle\":false,\"repeat\":\"off\"}}");
    if (repeat_mode != 0) return 3;
    printf("PASS C bridge options.repeat parser (track/context/off)\n");
    return 0;
}
"""
        c_file.write_text(stub_head)
        subprocess.run(["cc", "-std=c99", "-Wno-unused-function", str(c_file), "-o", str(exe)], check=True)
        res = subprocess.run([str(exe)], capture_output=True, text=True, check=True)
        print(res.stdout, end="")

        # 2. Verify control.sh auto-repeat dispatches 'seek 0' instead of 'next'
        app = tmp / "app"
        (app / "bin").mkdir(parents=True)
        (app / "scripts").mkdir(parents=True)
        (app / "data/requests").mkdir(parents=True)
        (app / "bin/soloist").write_text('#!/bin/sh\necho "$@" >> "' + str(tmp / "ctl_calls") + '"\n')
        (app / "bin/soloist").chmod(0o755)
        for s in ("control.sh", "request_state.sh", "soloist-cli"):
            p = app / "scripts" / s
            p.write_text((ROOT / "scripts" / s).read_text())
            p.chmod(0o755)
        (app / "data/requests/track").write_text("spotify:track:1111111111111111111111\n1\n")
        (app / "data/requests/generation").write_text("0\n")
        subprocess.run(
            ["/bin/sh", str(app / "scripts/control.sh"), "auto-repeat", "spotify:track:1111111111111111111111", "0"],
            check=True,
        )
        ctl_out = (tmp / "ctl_calls").read_text()
        assert "seek 0" in ctl_out and " next" not in ctl_out, ctl_out
        print("PASS control.sh auto-repeat dispatches seek 0 instead of next")

        # 3. Verify soloist status ignores stale PID file pointing to unrelated alive process (this python process)
        (app / "data/soloist.pid").write_text(f"{os.getpid()}\n")
        (app / "data/bridge.pid").write_text(f"{os.getpid()}\n")
        st_env = {"PATH": "/bin:/usr/bin", "INSTALL_DIR": str(app)}
        st_res = subprocess.run([str(app / "scripts/soloist-cli"), "status"], env=st_env, capture_output=True, text=True, check=True)
        assert "Soloist Daemon: " in st_res.stdout and "STOPPED" in st_res.stdout and "RUNNING" not in st_res.stdout, st_res.stdout
        print("PASS soloist status does not falsely report reused/stale PID as RUNNING")

        # 4. Verify stop.sh does not kill a running shell process named 'soloist' (e.g. soloist update/restart)
        sh_copy = tmp / "soloist"
        sh_copy.symlink_to("/bin/sh")
        cli_proc = subprocess.Popen([str(sh_copy), "-c", "sleep 5"])
        try:
            subprocess.run(["/bin/sh", str(ROOT / "scripts/stop.sh")], env=st_env, check=True, capture_output=True)
            assert cli_proc.poll() is None, "stop.sh killed unrelated shell CLI process"
        finally:
            cli_proc.terminate()
            cli_proc.wait(timeout=5)
        print("PASS stop.sh does not kill soloist CLI shell processes")


def test_ram_guard_pid_reuse():
    with tempfile.TemporaryDirectory(prefix="soloist-guard-") as d:
        tmp = pathlib.Path(d)
        state = tmp / "var/horohi.soloist"
        state.mkdir(parents=True)
        # Isolate this test from the host's unrelated Soloist processes and files.
        script = (ROOT / "scripts/stop.sh").read_text()
        script = script.replace("killall -9 soloist-bridge", "true")
        script = script.replace("/proc/[0-9]*", str(tmp / "no-proc/[0-9]*"))
        script = script.replace("/data/opt/soloist", str(tmp / "standalone"))
        script = script.replace("/tmp/soloist.yield", str(tmp / "soloist.yield"))
        stop = tmp / "stop.sh"
        stop.write_text(script)
        env = {"PATH": "/bin:/usr/bin", "YAM_VAR": str(tmp / "var"), "YAM_RUN": str(tmp / "run")}
        unrelated = subprocess.Popen(["sleep", "30"])
        try:
            (state / "ram_guard.pid").write_text(f"{unrelated.pid}\n")
            subprocess.run(["sh", str(stop)], env=env, check=True, capture_output=True)
            assert unrelated.poll() is None, "reused RAM guard PID killed an unrelated process"
        finally:
            unrelated.terminate()
            unrelated.wait(timeout=5)

        guard = subprocess.Popen(["sh", "-c", "while :; do sleep 1; done", "soloist-ram-guard"])
        try:
            (state / "ram_guard.pid").write_text(f"{guard.pid}\n")
            subprocess.run(["sh", str(stop)], env=env, check=True, capture_output=True)
            guard.wait(timeout=5)
            assert guard.returncode != 0, "actual RAM guard was not stopped"
        finally:
            if guard.poll() is None:
                guard.terminate()
                guard.wait(timeout=5)
        print("PASS stop.sh checks RAM guard identity before killing a PID")


def test_standalone_update_download_failures():
    with tempfile.TemporaryDirectory(prefix="soloist-update-") as d:
        tmp = pathlib.Path(d)
        app = tmp / "app"
        for directory in ("bin", "scripts", "lib64"):
            (app / directory).mkdir(parents=True)
        cli_text = (ROOT / "scripts/soloist-cli").read_text()
        cli_text = cli_text.replace("/data/opt/bin", str(tmp / "opt-bin"))
        cli_text = cli_text.replace("/tmp/soloist_update* /data/local/tmp/soloist_update*", str(tmp / "update-debris-*"))
        cli_text = cli_text.replace("/system/bin/getprop", str(tmp / "getprop"))
        cli = app / "bin/soloist-cli"
        cli.write_text(cli_text)
        (app / "version").write_text("v1.3.12\n")
        (app / "bin/soloist").write_text("old executable\n")
        (app / "spotify_api.conf").write_text("keep this configuration\n")
        (app / "data").mkdir()
        (app / "data/user.dat").write_text("keep this data\n")
        (app / "stop.sh").write_text(f'#!/bin/sh\ntouch "{tmp / "stopped"}"\n')
        (app / "stop.sh").chmod(0o755)
        (app / "start.sh").write_text(f'#!/bin/sh\ntouch "{tmp / "started"}"\n')
        curl = app / "bin/curl"
        curl.write_text('''#!/bin/sh
[ -z "${TEST_GITHUB_CALLED:-}" ] || touch "$TEST_GITHUB_CALLED"
case "$*" in
    *api.github.com*) printf '%s\\n' '  "tag_name": "v1.3.13",';;
    *)
        while [ "$#" -gt 0 ]; do
            if [ "$1" = -o ]; then out=$2; shift; fi
            shift
        done
        cp "$TEST_ARCHIVE" "$out"
        [ "${TEST_DOWNLOAD_FAIL:-0}" != 1 ];;
esac
''')
        curl.chmod(0o755)

        payload = tmp / "payload"
        for path in ("bin/soloist", "bin/soloist-bridge", "bin/curl", "lib64/ld-linux-aarch64.so.1",
                     "scripts/soloist-cli", "scripts/soloist-tui.sh", "scripts/control.sh", "scripts/request_state.sh",
                     "scripts/search_and_play.sh", "scripts/spotify-library.sh", "scripts/stop.sh", "scripts/status.sh",
                     "scripts/soloist-ram-guard.sh", "scripts/migrate-standalone-guard.sh",
                     "scripts/migrate-standalone-start.sh"):
            file = payload / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(cli_text if path == "scripts/soloist-cli" else "new release\n")
        for name in ("start.sh", "spotify_api.conf", "data/user.dat"):
            file = payload / name
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text("unexpected replacement\n")
        archive = tmp / "release.tar.gz"
        with tarfile.open(archive, "w:gz") as tf:
            tf.add(payload, arcname=".")
        env = {"PATH": "/bin:/usr/bin", "INSTALL_DIR": str(app), "TEST_ARCHIVE": str(archive)}

        def run_update(extra_env=None):
            return subprocess.run(["sh", str(cli), "update"], env={**env, **(extra_env or {})},
                                  capture_output=True, text=True, timeout=15)

        getprop = tmp / "getprop"
        getprop.write_text('#!/bin/sh\n[ "$1" = ro.product.device ] && printf "yandexstation_2\\n"\n')
        getprop.chmod(0o755)
        github_called = tmp / "github-called"
        result = run_update({"TEST_GITHUB_CALLED": str(github_called)})
        assert result.returncode != 0 and "Станции Макс" in result.stderr, result.stdout + result.stderr
        assert not github_called.exists()
        assert not (tmp / "stopped").exists() and not (tmp / "started").exists()
        assert (app / "bin/soloist").read_text() == "old executable\n"
        getprop.unlink()
        print("PASS Max refuses the Linux updater before contacting GitHub or touching the service")

        for extra in ({"TEST_DOWNLOAD_FAIL": "1"}, {"TEST_ARCHIVE": str(tmp / "truncated.tar.gz")}):
            (tmp / "truncated.tar.gz").write_bytes(archive.read_bytes()[:-16])
            result = run_update(extra)
            assert result.returncode != 0, result.stdout + result.stderr
            assert not (tmp / "stopped").exists(), result.stdout
            assert (app / "bin/soloist").read_text() == "old executable\n"
            assert (app / "version").read_text() == "v1.3.12\n"
            assert not list(app.glob(".soloist-update.*"))

        result = run_update()
        assert result.returncode == 0, result.stdout + result.stderr
        assert (tmp / "stopped").exists() and (tmp / "started").exists()
        assert (app / "bin/soloist").read_text() == "new release\n"
        assert (app / "spotify_api.conf").read_text() == "keep this configuration\n"
        assert (app / "data/user.dat").read_text() == "keep this data\n"
        assert "unexpected replacement" not in (app / "start.sh").read_text()
        assert (app / "version").read_text() == "v1.3.13\n"
        assert not list(app.glob(".soloist-update.*"))
        print("PASS standalone update rejects incomplete downloads before stopping the service")


def test_standalone_guard_migration():
    with tempfile.TemporaryDirectory(prefix="soloist-migrate-") as d:
        app = pathlib.Path(d)
        start = app / "start.sh"
        prefix = '#!/bin/sh\nAPI_KEY="test_private_value"\necho before\n'
        suffix = 'echo after\n'
        combined = '''# Activation & RAM cache guard
(
    # 2. RAM guard: keep audio stream cache under 16MB
    while true; do sleep 30; done
) &
'''
        separate = '''# Activation guard
(
    echo activate
) &

# RAM guard: keep tmpfs audio cache under 16MB
(
    while true; do sleep 30; done
) &
'''
        helper = ROOT / "scripts/migrate-standalone-guard.sh"
        for old in (combined, separate):
            start.write_text(prefix + old + suffix)
            subprocess.run(["sh", str(helper), str(app)], check=True)
            migrated = start.read_text()
            assert migrated.startswith(prefix) and migrated.endswith(suffix), migrated
            assert migrated.count("soloist-ram-guard.sh") == 1, migrated
            assert "ram_guard.pid" in migrated and "while true" not in migrated, migrated
            assert start.stat().st_mode & 0o777 == 0o700
            subprocess.run(["sh", str(helper), str(app)], check=True)
            assert start.read_text() == migrated

        # Refuse to overwrite an incomplete or user-modified matching block.
        original = prefix + combined.replace(") &\n", "") + suffix
        start.write_text(original)
        res = subprocess.run(["sh", str(helper), str(app)], capture_output=True)
        assert res.returncode != 0 and start.read_text() == original
        print("PASS standalone guard migration preserves settings and refuses incomplete blocks")


def test_alsa_card_name():
    with tempfile.TemporaryDirectory(prefix="soloist-card-") as d:
        tmp = pathlib.Path(d)
        cards = tmp / "cards"
        sources = ((ROOT / "scripts/soloist-service.sh").read_text(),
                   (ROOT / "install.sh").read_text())
        for idx, source in enumerate(sources):
            lines = source.splitlines()
            start = next(i for i, line in enumerate(lines) if line.startswith("CARD_NAME="))
            fragment = "\n".join(lines[start:start + 2])
            if idx == 1:
                # The installer writes this code through an unquoted heredoc.
                fragment = subprocess.run(["sh", "-c", "cat <<GENERATED\n" + fragment + "\nGENERATED\n"],
                                          capture_output=True, text=True, check=True).stdout
            fragment = fragment.replace("/proc/asound/cards", str(cards))
            for contents, expected in ((" 0 [AMLAUGESOUND   ]: AML-AUGESOUND\n", "AMLAUGESOUND"),
                                       (" 1 [OtherCard]: example\n", "OtherCard"),
                                       ("no soundcards\n", "default")):
                cards.write_text(contents)
                result = subprocess.run(["sh", "-c", fragment + '\nprintf "%s" "$CARD_NAME"'],
                                        capture_output=True, text=True, check=True)
                assert result.stdout == expected, (idx, contents, result.stdout, result.stderr)
            cards.unlink()
            result = subprocess.run(["sh", "-c", fragment + '\nprintf "%s" "$CARD_NAME"'],
                                    capture_output=True, text=True, check=True)
            assert result.stdout == "default", (idx, result.stdout, result.stderr)
        print("PASS ALSA card IDs and fallback in YAM service and generated standalone startup")


def test_plum_external_volume():
    with tempfile.TemporaryDirectory(prefix="soloist-plum-vol-") as d:
        tmp = pathlib.Path(d)
        cards = tmp / "cards"
        cards.write_text(" 0 [AMLAUGESOUND   ]: AML-AUGESOUND\n")
        blocker = tmp / "blocker"
        blocker.write_text("x")
        sources = ((ROOT / "scripts/soloist-service.sh").read_text(),
                   (ROOT / "install.sh").read_text())
        for idx, source in enumerate(sources):
            lines = source.splitlines()
            start = next(i for i, line in enumerate(lines) if line.startswith("CARD_NAME="))
            end = next(i for i, line in enumerate(lines[start:], start) if line.startswith("export APULSE_DIAG=")) + 1
            raw_fragment = "\n".join(lines[start:end])
            plum_conf = tmp / f"alsa-plum-{idx}.conf"
            for compat_val, expected in (("yandex,plum", f"soloist48:0:{plum_conf}"),
                                         ("yandex,micro", "plug:default:1:")):
                if idx == 1:
                    fragment = subprocess.run(
                        ["sh", "-c", f'DT_COMPAT="{compat_val}"\ncat <<GENERATED\n' + raw_fragment + "\nGENERATED\n"],
                        capture_output=True, text=True, check=True,
                    ).stdout
                else:
                    fragment = f'COMPAT="{compat_val}"\n' + raw_fragment
                fragment = fragment.replace("/proc/asound/cards", str(cards))
                res = subprocess.run(
                    ["sh", "-c", fragment + '\nprintf "%s:%s:%s" "$APULSE_PLAYBACK_DEVICE" "$APULSE_EXTERNAL_VOLUME" "${ALSA_CONFIG_PATH:-}"'],
                    env={**os.environ, "SOLOIST_PLUM_ALSA_CONF": str(plum_conf)},
                    capture_output=True, text=True, check=True,
                )
                assert res.stdout == expected, (idx, compat_val, res.stdout, res.stderr)
            alsa_text = plum_conf.read_text()
            assert 'pcm "sysdefault:CARD=AMLAUGESOUND"' in alsa_text
            assert "rate 48000" in alsa_text and "format S16_LE" in alsa_text and "channels 2" in alsa_text
            fb_fragment = (f'DT_COMPAT="yandex,plum"\ncat <<GENERATED\n{raw_fragment}\nGENERATED\n' if idx == 1 else f'COMPAT="yandex,plum"\n{raw_fragment}')
            if idx == 1:
                fb_fragment = subprocess.run(["sh", "-c", fb_fragment], capture_output=True, text=True, check=True).stdout
            fb_fragment = fb_fragment.replace("/proc/asound/cards", str(cards))
            fb_res = subprocess.run(
                ["sh", "-c", fb_fragment + '\nprintf "%s:%s:%s" "$APULSE_PLAYBACK_DEVICE" "$APULSE_EXTERNAL_VOLUME" "${ALSA_CONFIG_PATH:-}"'],
                env={**os.environ, "SOLOIST_PLUM_ALSA_CONF": str(blocker / "sub/alsa-plum.conf")},
                capture_output=True, text=True, check=True,
            )
            assert fb_res.stdout == "sysdefault:CARD=AMLAUGESOUND:0:", fb_res.stdout
        service_lines = (ROOT / "scripts/soloist-service.sh").read_text().splitlines()
        s_start = next(i for i, line in enumerate(service_lines) if line.startswith("CARD_NAME="))
        s_end = next(i for i, line in enumerate(service_lines[s_start:], s_start) if line.startswith("export APULSE_DIAG=")) + 1
        service_body = "\n".join(service_lines[s_start:s_end]).replace("/proc/asound/cards", str(cards))
        service_frag = 'COMPAT="yandex,micro"\nAPULSE_EXTERNAL_VOLUME=0\n' + service_body
        override_res = subprocess.run(
            ["sh", "-c", service_frag + '\nprintf "%s:%s" "$APULSE_PLAYBACK_DEVICE" "$APULSE_EXTERNAL_VOLUME"'],
            capture_output=True, text=True, check=True,
        )
        assert override_res.stdout == "plug:default:0", (override_res.stdout, override_res.stderr)
        plum_custom_frag = 'COMPAT="yandex,plum"\nAPULSE_PLAYBACK_DEVICE="custom48"\nALSA_CONFIG_PATH="/etc/custom48.conf"\n' + service_body
        plum_override_res = subprocess.run(
            ["sh", "-c", plum_custom_frag + '\nprintf "%s:%s:%s" "$APULSE_PLAYBACK_DEVICE" "$APULSE_EXTERNAL_VOLUME" "${ALSA_CONFIG_PATH:-}"'],
            capture_output=True, text=True, check=True,
        )
        assert plum_override_res.stdout == "custom48:0:/etc/custom48.conf", plum_override_res.stdout
        print("PASS plum configures 48kHz S16_LE PCM with APULSE_EXTERNAL_VOLUME=0 and honors overrides")


def test_standalone_start_migration():
    helper = ROOT / "scripts/migrate-standalone-start.sh"
    with tempfile.TemporaryDirectory(prefix="soloist-start-mig-") as d:
        app = pathlib.Path(d) / "app"
        app.mkdir()
        start = app / "start.sh"
        env_micro = {"PATH": "/bin:/usr/bin", "SOLOIST_DT_COMPAT": "yandex,micro"}
        env_plum = {"PATH": "/bin:/usr/bin", "SOLOIST_DT_COMPAT": "yandex,plum"}

        # 1. Legacy v1.0.0 start.sh without LD_LIBRARY_PATH line continuation
        v100 = '''#!/bin/sh
export LD_LIBRARY_PATH=/data/opt/soloist/lib64:$LD_LIBRARY_PATH
export APULSE_PLAYBACK_DEVICE=plug:default
export APULSE_DIAG=0

API_KEY="k_v100"

nohup /data/opt/soloist/bin/soloist \\
    -n "Old Speaker" \\
    -k "$API_KEY" \\
    -D /data/opt/soloist/data > /tmp/soloist.log 2>&1 &
'''
        start.write_text(v100)
        subprocess.run(["sh", str(helper), str(app)], env=env_micro, check=True)
        subprocess.run(["sh", "-n", str(start)], check=True)
        migrated = start.read_text()
        assert 'API_KEY="k_v100"' in migrated and '-n "Old Speaker"' in migrated, migrated
        assert "export APULSE_EXTERNAL_VOLUME=1" in migrated, migrated
        assert "export APULSE_YIELD_PATH=/tmp/soloist.yield" in migrated, migrated
        assert f'export ALSA_PLUGIN_DIR="{app}/lib64/alsa-lib"' in migrated, migrated
        assert f'"{app}/lib64/libsoloist_duck.so"' in migrated, migrated
        assert 'LD_PRELOAD="$DUCK_PRELOAD" \\\nnohup ' in migrated, migrated
        assert start.stat().st_mode & 0o777 == 0o700
        subprocess.run(["sh", str(helper), str(app)], env=env_micro, check=True)
        assert start.read_text() == migrated

        # 2. Legacy v1.3.0 start.sh with LD_LIBRARY_PATH continuation before nohup and broken CARD_NAME
        v130_exact = (
            '#!/bin/sh\n'
            'CARD_NAME=$(cat /proc/asound/cards 2>/dev/null | awk \'/\\[/{print $2; exit}\' || echo "default")\n'
            'export APULSE_PLAYBACK_DEVICE="plug:default"\n'
            'export APULSE_DIAG=0\n'
            'API_KEY="k_v130"\n'
            'LD_LIBRARY_PATH="/data/opt/soloist/lib64" \\\n'
            'nohup /data/opt/soloist/bin/soloist \\\n'
            '    -n "Lite 1" \\\n'
            '    -k "$API_KEY" > /tmp/soloist.log 2>&1 &\n'
        )
        start.write_text(v130_exact)
        subprocess.run(["sh", str(helper), str(app)], env=env_micro, check=True)
        subprocess.run(["sh", "-n", str(start)], check=True)
        m130 = start.read_text()
        assert "awk -F'[][]'" in m130 and 'awk \'/\\[/{print $2; exit}\'' not in m130, m130
        assert 'export APULSE_YIELD_PATH=/tmp/soloist.yield' in m130, m130
        assert 'LD_LIBRARY_PATH="/data/opt/soloist/lib64" \\\nLD_PRELOAD="$DUCK_PRELOAD" \\\nnohup ' in m130, m130
        assert m130.index("export APULSE_EXTERNAL_VOLUME=1") < m130.index('LD_LIBRARY_PATH="/data/opt/soloist/lib64" \\'), m130
        subprocess.run(["sh", str(helper), str(app)], env=env_micro, check=True)
        assert start.read_text() == m130

        # 3. Legacy v1.3.13 start.sh on plum: flips APULSE_EXTERNAL_VOLUME=1 -> 0 and fixes CARD_NAME without duplicating preload
        v1313_plum = (
            '#!/bin/sh\n'
            'CARD_NAME=$(cat /proc/asound/cards 2>/dev/null | awk \'/\\[/{print $2; exit}\' || echo "default")\n'
            'export APULSE_PLAYBACK_DEVICE="sysdefault:CARD=$CARD_NAME"\n'
            'export APULSE_DIAG=0\n'
            'export APULSE_EXTERNAL_VOLUME=1\n'
            'export APULSE_YIELD_PATH=/tmp/soloist.yield\n'
            'export ALSA_PLUGIN_DIR=/data/opt/soloist/lib64/alsa-lib\n'
            'DUCK_PRELOAD=""\n'
            '[ -f "/data/opt/soloist/lib64/libsoloist_duck.so" ] && DUCK_PRELOAD="/data/opt/soloist/lib64/libsoloist_duck.so"\n'
            'LD_LIBRARY_PATH="/data/opt/soloist/lib64" \\\n'
            'LD_PRELOAD="$DUCK_PRELOAD" \\\n'
            'nohup /data/opt/soloist/bin/soloist \\\n'
            '    -n "Lite 2" > /tmp/soloist.log 2>&1 &\n'
        )
        start.write_text(v1313_plum)
        subprocess.run(["sh", str(helper), str(app)], env=env_plum, check=True)
        subprocess.run(["sh", "-n", str(start)], check=True)
        mplum = start.read_text()
        assert "export APULSE_EXTERNAL_VOLUME=0" in mplum and "export APULSE_EXTERNAL_VOLUME=1" not in mplum, mplum
        assert 'export APULSE_PLAYBACK_DEVICE="soloist48"' in mplum and "ALSA_CONFIG_PATH=" in mplum, mplum
        assert mplum.count("LD_PRELOAD=") == 1 and "awk -F'[][]'" in mplum, mplum
        subprocess.run(["sh", str(helper), str(app)], env=env_plum, check=True)
        assert start.read_text() == mplum

        # 4. User custom ALSA_CONFIG_PATH on plum must stay untouched
        custom_plum = mplum.replace('export ALSA_CONFIG_PATH="$_plum_alsa"', 'export ALSA_CONFIG_PATH="/data/opt/soloist/alsa48.conf"')
        start.write_text(custom_plum)
        subprocess.run(["sh", str(helper), str(app)], env=env_plum, check=True)
        assert start.read_text() == custom_plum

        # 4. Unrecognized custom start.sh is left untouched
        custom = '#!/bin/sh\necho custom runner\n'
        start.write_text(custom)
        subprocess.run(["sh", str(helper), str(app)], env=env_micro, check=True)
        assert start.read_text() == custom
        print("PASS standalone start.sh migration handles v1.0.0, v1.3.0 continuation, plum extvol, and custom scripts")


def test_cucumber_dmix_fix_config():
    with tempfile.TemporaryDirectory(prefix="soloist-cucumber-") as d:
        tmp = pathlib.Path(d)
        cards = tmp / "cards"
        cards.write_text(" 0 [AMLAUGESOUND   ]: AML-AUGESOUND\n")

        # 1. scripts/soloist-service.sh
        s_lines = (ROOT / "scripts/soloist-service.sh").read_text().splitlines()
        s_start = next(i for i, line in enumerate(s_lines) if line.startswith("CARD_NAME="))
        s_end = next(i for i, line in enumerate(s_lines[s_start:], s_start) if line.startswith("export APULSE_YIELD_PATH")) + 1
        s_body = "\n".join(s_lines[s_start:s_end]).replace("/proc/asound/cards", str(cards))
        no_asound = tmp / "no-libasound"
        no_shm = tmp / "no-shm"
        res_cuc = subprocess.run(
            ["sh", "-c", 'COMPAT="yandex,cucumber"\n' + s_body + '\nprintf "%s:%s:%s" "$APULSE_PLAYBACK_DEVICE" "$APULSE_YIELD_PATH" "${SOLOIST_DMIX_FIX:-}"'],
            env={**os.environ, "SOLOIST_LIBASOUND_PATH": str(no_asound), "SOLOIST_SHM_PATH": str(no_shm)},
            capture_output=True, text=True, check=True,
        )
        assert res_cuc.stdout == "plug:default:/tmp/soloist.yield.disabled:1", res_cuc.stdout

        # Issue #52: 496-byte firmware dmix magic (0xa15ad4f0) or live 496-byte SHM keeps yield enabled on cucumber
        asound_496 = tmp / "libasound-496.so"
        asound_496.write_bytes(b"\x00\x01\xf0\xd4\x5a\xa1\x02")
        res_496 = subprocess.run(
            ["sh", "-c", 'COMPAT="yandex,cucumber"\n' + s_body + '\nprintf "%s:%s" "$APULSE_YIELD_PATH" "${SOLOIST_DMIX_FIX:-}"'],
            env={**os.environ, "SOLOIST_LIBASOUND_PATH": str(asound_496), "SOLOIST_SHM_PATH": str(no_shm)},
            capture_output=True, text=True, check=True,
        )
        assert res_496.stdout == "/tmp/soloist.yield:1", res_496.stdout

        shm_496 = tmp / "shm-496"
        shm_496.write_text("key shmid perms size\n1024 0 666 496\n")
        res_shm = subprocess.run(
            ["sh", "-c", 'COMPAT="yandex,cucumber"\n' + s_body + '\nprintf "%s:%s" "$APULSE_YIELD_PATH" "${SOLOIST_DMIX_FIX:-}"'],
            env={**os.environ, "SOLOIST_LIBASOUND_PATH": str(no_asound), "SOLOIST_SHM_PATH": str(shm_496)},
            capture_output=True, text=True, check=True,
        )
        assert res_shm.stdout == "/tmp/soloist.yield:1", res_shm.stdout

        res_ovr = subprocess.run(
            ["sh", "-c", 'COMPAT="yandex,cucumber"\nSOLOIST_DMIX_FIX=0\nAPULSE_YIELD_PATH=/tmp/custom.yield\n' + s_body + '\nprintf "%s:%s" "$APULSE_YIELD_PATH" "$SOLOIST_DMIX_FIX"'],
            env={**os.environ, "SOLOIST_LIBASOUND_PATH": str(no_asound), "SOLOIST_SHM_PATH": str(no_shm)},
            capture_output=True, text=True, check=True,
        )
        assert res_ovr.stdout == "/tmp/custom.yield:0", res_ovr.stdout

        # 2. install.sh generated start.sh (including cd /data/opt/soloist and yam.yaml soloist-mixer.sh)
        inst_text = (ROOT / "install.sh").read_text()
        assert "\ncd /data/opt/soloist\n" in inst_text, "install.sh start.sh template must pin cwd"
        assert "soloist-mixer.sh" in (ROOT / "yam.yaml").read_text(), "yam.yaml must package soloist-mixer.sh"
        i_lines = inst_text.splitlines()
        i_start = next(i for i, line in enumerate(i_lines) if line.startswith("CARD_NAME="))
        i_end = next(i for i, line in enumerate(i_lines[i_start:], i_start) if line.startswith("export APULSE_YIELD_PATH")) + 1
        i_raw = "\n".join(i_lines[i_start:i_end])
        i_frag = subprocess.run(
            ["sh", "-c", 'DT_COMPAT="yandex,cucumber"\ncat <<GENERATED\n' + i_raw + "\nGENERATED\n"],
            capture_output=True, text=True, check=True,
        ).stdout.replace("/proc/asound/cards", str(cards))
        res_inst = subprocess.run(
            ["sh", "-c", i_frag + '\nprintf "%s:%s:%s" "$APULSE_PLAYBACK_DEVICE" "$APULSE_YIELD_PATH" "${SOLOIST_DMIX_FIX:-}"'],
            env={**os.environ, "SOLOIST_LIBASOUND_PATH": str(no_asound), "SOLOIST_SHM_PATH": str(no_shm)},
            capture_output=True, text=True, check=True,
        )
        assert res_inst.stdout == "plug:default:/tmp/soloist.yield.disabled:1", res_inst.stdout
        res_inst_496 = subprocess.run(
            ["sh", "-c", i_frag + '\nprintf "%s:%s" "$APULSE_YIELD_PATH" "${SOLOIST_DMIX_FIX:-}"'],
            env={**os.environ, "SOLOIST_LIBASOUND_PATH": str(asound_496), "SOLOIST_SHM_PATH": str(no_shm)},
            capture_output=True, text=True, check=True,
        )
        assert res_inst_496.stdout == "/tmp/soloist.yield:1", res_inst_496.stdout

        # 3. scripts/migrate-standalone-start.sh
        helper = ROOT / "scripts/migrate-standalone-start.sh"
        app = tmp / "app"
        app.mkdir()
        start = app / "start.sh"
        env_cuc = {"PATH": "/bin:/usr/bin", "SOLOIST_DT_COMPAT": "yandex,cucumber"}
        legacy_cuc = (
            '#!/bin/sh\n'
            'export APULSE_PLAYBACK_DEVICE="plug:default"\n'
            'export APULSE_DIAG=0\n'
            'export APULSE_EXTERNAL_VOLUME=1\n'
            'export APULSE_YIELD_PATH=/tmp/soloist.yield\n'
            'export ALSA_PLUGIN_DIR=/data/opt/soloist/lib64/alsa-lib\n'
            'DUCK_PRELOAD=""\n'
            '[ -f "/data/opt/soloist/lib64/libsoloist_duck.so" ] && DUCK_PRELOAD="/data/opt/soloist/lib64/libsoloist_duck.so"\n'
            'LD_LIBRARY_PATH="/data/opt/soloist/lib64" \\\n'
            'LD_PRELOAD="$DUCK_PRELOAD" \\\n'
            'nohup /data/opt/soloist/bin/soloist -n "Midi" > /tmp/soloist.log 2>&1 &\n'
        )
        start.write_text(legacy_cuc)
        subprocess.run(["sh", str(helper), str(app)], env=env_cuc, check=True)
        subprocess.run(["sh", "-n", str(start)], check=True)
        mcuc = start.read_text()
        assert "export APULSE_YIELD_PATH=/tmp/soloist.yield.disabled" in mcuc, mcuc
        assert "export SOLOIST_DMIX_FIX=1" in mcuc, mcuc
        # Idempotent re-run
        subprocess.run(["sh", str(helper), str(app)], env=env_cuc, check=True)
        assert start.read_text() == mcuc
    print("PASS cucumber enables SOLOIST_DMIX_FIX=1 and disables yield path across service, install, and migration")


def test_doctor_report():
    with tempfile.TemporaryDirectory(prefix="soloist-doctor-") as temporary:
        root = pathlib.Path(temporary)
        (root / "bin").mkdir()
        (root / "data/requests").mkdir(parents=True)
        cli = root / "soloist-cli"
        cli.write_text((ROOT / "scripts/soloist-cli").read_text()
                       .replace("/tmp/soloist-bridge.log", str(root / "bridge.log"))
                       .replace("/tmp/soloist-search.log", str(root / "search.log")))
        (root / "version").write_text("v1.3.15\n")
        (root / "start.sh").write_text('API_KEY="SECRET_SOLOIST"\n')
        sentinel = root / "side-effect"
        (root / "spotify_api.conf").write_text(
            f"SPOTIFY_CLIENT_ID='SECRET_CLIENT'\nSPOTIFY_CLIENT_SECRET='SECRET_WEB'\ntouch '{sentinel}'\n")
        (root / "bridge.log").write_text(
            '[bridge] Voice command triggered: "SECRET_QUERY"\n'
            "[bridge] Alice TTS cancelled: ALSA SHM still present or inaccessible\n")
        (root / "search.log").write_text(
            "[search] HTTP 403; playback unchanged\n[search] raw SECRET_TOKEN\n")
        (root / "soloist.log").write_text(
            "ERROR login failed with SECRET_CREDENTIAL\n")
        (root / "hosts").write_text("127.0.0.1 localhost\n")
        (root / "spotify-network.conf").write_text('SOLOIST_NETWORK_MODE="off"\n')
        (root / "data/requests/control.log").write_text(
            "[control] action=play stage=activate status=23\n"
            "[control] action=play stage=private_marker status=23\n")
        curl = root / "bin/curl"
        curl.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "${0%/*}/../curl-args"\nprintf 401\n')
        curl.chmod(0o755)
        env = {**os.environ, "INSTALL_DIR": str(root),
               "SOLOIST_LOG_FILE": str(root / "soloist.log"),
               "SOLOIST_HOSTS_FILE": str(root / "hosts")}

        for flags in (["--offline"], []):
            result = subprocess.run(["sh", str(cli), "doctor", *flags], env=env,
                                    capture_output=True, text=True, timeout=7, check=True)
            assert "Soloist v1.3.15 (Standalone)" in result.stdout, result.stdout
            assert "Soloist session: unavailable (player stopped)" in result.stdout, result.stdout
            assert "Soloist key: configured" in result.stdout, result.stdout
            assert "Spotify Web API keys: configured" in result.stdout, result.stdout
            assert "Spotify network mode: off" in result.stdout, result.stdout
            assert "Spotify hosts proxy: none" in result.stdout, result.stdout
            assert "voice_activity\ntts_waiting_for_alsa" in result.stdout, result.stdout
            assert "spotify_http_403\nsoloist_auth_failed" in result.stdout, result.stdout
            assert "control_failure action=play stage=activate status=23" in result.stdout, result.stdout
            assert "SECRET_" not in result.stdout + result.stderr
            assert "private_marker" not in result.stdout
            assert not sentinel.exists(), "doctor executed configuration"
            if flags:
                assert "Spotify API reachability: skipped" in result.stdout
                assert not (root / "curl-args").exists()
            else:
                assert "Spotify API reachability: reachable (HTTP 401 without credentials)" in result.stdout
                args = (root / "curl-args").read_text().splitlines()
                assert args[0] == "-q" and args[-1] == "https://api.spotify.com/v1/me"
                assert not any("SECRET_" in arg or "Authorization" in arg for arg in args)
            assert "Hardware tier:" in result.stdout, result.stdout
            assert "Audio rate shim: missing" in result.stdout, result.stdout
            assert "LED config: visualizer=white fx=on" in result.stdout, result.stdout
            assert "Voice mode: spotify" in result.stdout, result.stdout
            assert "Input devices:" in result.stdout, result.stdout
            assert "Quasar IPC: not observed" in result.stdout, result.stdout

        # Also check Quasar IPC summary and new doctor_events rules with bridge schema/capability logs
        (root / "bridge.log").write_text(
            '[bridge] Quasar protobuf schema: direct field 3/210\n'
            '[bridge] Quasar capability active: CommandSpotterCapability\n'
            '[bridge] Native Quasar media playback detected, yielding Spotify\n'
            "[bridge] Action: ENQUEUE TRACK query='SECRET_ENQUEUE'\n"
            '[bridge] Action: RESTART TRACK (seek 0)\n'
        )
        res2 = subprocess.run(["sh", str(cli), "doctor", "--offline"], env=env,
                              capture_output=True, text=True, timeout=7, check=True)
        assert "Quasar IPC: schema=direct field 3/210 caps=CommandSpotterCapability" in res2.stdout, res2.stdout
        assert "quasar_schema_direct" in res2.stdout and "quasar_cap_CommandSpotterCapability" in res2.stdout, res2.stdout
        assert "native_media_handoff" in res2.stdout and "voice_enqueue" in res2.stdout and "voice_restart" in res2.stdout, res2.stdout
        assert "SECRET_" not in res2.stdout + res2.stderr
        print("PASS doctor reports ALSA and Spotify diagnostics without exposing secrets or running configuration")


def test_cli_voice_mode():
    with tempfile.TemporaryDirectory(prefix="soloist-mode-cli-") as temporary:
        root = pathlib.Path(temporary)
        (root / "bin").mkdir()
        (root / "data/requests").mkdir(parents=True)
        cli = root / "soloist-cli"
        cli.write_text((ROOT / "scripts/soloist-cli").read_text())
        cli.chmod(0o755)
        env = {**os.environ, "INSTALL_DIR": str(root)}

        st0 = subprocess.run(["sh", str(cli), "mode"], env=env, capture_output=True, text=True, check=True)
        assert "spotify" in st0.stdout, st0.stdout

        for target_mode in ("yandex", "remote", "spotify"):
            subprocess.run(["sh", str(cli), "mode", target_mode], env=env,
                           capture_output=True, text=True, check=True)
            assert (root / "data/requests/mode").read_text() == f"{target_mode}\n"
            assert (root / "data/requests/mode_state").read_text() == f"{target_mode}\n"
            st = subprocess.run(["sh", str(cli), "mode", "status"], env=env,
                                capture_output=True, text=True, check=True)
            assert target_mode in st.stdout, st.stdout

        bad = subprocess.run(["sh", str(cli), "mode", "invalid"], env=env,
                             capture_output=True, text=True)
        assert bad.returncode == 2
        print("PASS soloist mode CLI status, transitions, and request files")


def test_max_refusal_yam_watchdog_and_health():
    with tempfile.TemporaryDirectory(prefix="soloist-yam-rel-") as d:
        tmp = pathlib.Path(d)

        # 1. install.sh must refuse yandexstation_2 before touching /data/opt/soloist or stopping services
        fake_getprop = tmp / "getprop"
        fake_getprop.write_text('#!/bin/sh\n[ "$1" = ro.product.device ] && printf "yandexstation_2\\n"\n')
        fake_getprop.chmod(0o755)
        res_max = subprocess.run(
            ["sh", str(ROOT / "install.sh"), "--linear"],
            env={"PATH": "/bin:/usr/bin", "SOLOIST_GETPROP_BIN": str(fake_getprop)},
            capture_output=True, text=True, timeout=5,
        )
        assert res_max.returncode != 0 and "Станция Макс" in res_max.stderr, res_max.stdout + res_max.stderr

        # 2. YAM postinstall / soloist-service / yam-init must refuse dummy key launch cleanly
        yam_root = tmp / "yam"
        pkg_dir = yam_root / "pkgs/horohi/soloist/1.6.0"
        pkg_share = pkg_dir / "share/horohi.soloist"
        (pkg_dir / "bin").mkdir(parents=True)
        (pkg_share / "bin").mkdir(parents=True)
        (pkg_share / "scripts").mkdir(parents=True)
        (pkg_share / "lib64").mkdir(parents=True)
        (yam_root / "bin").mkdir(parents=True)
        (yam_root / "share").mkdir(parents=True)
        (yam_root / "etc/horohi.soloist").mkdir(parents=True)
        (yam_root / "var/horohi.soloist/requests").mkdir(parents=True)

        for name in ("soloist-service.sh", "yam-init.sh", "yam-postinstall.sh", "stop.sh", "status.sh", "soloist-cli"):
            dst = pkg_share / "scripts" / name
            dst.write_text((ROOT / "scripts" / name).read_text())
            dst.chmod(0o755)
        (pkg_share / "config.env.example").write_text((ROOT / "config.env.example").read_text())
        (pkg_dir / "bin/soloist-service").write_text((ROOT / "scripts/yam-init.sh").read_text())
        (pkg_dir / "bin/soloist-service").chmod(0o755)
        (pkg_dir / "bin/soloist-postinstall").write_text((ROOT / "scripts/yam-postinstall.sh").read_text())
        (pkg_dir / "bin/soloist-postinstall").chmod(0o755)
        (yam_root / "share/horohi.soloist").symlink_to(pkg_share)

        svc_res = subprocess.run(
            ["sh", str(pkg_share / "scripts/soloist-service.sh")],
            env={"PATH": "/bin:/usr/bin", "YAM_ROOT": str(yam_root), "YAM_PKG": str(pkg_dir),
                 "YAM_ETC": str(yam_root / "etc"), "YAM_VAR": str(yam_root / "var"), "YAM_RUN": str(tmp / "run")},
            capture_output=True, text=True, timeout=5,
        )
        assert svc_res.returncode != 0 and "требуется ключ Soloist" in svc_res.stderr, svc_res.stderr

        # yam-init run with empty API_KEY exits 0 without starting daemons (avoids crash-loop before setup)
        common_yam_env = {
            "PATH": "/bin:/usr/bin",
            "YAM_ROOT": str(yam_root), "YAM_PKG": str(pkg_dir),
            "YAM_ETC": str(yam_root / "etc"), "YAM_VAR": str(yam_root / "var"), "YAM_RUN": str(tmp / "run"),
            "SOLOIST_LEGACY_START_FILE": str(tmp / "no-start.sh"),
            "SOLOIST_START_SETTLE": "0.1", "SOLOIST_BRIDGE_SETTLE": "0.1", "SOLOIST_WATCHDOG_SLEEP": "0.1",
        }
        empty_run = subprocess.run(
            ["sh", str(pkg_dir / "bin/soloist-service"), "run"],
            env=common_yam_env, capture_output=True, text=True, timeout=5,
        )
        assert empty_run.returncode == 0 and "требуется ключ Soloist" in empty_run.stderr

        # soloist status shows clear message when key is missing and player is stopped
        st_missing = subprocess.run(
            ["sh", str(pkg_share / "scripts/soloist-cli"), "status"],
            env={"PATH": "/bin:/usr/bin", "INSTALL_DIR": str(pkg_share),
                 "YAM_ROOT": str(yam_root), "YAM_ETC": str(yam_root / "etc"), "YAM_VAR": str(yam_root / "var")},
            capture_output=True, text=True, timeout=5, check=True,
        )
        assert "требуется ключ Soloist" in st_missing.stdout, st_missing.stdout

        # 3. Compile tiny C daemons named soloist & soloist-bridge so pid_alive verifies watchdog exit 1 on crash
        sleeper_c = tmp / "sleeper.c"
        sleeper_c.write_text('#include <string.h>\n#include <unistd.h>\nint main(int argc, char **argv){ if (argc > 1 && (strcmp(argv[1], "ctl") == 0 || strcmp(argv[1], "--help") == 0)) return 0; for(;;) sleep(30); }\n')
        for bname in ("soloist", "soloist-bridge"):
            subprocess.run(["cc", str(sleeper_c), "-o", str(pkg_share / "bin" / bname)], check=True)
        (yam_root / "etc/horohi.soloist/config.env").write_text('API_KEY="spak_real_key"\nDEVICE_NAME="Test"\n')

        wd = subprocess.Popen(["sh", str(pkg_dir / "bin/soloist-service"), "run"], env=common_yam_env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 5
            bridge_pid_f = yam_root / "var/horohi.soloist/bridge.pid"
            solo_pid_f = yam_root / "var/horohi.soloist/soloist.pid"
            while time.monotonic() < deadline and not (bridge_pid_f.exists() and solo_pid_f.exists()):
                time.sleep(0.05)
            time.sleep(0.3)
            bpid = int(bridge_pid_f.read_text().strip())
            spid = int(solo_pid_f.read_text().strip())
            os.kill(bpid, signal.SIGKILL)  # Simulate unexpected bridge crash
            out_wd, err_wd = wd.communicate(timeout=5)
            assert wd.returncode == 1, f"Watchdog must exit non-zero on crash: rc={wd.returncode}\n{err_wd}"
            try:
                os.kill(spid, 0)
                raise AssertionError("Surviving soloist process was not stopped after bridge crash!")
            except ProcessLookupError:
                pass
        finally:
            if wd.poll() is None:
                wd.kill()
                wd.wait()

        # Intentional SIGTERM must stop cleanly with exit 0
        wd2 = subprocess.Popen(["sh", str(pkg_dir / "bin/soloist-service"), "run"], env=common_yam_env,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            time.sleep(0.5)
            wd2.terminate()
            wd2.communicate(timeout=5)
            assert wd2.returncode == 0, f"Intentional stop must exit 0, got {wd2.returncode}"
        finally:
            if wd2.poll() is None:
                wd2.kill()
                wd2.wait()

        # 4. Standalone soloist-cli restart must report start failure and health/login state
        sa = tmp / "sa"
        (sa / "bin").mkdir(parents=True)
        (sa / "scripts").mkdir(parents=True)
        (sa / "data").mkdir(parents=True)
        (sa / "scripts/soloist-cli").write_text((ROOT / "scripts/soloist-cli").read_text())
        (sa / "stop.sh").write_text("#!/bin/sh\nexit 0\n")
        (sa / "stop.sh").chmod(0o755)
        (sa / "start.sh").write_text("#!/bin/sh\nexit 1\n")
        (sa / "bin/soloist").write_text('#!/bin/sh\n[ "$1" = --help ] && exit 0\nexit 1\n')
        (sa / "bin/soloist").chmod(0o755)
        cli_env = {"PATH": "/bin:/usr/bin", "INSTALL_DIR": str(sa), "SOLOIST_RESTART_DELAY": "0",
                   "SOLOIST_HEALTH_RETRIES": "1", "SOLOIST_HEALTH_DELAY": "0"}
        bad_r = subprocess.run(["sh", str(sa / "scripts/soloist-cli"), "restart"],
                               env=cli_env, capture_output=True, text=True)
        assert bad_r.returncode != 0 and "Готово!" not in bad_r.stdout, bad_r.stdout + bad_r.stderr

        (sa / "start.sh").write_text("#!/bin/sh\nexit 0\n")
        no_ctl = subprocess.run(["sh", str(sa / "scripts/soloist-cli"), "restart"],
                                env=cli_env, capture_output=True, text=True)
        assert no_ctl.returncode != 0 and "не отвечает" in no_ctl.stderr, no_ctl.stdout + no_ctl.stderr

        (sa / "bin/soloist").write_text('#!/bin/sh\n[ "$1" = --help ] && exit 0\necho "logged in: no"\n')
        no_login = subprocess.run(["sh", str(sa / "scripts/soloist-cli"), "restart"],
                                  env=cli_env, capture_output=True, text=True, check=True)
        assert "плеер отвечает" in no_login.stdout and "не выполнен" in no_login.stdout, no_login.stdout

    print("PASS Max refusal, YAM key/watchdog exit codes, and CLI restart health checks")


def test_yam_clock_sync_and_boot_login_recovery():
    with tempfile.TemporaryDirectory(prefix="soloist-yam-clk-") as d:
        tmp = pathlib.Path(d)
        yam_root = tmp / "yam"
        pkg_dir = yam_root / "pkgs/horohi/soloist/1.6.2"
        pkg_share = pkg_dir / "share/horohi.soloist"
        (pkg_dir / "bin").mkdir(parents=True)
        (pkg_share / "bin").mkdir(parents=True)
        (pkg_share / "scripts").mkdir(parents=True)
        (pkg_share / "lib64").mkdir(parents=True)
        (yam_root / "etc/horohi.soloist").mkdir(parents=True)
        (yam_root / "var/horohi.soloist/requests").mkdir(parents=True)
        for name in ("soloist-service.sh", "yam-init.sh", "stop.sh"):
            dst = pkg_share / "scripts" / name
            dst.write_text((ROOT / "scripts" / name).read_text())
            dst.chmod(0o755)
        (pkg_dir / "bin/soloist-service").write_text((ROOT / "scripts/yam-init.sh").read_text())
        (pkg_dir / "bin/soloist-service").chmod(0o755)
        (yam_root / "etc/horohi.soloist/config.env").write_text('API_KEY="spak_real_key"\nDEVICE_NAME="Test"\n')

        year_state = tmp / "year_count"
        year_state.write_text("0\n")
        year_script = tmp / "year.sh"
        year_script.write_text(
            f'#!/bin/sh\nn=$(cat "{year_state}"); n=$((n + 1)); echo "$n" > "{year_state}"; '
            'if [ "$n" -le 2 ]; then echo 1970; else echo 2026; fi\n'
        )
        year_script.chmod(0o755)

        starts_file = tmp / "starts"
        starts_file.write_text("0\n")
        log_file = tmp / "soloist.log"
        # Fake C daemon for soloist & soloist-bridge so /proc/<pid>/comm matches cleanly
        daemon_c = tmp / "daemon.c"
        daemon_c.write_text(
            '#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n#include <unistd.h>\n'
            'int main(int argc, char **argv) {\n'
            '    const char *sf = getenv("TEST_STARTS_FILE");\n'
            '    const char *lf = getenv("SOLOIST_LOG_FILE");\n'
            '    int s = 0;\n'
            '    if (sf) { FILE *f = fopen(sf, "r"); if (f) { fscanf(f, "%d", &s); fclose(f); } }\n'
            '    if (argc > 1 && strcmp(argv[1], "ctl") == 0) {\n'
            '        if (argc > 4 && strcmp(argv[4], "status") == 0) {\n'
            '            printf("logged in: %s\\n", s >= 2 ? "yes" : "no");\n'
            '        }\n'
            '        return 0;\n'
            '    }\n'
            '    if (argc > 1 && strcmp(argv[1], "--help") == 0) return 0;\n'
            '    if (sf && strstr(argv[0], "soloist-bridge") == NULL) {\n'
            '        s++; FILE *f = fopen(sf, "w"); if (f) { fprintf(f, "%d\\n", s); fclose(f); }\n'
            '        if (lf && s == 1) { FILE *l = fopen(lf, "w"); if (l) { fputs("1970-01-01 00:00:18.850: login failed: make sure --api-key is valid\\n", l); fclose(l); } }\n'
            '        else if (lf) { FILE *l = fopen(lf, "w"); if (l) { fputs("2026-12-04 14:27:07.628: logged in\\n", l); fclose(l); } }\n'
            '    }\n'
            '    for (;;) sleep(30);\n'
            '}\n'
        )
        for bname in ("soloist", "soloist-bridge"):
            subprocess.run(["cc", str(daemon_c), "-o", str(pkg_share / "bin" / bname)], check=True)
        # Replace soloist-service.sh so test daemon receives argv directly while logging to SOLOIST_LOG_FILE
        (pkg_share / "scripts/soloist-service.sh").write_text(
            '#!/bin/sh\nexec "' + str(pkg_share / "bin/soloist") + '" -n Test -k spak_real_key\n'
        )
        (pkg_share / "scripts/soloist-service.sh").chmod(0o755)

        env = {
            "PATH": "/bin:/usr/bin",
            "YAM_ROOT": str(yam_root), "YAM_PKG": str(pkg_dir),
            "YAM_ETC": str(yam_root / "etc"), "YAM_VAR": str(yam_root / "var"), "YAM_RUN": str(tmp / "run"),
            "TEST_STARTS_FILE": str(starts_file),
            "SOLOIST_LOG_FILE": str(log_file),
            "SOLOIST_CLOCK_YEAR_CMD": str(year_script),
            "SOLOIST_CLOCK_MIN_YEAR": "2025",
            "SOLOIST_CLOCK_WAIT_MAX": "5",
            "SOLOIST_CLOCK_POLL": "0.05",
            "SOLOIST_CLOCK_SETTLE": "0",
            "SOLOIST_START_SETTLE": "0.05",
            "SOLOIST_BRIDGE_SETTLE": "0.05",
            "SOLOIST_WATCHDOG_SLEEP": "0.05",
            "SOLOIST_LOGIN_CHECK_AFTER": "0.1",
            "SOLOIST_LOGIN_BACKOFF": "0.1",
            "SOLOIST_LOGIN_RETRIES": "2",
            "SOLOIST_LOGIN_WINDOW": "2",
            "SOLOIST_RESTART_DELAY": "0",
        }
        wd = subprocess.Popen(["sh", str(pkg_dir / "bin/soloist-service"), "run"],
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline:
                if int(starts_file.read_text().strip()) >= 2:
                    break
                time.sleep(0.05)
            assert int(starts_file.read_text().strip()) == 2, f"Expected boot retry restart; starts={starts_file.read_text()}"
            # Stable once logged in (must not keep restarting beyond start #2)
            time.sleep(0.4)
            assert int(starts_file.read_text().strip()) == 2, f"Unexpected extra restart; starts={starts_file.read_text()}"
            wd.terminate()
            _, err_wd = wd.communicate(timeout=5)
            assert wd.returncode == 0, (wd.returncode, err_wd)
            assert "Ожидание синхронизации системного времени" in err_wd, err_wd
            assert "Системное время синхронизировано" in err_wd, err_wd
            assert "Ошибка входа при старте" in err_wd, err_wd
        finally:
            if wd.poll() is None:
                wd.kill()
                wd.wait()

        # SIGTERM while waiting for clock sync exits 0 promptly
        term_env = {**env, "SOLOIST_CLOCK_YEAR_CMD": "echo 1970", "SOLOIST_CLOCK_WAIT_MAX": "30", "SOLOIST_CLOCK_POLL": "2"}
        wd_clk = subprocess.Popen(["sh", str(pkg_dir / "bin/soloist-service"), "run"],
                                  env=term_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            time.sleep(0.25)
            wd_clk.terminate()
            _, err_clk = wd_clk.communicate(timeout=2)
            assert wd_clk.returncode == 0, (wd_clk.returncode, err_clk)
        finally:
            if wd_clk.poll() is None:
                wd_clk.kill()
                wd_clk.wait()

    print("PASS YAM clock-sync wait and boot login recovery")


if __name__ == "__main__":
    test_c_yam_paths()
    test_shell_yam_layout()
    test_soloist_setup()
    test_auto_repeat_and_stale_pid_status()
    test_ram_guard_pid_reuse()
    test_standalone_update_download_failures()
    test_standalone_guard_migration()
    test_alsa_card_name()
    test_plum_external_volume()
    test_standalone_start_migration()
    test_cucumber_dmix_fix_config()
    test_doctor_report()
    test_cli_voice_mode()
    test_max_refusal_yam_watchdog_and_health()
    test_yam_clock_sync_and_boot_login_recovery()
    print("ALL YAM V2 MODE TESTS PASSED!")
