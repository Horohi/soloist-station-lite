#!/usr/bin/env python3
"""Host unit & LD_PRELOAD integration tests for 'What is playing' TTS and PCM ducking."""
import os
import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
BRIDGE_SRC = (ROOT / "src" / "soloist-bridge.c").read_text(encoding="utf-8")
TEXT_SRC = (ROOT / "src" / "text-json.h").read_text(encoding="utf-8")
QIPC_SRC = (ROOT / "src" / "quasar-ipc.h").read_text(encoding="utf-8")
DUCK_SRC = ROOT / "src" / "soloist_duck.c"


def slice_between(src: str, start_marker: str, end_marker: str) -> str:
    s = src.find(start_marker)
    assert s != -1, f"Start marker not found: {start_marker}"
    e = src.find(end_marker, s)
    assert e != -1, f"End marker not found: {end_marker}"
    return src[s:e]


def run_bridge_tts_and_parser_tests() -> None:
    text_and_json_helpers = slice_between(
        TEXT_SRC,
        "static void to_lower_ru(",
        "static void append_artist_name(",
    )
    track_parser = slice_between(
        TEXT_SRC,
        "static void append_artist_name(",
        "#endif",
    )
    intent_and_voice = slice_between(
        BRIDGE_SRC,
        "static int is_web_or_culinary_intent(",
        "/* =========================================================================",
    )
    tts_func = slice_between(
        QIPC_SRC,
        "static int send_alice_tts(",
        "static void trigger_alice_suppression(",
    )
    check_tts_fn = slice_between(
        BRIDGE_SRC,
        "static int64_t g_last_error_tts_ms = 0;",
        "static uint8_t quasar_buf[65536];",
    )

    test_c = f'''
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include "duck_shm.h"

static void log_msg(const char *s) {{ (void)s; }}
static unsigned long str_len(const char *s) {{ return s ? strlen(s) : 0; }}
static int64_t mock_now = 50000;
static int64_t now_ms(void) {{ return mock_now; }}

static uint8_t written_frames[8192];
static size_t written_len = 0;
static long sys_write(int fd, const void *buf, unsigned long count) {{
    (void)fd;
    if (written_len + count <= sizeof(written_frames)) {{
        memcpy(written_frames + written_len, buf, count);
        written_len += count;
    }}
    return (long)count;
}}
static char g_mock_tts_path[256] = {{0}};
static const char *get_tts_req_path(void) {{ return g_mock_tts_path; }}
static int sys_open(const char *p, int f, int m) {{ return (p && p[0]) ? open(p, f, m) : -1; }}
static long sys_read(int fd, void *b, unsigned long c) {{ return read(fd, b, c); }}
static void sys_close(int fd) {{ if (fd >= 0) close(fd); }}
static int sys_unlink(const char *p) {{ return (p && p[0]) ? unlink(p) : 0; }}
static int mock_shm_result = -2;
static int g_mini1_shared_dmix;
static int sys_shmget(int key, unsigned long size, int shmflg) {{ (void)key; (void)size; (void)shmflg; return mock_shm_result; }}

static int cancel_calls = 0;
static int suppressed_calls = 0;
static int duck_active_state = 0;
static int yield_active_state = 0;
static int64_t g_tts_hold_until_ms = 0;
static int g_tts_speaking_seen = 0;
static int quasar_uses_f252 = -1;
static int64_t cancel_alice_until_ms = 0;
static int spotify_is_active = 0;
static int spotify_device_is_active = 0;
static int yandex_music_active = 0;
static int64_t yandex_music_handoff_ms = 0;
#define VOICE_MODE_SPOTIFY 0
#define VOICE_MODE_YANDEX  1
#define VOICE_MODE_REMOTE  2
#define VOICE_MODE_QUERY   3
static int voice_mode = VOICE_MODE_SPOTIFY;
static void persist_voice_mode(int mode) {{ (void)mode; }}
static int playback_status = 0;
static char current_track_name[128] = {{0}};
static char current_artist_name[128] = {{0}};

static void sys_msleep(long ms) {{ mock_now += ms; }}
static void send_cancel_alice(int fd) {{ (void)fd; cancel_calls++; }}
static void set_ducking(int active, int64_t now) {{ (void)now; duck_active_state = active; }}
static void set_alsa_yield(int enable, int64_t now) {{ (void)now; yield_active_state = enable; }}
static void trigger_alice_suppression(int fd, int ms) {{
    (void)fd; suppressed_calls++; g_tts_hold_until_ms = 0; cancel_alice_until_ms = mock_now + ms; set_ducking(0, mock_now); set_alsa_yield(0, mock_now);
}}
static void set_led_visualizer(int enable) {{ (void)enable; }}
#define LED_FX_NONE   0
#define LED_FX_PLAY   1
#define LED_FX_NEXT   2
#define LED_FX_PREV   3
#define LED_FX_SEARCH 4
#define LED_FX_ERROR  5
static inline void led_fx_trigger(int fx_type) {{ (void)fx_type; }}
static inline void led_fx_clear(void) {{}}
static inline int led_fx_is_skip_recent(int64_t now) {{ (void)now; return 0; }}
static inline int led_fx_is_play_recent(int64_t now) {{ (void)now; return 0; }}
static inline int led_fx_active_type(void) {{ return LED_FX_NONE; }}
static void run_controller(const char *a, const char *b) {{ (void)a; (void)b; }}
static void run_soloist_cmd(const char *a) {{ (void)a; }}
static void run_soloist_cmd2(const char *a, const char *b) {{ (void)a; (void)b; }}
static void run_toggle(void) {{}}
static void run_search_and_play(const char *q) {{ (void)q; }}
static const char *get_censor_path(void) {{ return "/tmp/none"; }}

{text_and_json_helpers}
{track_parser}
{tts_func}
{intent_and_voice}
{check_tts_fn}

#define CHECK(cond, msg) do {{ if (!(cond)) {{ fprintf(stderr, "FAIL: %s\\n", msg); return 1; }} }} while (0)

int main(void) {{
    // 1. Real Soloist JSON: parent (album) precedes creators (artists)
    const char *ws_json =
        "{{\\"type\\":\\"playback_state\\",\\"status\\":\\"playing\\","
        "\\"item\\":{{\\"uri\\":\\"spotify:track:123\\","
        "\\"decorations\\":{{\\"identity\\":{{\\"name\\":\\"Song \\\\\\"Live\\\\\\"\\"}},"
        "\\"parent\\":{{\\"entity\\":{{\\"decorations\\":{{\\"identity\\":{{\\"name\\":\\"AlbumOnly\\"}}}}}}}},"
        "\\"creators\\":[{{\\"entity\\":{{\\"decorations\\":{{\\"identity\\":{{\\"name\\":\\"ArtistOne\\"}}}}}}}},"
        "{{\\"entity\\":{{\\"decorations\\":{{\\"identity\\":{{\\"name\\":\\"ArtistTwo\\"}}}}}}}}]}}}},"
        "\\"context\\":{{\\"decorations\\":{{\\"identity\\":{{\\"name\\":\\"MyPlaylist\\"}}}}}}}}";

    extract_track_info(ws_json);
    CHECK(strcmp(current_track_name, "Song \\"Live\\"") == 0, "extract track unescapes quotes and ignores parent/context");
    CHECK(strcmp(current_artist_name, "ArtistOne, ArtistTwo") == 0, "extract artist reads creators array, not parent album");

    // 2. track_changed without creators clears stale artist
    extract_track_info("{{\\"type\\":\\"track_changed\\",\\"item\\":{{\\"decorations\\":{{\\"identity\\":{{\\"name\\":\\"Instrumentals\\"}},\\"creators\\":[]}}}}}}");
    CHECK(strcmp(current_track_name, "Instrumentals") == 0, "track_changed updates track");
    CHECK(current_artist_name[0] == 0, "empty creators clears stale artist");

    // 3. playback_changed preserves track and artist
    extract_track_info(ws_json);
    extract_track_info("{{\\"type\\":\\"playback_changed\\",\\"status\\":\\"paused\\"}}");
    CHECK(strcmp(current_track_name, "Song \\"Live\\"") == 0, "playback_changed preserves track");
    CHECK(strcmp(current_artist_name, "ArtistOne, ArtistTwo") == 0, "playback_changed preserves artist");

    // 4. item:null clears metadata
    extract_track_info("{{\\"type\\":\\"playback_state\\",\\"item\\":null}}");
    CHECK(current_track_name[0] == 0 && current_artist_name[0] == 0, "item:null clears track metadata");

    // 5. Voice TTS when playing ("что сейчас играет")
    extract_track_info(ws_json);
    playback_status = 1;
    cancel_calls = 0; suppressed_calls = 0; duck_active_state = 0; cancel_alice_until_ms = 999999;
    written_len = 0;
    const char *q1 = "что сейчас играет";
    handle_voice_recognition(1, q1, strlen(q1));
    CHECK(cancel_calls == 1, "what-is-playing sends single cloud cancel");
    CHECK(suppressed_calls == 0, "what-is-playing does not arm suppression window");
    CHECK(cancel_alice_until_ms == 0, "send_alice_tts clears suppression timer so own TTS is not killed");
    CHECK(duck_active_state == 1, "send_alice_tts engages ducking");
    CHECK(yield_active_state == 1, "send_alice_tts engages ALSA yield for 32-bit Alice TTS");
    CHECK(g_tts_hold_until_ms > mock_now, "send_alice_tts holds yield across transient cancelled IDLE");
    CHECK(written_len > 20, "START_VOCALIZE frame written");
    CHECK(memmem(written_frames, written_len, "AliceCapability", 15) != NULL, "frame targets AliceCapability");
    const char *exp_play = "Сейчас играет Song \\"Live\\", исполнитель ArtistOne, ArtistTwo";
    CHECK(memmem(written_frames, written_len, exp_play, strlen(exp_play)) != NULL,
          "TTS announces playing track and artists");
    // Ensure obsolete field 3 (tag 0x18 0x01) is not appended after Interrupt (0x10 0x02)
    CHECK(written_frames[4] == 0x92 && written_frames[5] == 0x0d,
          "direct Quasar daemon receives field 210 remoting frame");
    CHECK(written_frames[written_len - 2] == 0x10 && written_frames[written_len - 1] == 0x02,
          "TVocalizeDirective ends cleanly with SynthesisMode=Interrupt (2)");

    mock_shm_result = 42;
    written_len = 0;
    CHECK(send_alice_tts(1, "test") == -1 && written_len == 0, "busy SHM blocks vocalization after timeout");
    g_mini1_shared_dmix = 1;
    CHECK(send_alice_tts(1, "test") == 0 && written_len > 0, "Mini 1 can speak through resident dmix");
    written_len = 0;
    mock_shm_result = -13;
    CHECK(send_alice_tts(1, "test") == -1 && written_len == 0, "SHM permission error does not count as released");
    mock_shm_result = -2;
    g_mini1_shared_dmix = 0;

    // 5b. SharedMessage 252/253=210 framing for newer/alternate Quasar daemons (e.g. YNDX-0004)
    quasar_uses_f252 = 1;
    written_len = 0;
    handle_voice_recognition(1, "какая музыка играет", strlen("какая музыка играет"));
    CHECK(written_len > 24, "SharedMessage START_VOCALIZE frame written");
    CHECK(written_frames[4] == 0xe2 && written_frames[5] == 0x0f,
          "SharedMessage uses tag 252 envelope");
    CHECK(written_frames[written_len - 4] == 0xe8 && written_frames[written_len - 3] == 0x0f &&
          written_frames[written_len - 2] == 0xd2 && written_frames[written_len - 1] == 0x01,
          "SharedMessage ends with tag 253 = 210");
    quasar_uses_f252 = -1;

    // 6. Voice TTS when paused ("кто поёт")
    playback_status = 2;
    written_len = 0;
    const char *q2 = "кто поёт";
    handle_voice_recognition(1, q2, strlen(q2));
    const char *exp_pause = "На паузе Song \\"Live\\", исполнитель ArtistOne, ArtistTwo";
    CHECK(memmem(written_frames, written_len, exp_pause, strlen(exp_pause)) != NULL,
          "paused track query with yo announces paused track");

    // 7. Voice TTS when stopped
    playback_status = 0;
    written_len = 0;
    handle_voice_recognition(1, q1, strlen(q1));
    const char *exp_idle = "Сейчас ничего не играет";
    CHECK(memmem(written_frames, written_len, exp_idle, strlen(exp_idle)) != NULL,
          "stopped playback announces nothing playing");

    // 8. Explicit catalog search stays search even with "что за песня"
    written_len = 0;
    playback_status = 1;
    const char *q3 = "включи песню что сейчас играет";
    handle_voice_recognition(1, q3, strlen(q3));
    CHECK(written_len == 0 && suppressed_calls == 1, "explicit search is not hijacked by TTS info handler");

    // 9. Hard-error TTS allowlist, unlink, and 15s cooldown
    snprintf(g_mock_tts_path, sizeof(g_mock_tts_path), "/tmp/soloist_test_tts_%d", (int)getpid());
    mock_now = 100000;
    g_last_error_tts_ms = 0;
    FILE *tf = fopen(g_mock_tts_path, "w"); CHECK(tf != NULL, "create tts req net");
    fputs("net\\n", tf); fclose(tf);
    written_len = 0;
    check_tts_request(1);
    const char *exp_net = "Нет связи со Спотифай";
    CHECK(memmem(written_frames, written_len, exp_net, strlen(exp_net)) != NULL,
          "check_tts_request speaks allowlisted net phrase");
    CHECK(access(g_mock_tts_path, F_OK) != 0, "check_tts_request unlinks processed file");

    // Within 15s cooldown -> skipped, still unlinked
    tf = fopen(g_mock_tts_path, "w"); CHECK(tf != NULL, "create tts req cooldown");
    fputs("limit\\n", tf); fclose(tf);
    written_len = 0;
    mock_now += 5000;
    check_tts_request(1);
    CHECK(written_len == 0 && access(g_mock_tts_path, F_OK) != 0,
          "check_tts_request skips within 15s cooldown and unlinks file");

    // After 15s cooldown -> speaks again; invalid code ignored cleanly
    mock_now += 15000;
    tf = fopen(g_mock_tts_path, "w"); CHECK(tf != NULL, "create tts req bogus");
    fputs("bogus\\n", tf); fclose(tf);
    written_len = 0;
    check_tts_request(1);
    CHECK(written_len == 0 && access(g_mock_tts_path, F_OK) != 0,
          "unknown tts error code is unlinked without speaking");

    const char *codes[] = {{"cfg", "geo", "limit", "auth", "nodev", "playerr", "noplaylist", "oauth"}};
    const char *phrases[] = {{
        "Нет настроек Спотифай",
        "Спотифай недоступен в этом регионе",
        "Спотифай просит подождать",
        "Нужно заново войти в Спотифай",
        "Нет активного устройства Спотифай",
        "Не удалось запустить плейлист",
        "Сейчас не играет плейлист",
        "Подключите доступ к библиотеке Спотифай"
    }};
    for (int ci = 0; ci < 8; ci++) {{
        mock_now += 20000;
        tf = fopen(g_mock_tts_path, "w"); CHECK(tf != NULL, "create tts req code");
        fprintf(tf, "%s\\n", codes[ci]); fclose(tf);
        written_len = 0;
        check_tts_request(1);
        CHECK(memmem(written_frames, written_len, phrases[ci], strlen(phrases[ci])) != NULL,
              "allowlisted error code emits Russian Alice TTS");
    }}

    // Confirmation library codes bypass the 15s error cooldown and do not start one
    const char *confirm_codes[] = {{"liked", "already_liked", "unliked", "not_liked", "notrack"}};
    const char *confirm_phrases[] = {{
        "Трек добавлен в любимые",
        "Трек уже в любимых",
        "Трек убран из любимых",
        "Трека нет в любимых",
        "Сейчас никакой трек не играет"
    }};
    for (int ci = 0; ci < 5; ci++) {{
        mock_now += 100;
        tf = fopen(g_mock_tts_path, "w"); CHECK(tf != NULL, "create tts confirm code");
        fprintf(tf, "%s\\n", confirm_codes[ci]); fclose(tf);
        written_len = 0;
        check_tts_request(1);
        CHECK(memmem(written_frames, written_len, confirm_phrases[ci], strlen(confirm_phrases[ci])) != NULL,
              "confirmation code emits Russian Alice TTS immediately without cooldown");
    }}

    printf("PASS: track parser & TTS voice checks all passed\\n");
    return 0;
}}
'''
    with tempfile.TemporaryDirectory() as td:
        src_path = pathlib.Path(td) / "test_tts.c"
        bin_path = pathlib.Path(td) / "test_tts"
        src_path.write_text(test_c, encoding="utf-8")
        comp = subprocess.run(
            ["cc", "-O2", "-Wall", "-Wextra", f"-I{ROOT / 'src'}", str(src_path), "-o", str(bin_path)],
            capture_output=True,
            text=True,
        )
        assert comp.returncode == 0, f"test_tts compile failed:\n{comp.stderr}"
        run = subprocess.run([str(bin_path)], capture_output=True, text=True)
        print(run.stdout, end="")
        if run.returncode != 0:
            print(run.stderr, file=sys.stderr)
            raise SystemExit(run.returncode)


def run_duck_preload_tests() -> None:
    mock_alsa_c = r'''
#include <stdint.h>
#include <stddef.h>
#include <string.h>

uint8_t g_captured[262144];
size_t g_captured_len = 0;
long g_write_limit = -1;

void reset_capture(void) { g_captured_len = 0; }

int snd_pcm_hw_params_set_format(void *pcm, void *params, int val) {
    (void)pcm; (void)params; (void)val; return 0;
}
int snd_pcm_hw_params_set_channels(void *pcm, void *params, unsigned int val) {
    (void)pcm; (void)params; (void)val; return 0;
}
int snd_pcm_hw_params_set_rate(void *pcm, void *params, unsigned int val, int dir) {
    (void)pcm; (void)params; (void)val; (void)dir; return 0;
}
int snd_pcm_hw_params_set_rate_near(void *pcm, void *params, unsigned int *val, int *dir) {
    (void)pcm; (void)params; (void)val; (void)dir; return 0;
}
long snd_pcm_writei(void *pcm, const void *buffer, unsigned long size) {
    (void)pcm;
    size_t bytes = size * 8; // Upper bound cap for test capture; driver compares exact written slice
    if (buffer && size > 0 && g_captured_len + bytes <= sizeof(g_captured)) {
        memcpy(g_captured + g_captured_len, buffer, bytes);
        g_captured_len += bytes;
    }
    return g_write_limit >= 0 && (unsigned long)g_write_limit < size ? g_write_limit : (long)size;
}
'''

    host_driver_c = r'''
#include <fcntl.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include "duck_shm.h"

extern int snd_pcm_hw_params_set_format(void *pcm, void *params, int val);
extern int snd_pcm_hw_params_set_channels(void *pcm, void *params, unsigned int val);
extern int snd_pcm_hw_params_set_rate_near(void *pcm, void *params, unsigned int *val, int *dir);
extern long snd_pcm_writei(void *pcm, const void *buffer, unsigned long size);
extern uint8_t g_captured[];
extern long g_write_limit;
extern void reset_capture(void);

static int64_t now_mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

#define CHECK(cond, msg) do { if (!(cond)) { fprintf(stderr, "FAIL: %s\n", msg); return 1; } } while (0)

int main(void) {
    const char *shm_path = getenv("SOLOIST_DUCK_PATH");
    CHECK(shm_path != NULL, "SOLOIST_DUCK_PATH set");
    int fd = open(shm_path, O_CREAT | O_RDWR, 0644);
    CHECK(fd >= 0 && ftruncate(fd, SOLOIST_DUCK_SHM_SIZE) == 0, "create duck shm");
    struct soloist_duck_shm *shm = mmap(NULL, SOLOIST_DUCK_SHM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    CHECK(shm != MAP_FAILED, "mmap shm");
    shm->magic = SOLOIST_DUCK_MAGIC;
    shm->active = 0;
    shm->until_ms = 0;

    // A. ALSA FLOAT_LE (14) 48kHz stereo test
    void *pcm_f = (void *)0x1111;
    unsigned int rate = 48000;
    int dir = 0;
    CHECK(snd_pcm_hw_params_set_format(pcm_f, NULL, 14) == 0, "set FLOAT_LE format");
    CHECK(snd_pcm_hw_params_set_channels(pcm_f, NULL, 2) == 0, "set stereo channels");
    CHECK(snd_pcm_hw_params_set_rate_near(pcm_f, NULL, &rate, &dir) == 0, "set 48kHz rate");

    float src_f[9600]; // 4800 frames = 100ms
    for (int i = 0; i < 9600; i++) src_f[i] = 1.0f;

    // 1. Idle passthrough
    reset_capture();
    CHECK(snd_pcm_writei(pcm_f, src_f, 4800) == 4800, "idle writei");
    const float *cap_f = (const float *)g_captured;
    CHECK(fabsf(cap_f[0] - 1.0f) < 1e-5f && fabsf(cap_f[9599] - 1.0f) < 1e-5f, "idle passthrough unity gain");

    // 2. Duck active: 80ms attack (3840 frames) down to 0.20, stereo symmetry
    shm->until_ms = now_mono_ms() + 60000;
    __atomic_store_n(&shm->active, 1, __ATOMIC_RELEASE);
    // A partial write must advance the envelope only for accepted frames.
    void *pcm_partial = (void *)0x3333;
    CHECK(snd_pcm_hw_params_set_format(pcm_partial, NULL, 14) == 0, "set partial format");
    CHECK(snd_pcm_hw_params_set_channels(pcm_partial, NULL, 2) == 0, "set partial channels");
    CHECK(snd_pcm_hw_params_set_rate_near(pcm_partial, NULL, &rate, &dir) == 0, "set partial rate");
    g_write_limit = 100;
    reset_capture();
    CHECK(snd_pcm_writei(pcm_partial, src_f, 4800) == 100, "partial write");
    g_write_limit = -1;
    reset_capture();
    CHECK(snd_pcm_writei(pcm_partial, src_f, 1) == 1, "write after partial");
    CHECK(((float *)g_captured)[0] > 0.95f, "gain reflects accepted frames only");
    reset_capture();
    CHECK(snd_pcm_writei(pcm_f, src_f, 4800) == 4800, "duck writei");
    CHECK(fabsf(src_f[0] - 1.0f) < 1e-6f, "input caller buffer stays untouched");
    CHECK(cap_f[0] < 1.0f && cap_f[0] > 0.99f, "attack begins ramping down smoothly");
    CHECK(fabsf(cap_f[0] - cap_f[1]) < 1e-6f, "L and R channels maintain stereo gain equality");
    for (int f = 1; f < 4000; f++) {
        CHECK(cap_f[f * 2] <= cap_f[(f - 1) * 2] + 1e-6f, "monotonic attack descent");
    }
    CHECK(fabsf(cap_f[8000] - 0.20f) < 1e-4f && fabsf(cap_f[9599] - 0.20f) < 1e-4f, "settles smoothly at 20% duck level");

    // 3. Release back to 1.0 over 300ms (4 x 100ms chunks = 400ms total)
    __atomic_store_n(&shm->active, 0, __ATOMIC_RELEASE);
    for (int c = 0; c < 4; c++) {
        reset_capture();
        snd_pcm_writei(pcm_f, src_f, 4800);
    }
    CHECK(fabsf(cap_f[9598] - 1.0f) < 1e-4f, "recovers back to 100% after release");

    // 4. S16_LE (2) test + expired deadline fail-safe
    void *pcm16 = (void *)0x2222;
    CHECK(snd_pcm_hw_params_set_format(pcm16, NULL, 2) == 0, "set S16_LE format");
    CHECK(snd_pcm_hw_params_set_channels(pcm16, NULL, 2) == 0, "set S16_LE stereo");
    int16_t src16[9600]; // 4800 frames = 100ms
    for (int i = 0; i < 9600; i++) src16[i] = 10000;
    shm->until_ms = now_mono_ms() + 60000;
    __atomic_store_n(&shm->active, 1, __ATOMIC_RELEASE);
    reset_capture();
    CHECK(snd_pcm_writei(pcm16, src16, 4800) == 4800, "S16_LE duck writei");
    const int16_t *cap16 = (const int16_t *)g_captured;
    CHECK(cap16[9598] >= 1995 && cap16[9598] <= 2005, "S16_LE settles accurately at 20% (2000 of 10000)");

    // Safety expiry with active=1 recovers to 100%
    shm->until_ms = now_mono_ms() - 1;
    for (int c = 0; c < 4; c++) {
        reset_capture();
        snd_pcm_writei(pcm16, src16, 4800);
    }
    CHECK(cap16[9598] == 10000, "expired deadline restores 100% gain even if active flag stuck");

    printf("PASS: LD_PRELOAD ALSA PCM ducking tests (FLOAT_LE + S16_LE + expiry) passed\n");
    return 0;
}
'''

    with tempfile.TemporaryDirectory() as td:
        td_path = pathlib.Path(td)
        mock_src = td_path / "mock_alsa.c"
        mock_so = td_path / "libmock_alsa.so"
        duck_so = td_path / "libsoloist_duck.so"
        drv_src = td_path / "driver.c"
        drv_bin = td_path / "driver"
        shm_file = td_path / "duck_shm"

        mock_src.write_text(mock_alsa_c, encoding="utf-8")
        drv_src.write_text(host_driver_c, encoding="utf-8")

        subprocess.check_call(["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", str(mock_src), "-o", str(mock_so)])
        subprocess.check_call(
            ["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", f"-I{ROOT / 'src'}", str(DUCK_SRC), "-ldl", "-lpthread", "-o", str(duck_so)]
        )
        subprocess.check_call(
            ["cc", "-O2", "-Wall", "-Wextra", f"-I{ROOT / 'src'}", str(drv_src), str(mock_so), f"-Wl,-rpath,{td}", "-lm", "-o", str(drv_bin)]
        )

        env = os.environ.copy()
        env["LD_PRELOAD"] = str(duck_so)
        env["SOLOIST_DUCK_PATH"] = str(shm_file)
        res = subprocess.run([str(drv_bin)], env=env, capture_output=True, text=True)
        print(res.stdout, end="")
        if res.returncode != 0:
            print(res.stderr, file=sys.stderr)
            raise SystemExit(res.returncode)


def run_dmix_fix_and_patch_tests():
    # 1. Host tests for scripts/patch-libpulse-dmix.py
    patcher = ROOT / "scripts" / "patch-libpulse-dmix.py"
    with tempfile.TemporaryDirectory() as td:
        td_path = pathlib.Path(td)
        fake = td_path / "libpulse.so.0"
        offset = 0x6C38
        orig = bytes.fromhex("a17a1e12")
        patched = bytes.fromhex("01008052")
        buf = bytearray(offset + 16)
        buf[offset : offset + 4] = orig
        fake.write_bytes(buf)
        fake.chmod(0o755)

        assert subprocess.run([sys.executable, str(patcher), "--check", str(fake)]).returncode == 1
        assert subprocess.run([sys.executable, str(patcher), "--backup", str(fake)], check=True).returncode == 0
        assert (td_path / "libpulse.so.0.orig").exists()
        assert fake.stat().st_mode & 0o777 == 0o755
        assert subprocess.run([sys.executable, str(patcher), "--check", str(fake)]).returncode == 0
        # Idempotent re-run
        assert subprocess.run([sys.executable, str(patcher), str(fake)], check=True).returncode == 0
        # Revert
        assert subprocess.run([sys.executable, str(patcher), "--revert", str(fake)], check=True).returncode == 0
        assert fake.read_bytes()[offset : offset + 4] == orig
        # Unexpected bytes refused
        bad = td_path / "bad.so"
        bad_buf = bytearray(offset + 16)
        bad_buf[offset : offset + 4] = b"\xde\xad\xbe\xef"
        bad.write_bytes(bad_buf)
        assert subprocess.run([sys.executable, str(patcher), str(bad)], capture_output=True).returncode == 1

    # Verify workspace lib64/libpulse.so.0 is patched when present
    local_lp = ROOT / "lib64" / "libpulse.so.0"
    if local_lp.exists():
        res = subprocess.run([sys.executable, str(patcher), "--check", str(local_lp)], capture_output=True, text=True)
        assert res.returncode == 0, f"lib64/libpulse.so.0 not patched: {res.stderr}"

    # 2. Host LD_PRELOAD tests for SOLOIST_DMIX_FIX in libsoloist_duck.so
    mock_alsa_c = r'''
#include <stdint.h>
typedef struct {
    unsigned long stop_thr;
    unsigned long sil_thr;
    unsigned long sil_sz;
    unsigned long start_thr;
    int state;
    int started;
    int sw_calls;
    int prepare_calls;
} mock_pcm_t;

typedef struct {
    unsigned long boundary;
    unsigned long stop_thr;
    unsigned long sil_thr;
    unsigned long sil_sz;
    unsigned long start_thr;
} mock_sw_t;

int snd_pcm_hw_params_set_format(void *pcm, void *p, int f) { (void)pcm; (void)p; (void)f; return 0; }
int snd_pcm_hw_params_set_channels(void *pcm, void *p, unsigned int c) { (void)pcm; (void)p; (void)c; return 0; }
int snd_pcm_hw_params_set_rate(void *pcm, void *p, unsigned int r, int d) { (void)pcm; (void)p; (void)r; (void)d; return 0; }
int snd_pcm_hw_params_set_rate_near(void *pcm, void *p, unsigned int *r, int *d) { (void)pcm; (void)p; (void)r; (void)d; return 0; }
long snd_pcm_writei(void *pcm, const void *b, unsigned long n) { (void)pcm; (void)b; return (long)n; }

int snd_pcm_sw_params_get_boundary(const void *params, unsigned long *val) {
    *val = ((const mock_sw_t *)params)->boundary;
    return 0;
}
int snd_pcm_sw_params_set_stop_threshold(void *pcm, void *params, unsigned long val) {
    (void)pcm; ((mock_sw_t *)params)->stop_thr = val; return 0;
}
int snd_pcm_sw_params_set_silence_threshold(void *pcm, void *params, unsigned long val) {
    (void)pcm; ((mock_sw_t *)params)->sil_thr = val; return 0;
}
int snd_pcm_sw_params_set_silence_size(void *pcm, void *params, unsigned long val) {
    (void)pcm; ((mock_sw_t *)params)->sil_sz = val; return 0;
}
int snd_pcm_sw_params_set_start_threshold(void *pcm, void *params, unsigned long val) {
    (void)pcm; ((mock_sw_t *)params)->start_thr = val; return 0;
}
int snd_pcm_sw_params(void *pcm, void *params) {
    mock_pcm_t *m = (mock_pcm_t *)pcm;
    mock_sw_t *s = (mock_sw_t *)params;
    m->stop_thr = s->stop_thr;
    m->sil_thr = s->sil_thr;
    m->sil_sz = s->sil_sz;
    m->start_thr = s->start_thr;
    m->sw_calls++;
    return 0;
}
int snd_pcm_prepare(void *pcm) {
    mock_pcm_t *m = (mock_pcm_t *)pcm;
    m->prepare_calls++;
    m->state = 2; /* SND_PCM_STATE_PREPARED */
    return 0;
}
int snd_pcm_state(void *pcm) { return ((mock_pcm_t *)pcm)->state; }
int snd_pcm_start(void *pcm) {
    mock_pcm_t *m = (mock_pcm_t *)pcm;
    m->started++;
    m->state = 3; /* SND_PCM_STATE_RUNNING */
    return 0;
}
'''

    driver_c = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    unsigned long stop_thr;
    unsigned long sil_thr;
    unsigned long sil_sz;
    unsigned long start_thr;
    int state;
    int started;
    int sw_calls;
    int prepare_calls;
} mock_pcm_t;

typedef struct {
    unsigned long boundary;
    unsigned long stop_thr;
    unsigned long sil_thr;
    unsigned long sil_sz;
    unsigned long start_thr;
} mock_sw_t;

extern int snd_pcm_sw_params(void *pcm, void *params);
extern int snd_pcm_prepare(void *pcm);

int main(void) {
    int expect_fix = (getenv("SOLOIST_DMIX_FIX") && strcmp(getenv("SOLOIST_DMIX_FIX"), "1") == 0);
    mock_pcm_t pcm = {0};
    mock_sw_t sw = { .boundary = 0x40000000UL, .stop_thr = 1024, .sil_thr = 99, .sil_sz = 123, .start_thr = 4096 };
    if (snd_pcm_sw_params(&pcm, &sw) != 0) return 1;
    pcm.state = 2; /* SND_PCM_STATE_PREPARED: snd_pcm_hw_params already prepared it */
    if (snd_pcm_prepare(&pcm) != 0) return 2;
    if (expect_fix) {
        if (pcm.stop_thr != sw.boundary || pcm.sil_thr != 0 || pcm.sil_sz != sw.boundary || pcm.start_thr != 1) {
            fprintf(stderr, "FAIL fix sw_params: stop=%lu sil_thr=%lu sil_sz=%lu start=%lu\n",
                    pcm.stop_thr, pcm.sil_thr, pcm.sil_sz, pcm.start_thr);
            return 3;
        }
        if (pcm.started != 1 || pcm.state != 3) {
            fprintf(stderr, "FAIL fix prepare: started=%d state=%d\n", pcm.started, pcm.state);
            return 4;
        }
    } else {
        if (pcm.stop_thr != 1024 || pcm.sil_thr != 99 || pcm.sil_sz != 123 || pcm.start_thr != 4096) {
            fprintf(stderr, "FAIL passthrough sw_params mutated: stop=%lu start=%lu\n", pcm.stop_thr, pcm.start_thr);
            return 5;
        }
        if (pcm.started != 0 || pcm.state != 2) {
            fprintf(stderr, "FAIL passthrough prepare started unexpectedly: started=%d state=%d\n", pcm.started, pcm.state);
            return 6;
        }
    }
    /* dmix initializes its hw slave with snd_pcm_hw_params -> snd_pcm_prepare from SETUP:
       auto-starting that slave makes dmix's own snd_pcm_start fail with -EBADFD. */
    mock_pcm_t slave = {0};
    slave.state = 1; /* SND_PCM_STATE_SETUP */
    if (snd_pcm_prepare(&slave) != 0) return 7;
    if (slave.started != 0 || slave.state != 2) {
        fprintf(stderr, "FAIL dmix slave prepare auto-started: started=%d state=%d\n", slave.started, slave.state);
        return 8;
    }
    return 0;
}
'''

    with tempfile.TemporaryDirectory() as td:
        td_path = pathlib.Path(td)
        mock_src = td_path / "mock_dmix.c"
        mock_so = td_path / "libmock_dmix.so"
        duck_so = td_path / "libsoloist_duck.so"
        drv_src = td_path / "drv_dmix.c"
        drv_bin = td_path / "drv_dmix"
        mock_src.write_text(mock_alsa_c, encoding="utf-8")
        drv_src.write_text(driver_c, encoding="utf-8")

        subprocess.check_call(["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", str(mock_src), "-o", str(mock_so)])
        subprocess.check_call(
            ["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", f"-I{ROOT / 'src'}", str(DUCK_SRC), "-ldl", "-lpthread", "-o", str(duck_so)]
        )
        subprocess.check_call(
            ["cc", "-O2", "-Wall", "-Wextra", str(drv_src), str(mock_so), f"-Wl,-rpath,{td}", "-o", str(drv_bin)]
        )

        # Disabled (default)
        env_off = os.environ.copy()
        env_off.pop("SOLOIST_DMIX_FIX", None)
        env_off["LD_PRELOAD"] = str(duck_so)
        res_off = subprocess.run([str(drv_bin)], env=env_off, capture_output=True, text=True)
        assert res_off.returncode == 0, res_off.stderr

        # Enabled
        env_on = os.environ.copy()
        env_on["SOLOIST_DMIX_FIX"] = "1"
        env_on["LD_PRELOAD"] = str(duck_so)
        res_on = subprocess.run([str(drv_bin)], env=env_on, capture_output=True, text=True)
        assert res_on.returncode == 0, res_on.stderr

    print("PASS: libpulse dmix patcher + SOLOIST_DMIX_FIX preload tests passed")


if __name__ == "__main__":
    run_bridge_tts_and_parser_tests()
    run_duck_preload_tests()
    run_dmix_fix_and_patch_tests()
