#!/usr/bin/env python3
"""End-to-end PTY and static checks for the production Soloist TUI."""
import fcntl
import os
import pathlib
import pty
import re
import select
import shutil
import struct
import subprocess
import tempfile
import termios
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


class PtySession:
    """Managed PTY child session with ANSI-stripped regex waits."""

    def __init__(self, cmd, env):
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 32, 100, 0, 0))
        self.master = master
        self.proc = subprocess.Popen(cmd, env=env, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
        os.close(slave)
        self.buf = bytearray()

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait()
        os.close(self.master)

    def clear(self):
        self.buf.clear()

    def send(self, text):
        os.write(self.master, text.encode("utf-8"))

    def read_until(self, pattern, label="", timeout=6.0):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            r, _, _ = select.select([self.master], [], [], 0.05)
            if self.master in r:
                try:
                    chunk = os.read(self.master, 4096)
                    if not chunk:
                        break
                    self.buf.extend(chunk)
                except OSError:
                    break
            text = ANSI_RE.sub("", self.buf.decode("utf-8", "replace"))
            if re.search(pattern, text):
                return text
        tail = ANSI_RE.sub("", self.buf.decode("utf-8", "replace"))[-1500:]
        raise AssertionError(f"[{label}] Timeout waiting for {pattern!r}. Tail:\n{tail}")

    def wait(self, timeout=5):
        return self.proc.wait(timeout=timeout)


def test_syntax_and_no_demo_code():
    for rel in ("scripts/soloist-tui.sh", "install.sh", "scripts/soloist-cli"):
        path = ROOT / rel
        subprocess.run(["sh", "-n", str(path)], check=True)
        text = path.read_text()
        for forbidden in ("--demo", "DEMO_FLAG", "demo_spotify_user", "spak_demo"):
            assert forbidden not in text, f"Found {forbidden!r} in {rel}"
    print("PASS static syntax check and zero demo code in TUI/installer/CLI")


def test_yam_setup_tui_with_oauth():
    with tempfile.TemporaryDirectory(prefix="soloist-tui-yam-") as d:
        tmp = pathlib.Path(d)
        yam_root = tmp / "yam"
        pkg_dir = yam_root / "pkgs/horohi/soloist/1.6.0"
        pkg_share = pkg_dir / "share/horohi.soloist"
        for sub in ("bin", "scripts"):
            (pkg_share / sub).mkdir(parents=True)
        (pkg_dir / "bin").mkdir(parents=True)
        (yam_root / "bin").mkdir(parents=True)
        (yam_root / "share").mkdir(parents=True)
        (yam_root / "etc/horohi.soloist").mkdir(parents=True)
        (yam_root / "var/horohi.soloist/requests").mkdir(parents=True)

        for name in ("soloist-cli", "soloist-tui.sh", "spotify-network.sh", "spotify-search.awk"):
            dst = pkg_share / "scripts" / name
            dst.write_text((ROOT / "scripts" / name).read_text())
            dst.chmod(0o755)
        (pkg_dir / "bin/soloist").write_text((ROOT / "scripts/soloist-cli").read_text())
        (pkg_dir / "bin/soloist").chmod(0o755)
        (yam_root / "bin/soloist").symlink_to(pkg_dir / "bin/soloist")
        (yam_root / "share/horohi.soloist").symlink_to(pkg_share)
        (pkg_share / "version").write_text("v1.6.0\n")

        curl_mock = pkg_share / "bin/curl"
        curl_mock.write_text(
            "#!/usr/bin/env python3\n"
            "import pathlib, sys\n"
            "a = sys.argv[1:]\n"
            "out = pathlib.Path(a[a.index('-o') + 1])\n"
            "head = pathlib.Path(a[a.index('-D') + 1])\n"
            "head.write_text('HTTP/1.1 200 OK\\r\\n')\n"
            "if any('api/token' in x for x in a):\n"
            "    out.write_text('{\"access_token\":\"real_acc_123456\",\"refresh_token\":\"real_ref_654321\","
            "\"expires_in\":3600,\"scope\":\"user-library-modify user-library-read user-read-currently-playing\"}')\n"
            "else:\n"
            "    out.write_text('{\"id\":\"nikita_real\"}')\n"
            "print('200', end='')\n"
        )
        curl_mock.chmod(0o755)

        hosts_file = tmp / "hosts"
        hosts_file.write_text("127.0.0.1 localhost\n")

        env = {
            "PATH": "/usr/bin:/bin",
            "TERM": "dumb",
            "SOLOIST_SETUP_NO_RESTART": "1",
            "SOLOIST_HOSTS_FILE": str(hosts_file),
            "SOLOIST_NET_CANDIDATES": "5.175.161.40",
            "SOLOIST_DT_COMPAT": "yandex,micro",
        }

        with PtySession([str(yam_root / "bin/soloist"), "setup"], env) as p:
            p.read_until(r"8\.\s+Выход", "main_init")

            # Empty API key must refuse saving and keep cursor usable
            p.clear(); p.send("7")
            p.read_until(r"\[Enter\] Сохранить и перезапустить", "confirm_empty")
            p.clear(); p.send("\r")
            out = p.read_until(r"8\.\s+Выход", "reject_empty_key")
            assert "Сначала введите Soloist API Key" in out, out

            # Item 2: API Key + Device Name
            p.clear(); p.send("2")
            p.read_until(r"3\.\s+Назад в главное меню", "basic_menu")
            p.clear(); p.send("1")
            p.read_until(r"API Key", "api_prompt")
            p.clear(); p.send("spak_testkey_987654\n")
            p.read_until(r"spak_tes••••••", "api_saved")
            p.clear(); p.send("2")
            p.read_until(r"Имя устройства", "dev_prompt")
            p.clear(); p.send("My Lite Speaker\n")
            p.read_until(r"My Lite Speaker", "dev_saved")
            p.clear(); p.send("q")
            p.read_until(r"8\.\s+Выход", "back_main_from_basic")

            # Item 3: Web API + real mock OAuth + SPOTIFY_MARKET
            p.clear(); p.send("3")
            p.read_until(r"4\.\s+Назад в главное меню", "web_menu")
            p.clear(); p.send("1")
            p.read_until(r"Client ID", "cid_prompt")
            p.clear(); p.send("cid_real_123\n")
            p.read_until(r"Client Secret", "sec_prompt")
            p.clear(); p.send("sec_real_456\n")
            p.read_until(r"cid_real••••••", "web_saved")

            # Launch OAuth wizard (2)
            p.clear(); p.send("2")
            out = p.read_until(r"Callback URL", "oauth_screen")
            m = re.search(r"&state=([0-9a-f]+)&show_dialog=true", out)
            assert m, f"Missing state in OAuth URL:\n{out}"
            state = m.group(1)

            # Bad state rejected
            p.clear(); p.send("http://127.0.0.1:8888/callback?code=c1&state=wrong\n")
            out = p.read_until(r"Callback URL", "oauth_bad_state")
            assert "Проверка state не прошла" in out

            # Valid state + code -> mock curl exchange
            p.clear(); p.send(f"http://127.0.0.1:8888/callback?code=authcode777&state={state}\n")
            out = p.read_until(r"Нажмите Enter", "oauth_ok")
            assert "@nikita_real" in out, out
            p.clear(); p.send("\r")
            p.read_until(r"подключён \(@nikita_real\)", "oauth_badge")

            # Market -> DE via Down + Space
            p.clear(); p.send("\x1b[B")
            p.read_until(r"▸\s+3\.\s+Регион каталога", "web_cursor_3")
            p.clear(); p.send(" ")
            p.read_until(r"\[DE\]", "market_de")
            p.clear(); p.send("q")
            p.read_until(r"8\.\s+Выход", "back_main_from_web")

            # Item 4: Favorites URL normalized
            p.clear(); p.send("4")
            p.read_until(r"Ссылка или URI плейлиста", "fav_prompt")
            p.clear(); p.send("https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M?si=abc\n")
            p.read_until(r"spotify:playlist:37i9dQZF1DXcBWIGoYBM5M", "fav_saved")

            # Item 6: Advanced LED/FX/Voice Mode
            p.clear(); p.send("6")
            p.read_until(r"5\.\s+Назад в главное меню", "adv_menu")
            p.clear(); p.send(" ")  # LED_VISUALIZER -> rainbow
            p.read_until(r"LED_VISUALIZER=rainbow", "adv_led")
            p.clear(); p.send("\x1b[B")
            p.read_until(r"▸\s+2\.\s+Анимации событий", "adv_cursor_2")
            p.clear(); p.send(" ")  # LED_ANIMATIONS -> off
            p.read_until(r"LED_ANIMATIONS=off", "adv_fx")
            p.clear(); p.send("\x1b[B")
            p.read_until(r"▸\s+3\.\s+Режим голоса", "adv_cursor_3")
            p.clear(); p.send(" ")  # VOICE_MODE -> remote
            p.read_until(r"VOICE_MODE=remote", "adv_voice")
            p.clear(); p.send("q")
            p.read_until(r"8\.\s+Выход", "back_main_from_adv")

            # Item 7: Save & apply
            p.clear(); p.send("7")
            p.read_until(r"\[Enter\] Сохранить и перезапустить", "confirm_ready")
            p.clear(); p.send("\r")
            done = p.read_until(r"\[q\] Выйти", "done_prompt")
            assert "=== Настройка успешно завершена! ===" in done, done
            assert "My Lite Speaker" in done, done
            p.send("q")
            assert p.wait() == 0

        etc = yam_root / "etc/horohi.soloist"
        var = yam_root / "var/horohi.soloist"
        cfg = (etc / "config.env").read_text()
        assert cfg == 'API_KEY="spak_testkey_987654"\nDEVICE_NAME="My Lite Speaker"\n', cfg
        assert ((etc / "config.env").stat().st_mode & 0o777) == 0o600

        api_cfg = (etc / "spotify_api.conf").read_text()
        for expected in (
            "SPOTIFY_CLIENT_ID='cid_real_123'",
            "SPOTIFY_CLIENT_SECRET='sec_real_456'",
            "SPOTIFY_MARKET='DE'",
            "LED_VISUALIZER='rainbow'",
            "LED_ANIMATIONS='off'",
            "VOICE_MODE='remote'",
        ):
            assert expected in api_cfg, f"Missing {expected!r} in:\n{api_cfg}"
        assert ((etc / "spotify_api.conf").stat().st_mode & 0o777) == 0o600

        oa = (var / "spotify_oauth.conf").read_text()
        assert "access_token=real_acc_123456\n" in oa and "profile_id=nikita_real\n" in oa, oa
        assert ((var / "spotify_oauth.conf").stat().st_mode & 0o777) == 0o600
        assert (var / "favorites.uri").read_text() == "spotify:playlist:37i9dQZF1DXcBWIGoYBM5M\n"
        assert (etc / "spotify-network.conf").read_text() == 'SOLOIST_NETWORK_MODE="auto"\n'
        assert (var / "requests/mode_state").read_text() == "remote\n"
        assert (var / "requests/led_state").read_text() == "on\n"
        assert (var / "requests/led_fx_state").read_text() == "off\n"
        assert (var / "requests/.led_v1312_default").read_text() == "1\n"
    print("PASS YAM v2 TUI setup wizard, mock OAuth exchange, state sync, and permissions")


def test_install_export_and_cancel():
    with tempfile.TemporaryDirectory(prefix="soloist-tui-exp-") as d:
        tmp = pathlib.Path(d)
        export_path = tmp / "tui-export.env"
        env = {
            "PATH": "/usr/bin:/bin",
            "SOLOIST_BASE_DIR": str(ROOT),
            "SOLOIST_CONF_DIR": str(tmp / "nonexistent-conf"),
            "SOLOIST_DATA_ROOT": str(tmp / "nonexistent-data"),
            "SOLOIST_DT_COMPAT": "yandex,plum",
        }

        # 1. Cancel with 'q' must exit 10 and create no file
        with PtySession(["sh", str(ROOT / "scripts/soloist-tui.sh"), "--install-export", str(export_path)], env) as p:
            out = p.read_until(r"8\.\s+Выход", "exp_cancel_init")
            assert "Yandex Station Lite 2" in out, out
            p.send("q")
            assert p.wait(timeout=3) == 10
            assert not export_path.exists()

        # 2. Fill API Key and confirm -> exits 0, writes sourceable single-quoted file (0600)
        with PtySession(["sh", str(ROOT / "scripts/soloist-tui.sh"), "--install-export", str(export_path)], env) as p:
            p.read_until(r"8\.\s+Выход", "exp_init")
            p.clear(); p.send("2")
            p.read_until(r"3\.\s+Назад в главное меню", "exp_basic")
            p.clear(); p.send("1")
            p.read_until(r"API Key", "exp_api")
            p.clear(); p.send("spak_export_111\n")
            p.read_until(r"spak_exp••••••", "exp_api_ok")
            p.clear(); p.send("q")
            p.read_until(r"8\.\s+Выход", "exp_main")
            # Item 5: Configure SPOTIFY_API_PROXY (and reject invalid URL first)
            p.clear(); p.send("5")
            p.read_until(r"4\.\s+Назад в главное меню", "exp_net_menu")
            p.clear(); p.send("2")
            p.read_until(r"URL прокси", "exp_proxy_prompt")
            p.clear(); p.send("badproxy\n")
            err_net = p.read_until(r"4\.\s+Назад в главное меню", "exp_proxy_bad")
            assert "Неверный URL прокси" in err_net, err_net
            p.clear(); p.send("2")
            p.read_until(r"URL прокси", "exp_proxy_prompt2")
            p.clear(); p.send("socks5h://127.0.0.1:18081\n")
            ok_net = p.read_until(r"4\.\s+Назад в главное меню", "exp_proxy_ok")
            assert "socks5h://127.0.0.1:18081" in ok_net, ok_net
            p.clear(); p.send("q")
            p.read_until(r"8\.\s+Выход", "exp_main_after_net")
            p.clear(); p.send("7")
            p.read_until(r"\[Enter\] Установить и запустить", "exp_confirm")
            p.send("\r")
            assert p.wait(timeout=3) == 0

        assert (export_path.stat().st_mode & 0o777) == 0o600
        res = subprocess.run(
            ["sh", "-c", f'. "{export_path}" && printf "%s:%s:%s:%s:%s:%s" "$API_KEY" "$DEVICE_NAME" "$ENABLE_SNI_PROXY" "$TUI_VOICE_MODE" "$TUI_LED_VISUALIZER" "$TUI_API_PROXY"'],
            capture_output=True, text=True, check=True,
        )
        assert res.stdout == "spak_export_111:Yandex Station Lite 2:1:spotify:white:socks5h://127.0.0.1:18081", res.stdout
    print("PASS Standalone --install-export exit 10 cancel and 0600 shell export")


def test_cli_setup_linear_flag():
    with tempfile.TemporaryDirectory(prefix="soloist-cli-lin-") as d:
        tmp = pathlib.Path(d)
        app = tmp / "app"
        (app / "bin").mkdir(parents=True)
        (app / "scripts").mkdir(parents=True)
        (app / "data/requests").mkdir(parents=True)
        (app / "bin/soloist").write_text("#!/bin/sh\nexit 0\n")
        for name in ("soloist-cli", "soloist-tui.sh"):
            shutil.copy2(ROOT / "scripts" / name, app / "scripts" / name)
        (app / "start.sh").write_text('API_KEY="spak_old"\n    -n "Old" \\\n')
        hosts = tmp / "hosts"
        hosts.write_text("127.0.0.1 localhost\n")
        env = {"PATH": "/usr/bin:/bin", "INSTALL_DIR": str(app), "SOLOIST_HOSTS_FILE": str(hosts), "SOLOIST_SETUP_NO_RESTART": "1"}

        with PtySession(["sh", str(app / "scripts/soloist-cli"), "setup", "--linear"], env) as p:
            p.read_until(r"1\. Soloist API Key", "linear_prompt")
            p.send("spak_lin_555\nLin Dev\n\n\nn\n")
            assert p.wait() == 0
        assert 'API_KEY="spak_lin_555"' in (app / "start.sh").read_text()
    print("PASS soloist setup --linear bypasses TUI in TTY mode")


def test_reset_defaults_clears_stale_api_conf_and_checks_health():
    with tempfile.TemporaryDirectory(prefix="soloist-tui-rst-") as d:
        tmp = pathlib.Path(d)
        app = tmp / "app"
        (app / "bin").mkdir(parents=True)
        (app / "scripts").mkdir(parents=True)
        (app / "data/requests").mkdir(parents=True)
        for name in ("soloist-cli", "soloist-tui.sh", "spotify-network.sh", "spotify-search.awk"):
            shutil.copy2(ROOT / "scripts" / name, app / "scripts" / name)
        (app / "scripts/soloist-tui.sh").chmod(0o755)
        (app / "start.sh").write_text('API_KEY="spak_valid_1"\ntrue \\\n    -n "Station" \\\n')
        (app / "stop.sh").write_text("#!/bin/sh\nexit 0\n")
        (app / "stop.sh").chmod(0o755)
        (app / "spotify_api.conf").write_text("LED_VISUALIZER='rainbow'\n")
        hosts = tmp / "hosts"
        hosts.write_text("127.0.0.1 localhost\n")

        # 1. Reset LED rainbow -> white while start.sh succeeds & ctl reports logged in: no
        (app / "bin/soloist").write_text(
            '#!/bin/sh\n[ "$1" = --help ] && exit 0\necho "logged in: no"\n'
        )
        (app / "bin/soloist").chmod(0o755)
        env = {
            "PATH": "/usr/bin:/bin",
            "INSTALL_DIR": str(app),
            "SOLOIST_HOSTS_FILE": str(hosts),
            "SOLOIST_NET_CANDIDATES": "5.175.161.40",
            "SOLOIST_RESTART_DELAY": "0",
            "SOLOIST_HEALTH_RETRIES": "1",
            "SOLOIST_HEALTH_DELAY": "0",
        }
        with PtySession(["sh", str(app / "scripts/soloist-cli"), "setup"], env) as p:
            p.read_until(r"8\.\s+Выход", "rst_main")
            p.clear(); p.send("6")
            p.read_until(r"\[rainbow\]", "rst_adv_init")
            p.clear(); p.send("4")  # Reset defaults
            p.read_until(r"\[white\]", "rst_adv_done")
            p.clear(); p.send("q")
            p.read_until(r"8\.\s+Выход", "rst_back")
            p.clear(); p.send("7")
            p.read_until(r"\[Enter\] Сохранить и перезапустить", "rst_confirm")
            p.clear(); p.send("\r")
            done = p.read_until(r"\[q\] Выйти", "rst_done")
            assert "=== Настройка успешно завершена! ===" in done, done
            assert "Вход в Spotify:           не выполнен" in done, done
            p.send("q")
            assert p.wait() == 0
        assert not (app / "spotify_api.conf").exists(), "Stale spotify_api.conf was not removed on reset to defaults!"

        # 2. Failed start.sh must NOT report success in TUI
        (app / "start.sh").write_text('#!/bin/sh\nAPI_KEY="spak_valid_1"\ntrue \\\n    -n "Station" \\\n&& exit 1\n')
        with PtySession(["sh", str(app / "scripts/soloist-cli"), "setup"], env) as p:
            p.read_until(r"8\.\s+Выход", "fail_main")
            p.clear(); p.send("7")
            p.read_until(r"\[Enter\] Сохранить и перезапустить", "fail_confirm")
            p.clear(); p.send("\r")
            bad = p.read_until(r"\[q\] Выйти", "fail_done")
            assert "Настройка успешно завершена" not in bad, bad
            assert "не запустилась" in bad and "плеер не отвечает" in bad, bad
            p.send("q")
            assert p.wait() == 0

    print("PASS TUI clears stale spotify_api.conf on reset and verifies post-restart player health")


if __name__ == "__main__":
    test_syntax_and_no_demo_code()
    test_yam_setup_tui_with_oauth()
    test_install_export_and_cancel()
    test_cli_setup_linear_flag()
    test_reset_defaults_clears_stale_api_conf_and_checks_health()
    print("ALL TUI TESTS PASSED!")
