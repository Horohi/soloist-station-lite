#!/bin/sh
set -e

# Sanitize PATH and library environment so Entware (/opt) or custom LD_LIBRARY_PATH
# cannot conflict with system tools or soloist bundled glibc
export PATH="/bin:/usr/bin:/sbin:/usr/sbin:$PATH"
unset LD_LIBRARY_PATH LD_PRELOAD

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

FORCE_TUI=0
FORCE_LINEAR=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --linear) FORCE_LINEAR=1; shift ;;
        --tui) FORCE_TUI=1; shift ;;
        --) shift; break ;;
        *) break ;;
    esac
done

echo "=== Spotify Soloist Universal Installer for Yandex Station (aarch64) ==="

GETPROP_BIN="${SOLOIST_GETPROP_BIN:-/system/bin/getprop}"
if [ -x "$GETPROP_BIN" ] &&
   [ "$("$GETPROP_BIN" ro.product.device 2>/dev/null || true)" = "yandexstation_2" ]; then
    echo "ERROR: Обнаружена Яндекс Станция Макс (Android / yandexstation_2)." >&2
    echo "Linux-установщик несовместим со Станцией Макс и может перезаписать Android-адаптацию в /data/opt/soloist." >&2
    echo "Используйте отдельный Android-комплект для Станции Макс." >&2
    exit 1
fi

# 1. Root check
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Этот скрипт должен выполняться от root на колонке!" >&2
    exit 1
fi

# 2. Arch check
ARCH=$(uname -m)
if [ "$ARCH" != "aarch64" ]; then
    echo "ERROR: Архитектура ядра $ARCH не поддерживается (требуется aarch64)." >&2
    exit 1
fi

# 3. Free space check (need ~40 MB in /data)
FREE_KB=$(df /data | awk 'NR==2 {print $4}')
if [ "$FREE_KB" -lt 35000 ]; then
    echo "ERROR: Недостаточно места в /data (доступно ${FREE_KB} KB, нужно минимум 35000 KB)." >&2
    exit 1
fi

USING_TUI=0
API_KEY="${1:-}"
DEVICE_NAME="${2:-}"
CLIENT_ID=""
CLIENT_SECRET=""
SAVED_MARKET=""
TUI_FAVORITES_URI=""
TUI_FAVORITES_CHANGED=0
TUI_LED_VISUALIZER="white"
TUI_LED_ANIMATIONS="on"
TUI_VOICE_MODE="spotify"
TUI_OAUTH_ACTION="keep"
TUI_OAUTH_ACCESS=""
TUI_OAUTH_REFRESH=""
TUI_OAUTH_EXPIRES_AT=""
TUI_OAUTH_ISSUED_AT=""
TUI_OAUTH_SCOPE=""
TUI_OAUTH_PROFILE_ID=""

if [ -z "$API_KEY" ] && [ "$FORCE_LINEAR" != 1 ] && [ -f "$SCRIPT_DIR/scripts/soloist-tui.sh" ] &&
   { [ "$FORCE_TUI" = 1 ] || { [ -t 0 ] && [ -t 1 ]; }; }; then
    TUI_OUT="/tmp/soloist-install-tui.$$"
    rm -f "$TUI_OUT"
    _tui_rc=0
    SOLOIST_BASE_DIR="$SCRIPT_DIR" SOLOIST_CONF_DIR="/data/opt/soloist" SOLOIST_DATA_ROOT="/data/opt/soloist/data" \
        sh "$SCRIPT_DIR/scripts/soloist-tui.sh" --install-export "$TUI_OUT" || _tui_rc=$?
    if [ "$_tui_rc" = 10 ]; then
        rm -f "$TUI_OUT"
        echo "Установка отменена."
        exit 0
    elif [ "$_tui_rc" != 0 ] || [ ! -s "$TUI_OUT" ]; then
        rm -f "$TUI_OUT"
        echo "ERROR: TUI-мастер завершился с ошибкой (код $_tui_rc)." >&2
        exit 1
    fi
    . "$TUI_OUT"
    rm -f "$TUI_OUT"
    USING_TUI=1
fi

if [ "$USING_TUI" != 1 ]; then
# 4. API Key
if [ -z "$API_KEY" ]; then
    if [ -f "/data/opt/soloist/start.sh" ]; then
        SAVED_KEY=$(grep -o 'API_KEY="[^"]*"' /data/opt/soloist/start.sh 2>/dev/null | cut -d'"' -f2 || true)
    fi
    if [ -n "${SAVED_KEY:-}" ] && [ "$SAVED_KEY" != "dummy" ]; then
        API_KEY="$SAVED_KEY"
        echo "Найден сохранённый API-ключ: $(printf '%s' "$API_KEY" | cut -c1-8)..."
    else
        echo ""
        echo "Для работы требуется Soloist API Key от Spotify."
        echo "Получить его можно за 30 секунд (нужен Spotify Premium):"
        echo "https://developer.spotify.com/dashboard/soloist"
        echo ""
        printf "Введите ваш API-ключ (spak_...): "
        read API_KEY
    fi
fi

if [ -z "$API_KEY" ]; then
    echo "ERROR: API-ключ не может быть пустым!" >&2
    exit 1
fi

# 5. Spotify Web API Credentials (for Alice Voice Track Search)
if [ -f "/data/opt/soloist/spotify_api.conf" ]; then
    SAVED_CID=$(grep -o 'SPOTIFY_CLIENT_ID="[^"]*"' /data/opt/soloist/spotify_api.conf 2>/dev/null | cut -d'"' -f2 || true)
    [ -n "${SAVED_CID:-}" ] || SAVED_CID=$(grep -o "SPOTIFY_CLIENT_ID='[^']*'" /data/opt/soloist/spotify_api.conf 2>/dev/null | cut -d"'" -f2 || true)
    SAVED_MARKET=$(tr -d "\"'" < /data/opt/soloist/spotify_api.conf |
        sed -n 's/^SPOTIFY_MARKET=\([A-Za-z][A-Za-z]\)$/\1/p' | head -n 1)
    SAVED_SEC=$(grep -o 'SPOTIFY_CLIENT_SECRET="[^"]*"' /data/opt/soloist/spotify_api.conf 2>/dev/null | cut -d'"' -f2 || true)
    [ -n "${SAVED_SEC:-}" ] || SAVED_SEC=$(grep -o "SPOTIFY_CLIENT_SECRET='[^']*'" /data/opt/soloist/spotify_api.conf 2>/dev/null | cut -d"'" -f2 || true)
fi

if [ -n "${SAVED_CID:-}" ] && [ -n "${SAVED_SEC:-}" ]; then
    CLIENT_ID="$SAVED_CID"
    CLIENT_SECRET="$SAVED_SEC"
    echo "Найдены сохранённые ключи голосового поиска Spotify Web API."
else
    echo ""
    echo "======================================================================="
    echo " 🎙️  НАСТРОЙКА ГОЛОСОВОГО ПОИСКА ТРЕКОВ ЧЕРЕЗ АЛИСУ (SPOTIFY WEB API)"
    echo "======================================================================="
    echo "Чтобы Алиса могла искать ЛЮБЫЕ песни, альбомы и группы по вашему голосу,"
    echo "нужны бесплатные ключи разработчика Spotify Web API (Client ID и Secret)."
    echo ""
    echo "Как получить за 1 минуту:"
    echo "  1. Откройте: https://developer.spotify.com/dashboard"
    echo "  2. Нажмите 'Create app' (любое имя, Redirect URI: http://127.0.0.1:8888/callback)"
    echo "  3. Зайдите в Settings и скопируйте Client ID и Client Secret."
    echo ""
    printf "Введите Spotify Client ID (или Enter для пропуска): "
    read CLIENT_ID
    if [ -n "$CLIENT_ID" ]; then
        printf "Введите Spotify Client Secret: "
        read CLIENT_SECRET
    fi

    if [ -z "$CLIENT_ID" ] || [ -z "$CLIENT_SECRET" ]; then
        printf "\n\033[1;31m***********************************************************************\033[0m\n"
        printf "\033[1;31m*                               ВНИМАНИЕ!                             *\033[0m\n"
        printf "\033[1;31m*  ВЫ ПРОПУСТИЛИ ВВОД КЛЮЧЕЙ ГОЛОСОВОГО ПОИСКА SPOTIFY WEB API!       *\033[0m\n"
        printf "\033[1;31m*                                                                     *\033[0m\n"
        printf "\033[1;31m*  Голосовой поиск песен («Алиса, включи песню ...») работать НЕ      *\033[0m\n"
        printf "\033[1;31m*  БУДЕТ! Колонка сможет работать только как обычный Spotify Connect  *\033[0m\n"
        printf "\033[1;31m*  приёмник (выбор треков только через приложение Spotify с телефона).*\033[0m\n"
        printf "\033[1;31m*                                                                     *\033[0m\n"
        printf "\033[1;31m*  Вы сможете добавить ключи позже в:                                 *\033[0m\n"
        printf "\033[1;31m*  /data/opt/soloist/spotify_api.conf                                 *\033[0m\n"
        printf "\033[1;31m***********************************************************************\033[0m\n\n"
        sleep 2
    fi
fi
fi

# 6. Model & Device Name Detection
DT_COMPAT=""
if [ -f /proc/device-tree/compatible ]; then
    DT_COMPAT=$(tr '\0' ' ' < /proc/device-tree/compatible 2>/dev/null || true)
fi

DETECTED_MODEL="Yandex Station"
case "$DT_COMPAT" in
    *station-micro*|*micro*)
        DETECTED_MODEL="Yandex Station Lite"
        ;;
    *plum*)
        DETECTED_MODEL="Yandex Station Lite 2"
        ;;
    *station-mini2*)
        DETECTED_MODEL="Yandex Station Mini 2"
        ;;
    *station-mini3*|*bergamot*)
        DETECTED_MODEL="Yandex Station Mini 3"
        ;;
    *station-mini*)
        DETECTED_MODEL="Yandex Station Mini"
        ;;
    *station-midi*|*midi*)
        DETECTED_MODEL="Yandex Station 2"
        ;;
    *cucumber*|*amlogic,a5*|*amlogic,\ a5*)
        DETECTED_MODEL="Yandex Station Midi"
        ;;
    *pickle*)
        DETECTED_MODEL="Yandex Station Mini 3 Pro"
        ;;
esac

echo "Определена модель: $DETECTED_MODEL ($ARCH)"
if [ -x "$GETPROP_BIN" ]; then
    echo "Внимание: обнаружен Android. Поддержка аудио на Android-станциях требует отдельного комплекта и не подтверждается обычным Linux-установщиком."
fi

if [ -z "${DEVICE_NAME:-}" ]; then
    DEVICE_NAME="${2:-$DETECTED_MODEL}"
fi

# These values are written into start.sh inside double quotes: refuse characters that would break it
case "$API_KEY" in
    *[!A-Za-z0-9_-]*) echo "ERROR: API-ключ содержит недопустимые символы." >&2; exit 1 ;;
esac
case "$DEVICE_NAME" in
    *[\"\$\`\\]*) echo "ERROR: Имя устройства не должно содержать \" \$ \` или \\." >&2; exit 1 ;;
esac

# 7. Stop previous instances
echo "Остановка старых служб..."
killall -9 soloist soloist-bridge spotiya 2>/dev/null || true
sleep 1

# 7. Create directories
INSTALL_DIR="/data/opt/soloist"
mkdir -p "$INSTALL_DIR/bin" "$INSTALL_DIR/lib64" "$INSTALL_DIR/scripts" "$INSTALL_DIR/data/requests" "/tmp/soloist_cache"
chmod 700 "$INSTALL_DIR/data/requests" 2>/dev/null || true

# 8. Copy files
echo "Копирование бинарников и библиотек..."
cp -f "$SCRIPT_DIR/bin/soloist" "$INSTALL_DIR/bin/soloist"
if [ -f "$SCRIPT_DIR/bin/soloist-bridge" ]; then
    cp -f "$SCRIPT_DIR/bin/soloist-bridge" "$INSTALL_DIR/bin/soloist-bridge"
    chmod 755 "$INSTALL_DIR/bin/soloist-bridge"
fi
if [ -f "$SCRIPT_DIR/bin/curl" ]; then
    cp -f "$SCRIPT_DIR/bin/curl" "$INSTALL_DIR/bin/curl"
    chmod 755 "$INSTALL_DIR/bin/curl"
fi
cp -af "$SCRIPT_DIR/lib64/"* "$INSTALL_DIR/lib64/"
cp -f "$SCRIPT_DIR/scripts/stop.sh" "$INSTALL_DIR/stop.sh"
cp -f "$SCRIPT_DIR/scripts/status.sh" "$INSTALL_DIR/status.sh"
if [ -f "$SCRIPT_DIR/uninstall.sh" ]; then
    cp -f "$SCRIPT_DIR/uninstall.sh" "$INSTALL_DIR/uninstall.sh"
    chmod 755 "$INSTALL_DIR/uninstall.sh"
fi
if [ -f "$SCRIPT_DIR/scripts/toggle.sh" ]; then
    cp -f "$SCRIPT_DIR/scripts/toggle.sh" "$INSTALL_DIR/scripts/toggle.sh"
    chmod 755 "$INSTALL_DIR/scripts/toggle.sh"
fi
if [ -f "$SCRIPT_DIR/scripts/search_and_play.sh" ]; then
    cp -f "$SCRIPT_DIR/scripts/search_and_play.sh" "$INSTALL_DIR/scripts/search_and_play.sh"
    chmod 755 "$INSTALL_DIR/scripts/search_and_play.sh"
fi

for helper in control.sh request_state.sh soloist-cli soloist-tui.sh soloist-service.sh soloist-ram-guard.sh soloist-stall-watch.sh migrate-standalone-guard.sh migrate-standalone-start.sh spotify-library.sh spotify-network.sh spotify-search.awk; do
    if [ -f "$SCRIPT_DIR/scripts/$helper" ]; then
        cp -f "$SCRIPT_DIR/scripts/$helper" "$INSTALL_DIR/scripts/$helper"
        chmod 755 "$INSTALL_DIR/scripts/$helper"
    fi
done
[ ! -f "$SCRIPT_DIR/spotify-network.conf.example" ] || cp -f "$SCRIPT_DIR/spotify-network.conf.example" "$INSTALL_DIR/spotify-network.conf.example"

if [ -f "$SCRIPT_DIR/scripts/soloist-cli" ]; then
    cp -f "$SCRIPT_DIR/scripts/soloist-cli" "$INSTALL_DIR/bin/soloist-cli"
    chmod 755 "$INSTALL_DIR/bin/soloist-cli"
    mkdir -p /data/opt/bin
    ln -sf "$INSTALL_DIR/bin/soloist-cli" /data/opt/bin/soloist 2>/dev/null || true
    ln -sf "$INSTALL_DIR/bin/soloist-cli" /data/opt/bin/soloistctl 2>/dev/null || true
fi

printf "v1.6.4\n" > "$INSTALL_DIR/version"

# Spotify Search API, LED, and Voice Mode Credentials
if { [ -n "$CLIENT_ID" ] && [ -n "$CLIENT_SECRET" ]; } || \
   [ -n "${SAVED_MARKET:-}" ] || [ -n "${TUI_API_PROXY:-}" ] || \
   [ "${TUI_LED_VISUALIZER:-white}" != "white" ] || \
   [ "${TUI_LED_ANIMATIONS:-on}" != "on" ] || [ "${TUI_VOICE_MODE:-spotify}" != "spotify" ]; then
    (
        umask 077
        {
            if [ -n "$CLIENT_ID" ] && [ -n "$CLIENT_SECRET" ]; then
                printf 'SPOTIFY_CLIENT_ID="%s"\n' "$CLIENT_ID"
                printf 'SPOTIFY_CLIENT_SECRET="%s"\n' "$CLIENT_SECRET"
            fi
            if [ -n "${SAVED_MARKET:-}" ]; then
                printf 'SPOTIFY_MARKET="%s"\n' "$SAVED_MARKET"
            fi
            if [ -n "${TUI_API_PROXY:-}" ]; then
                printf 'SPOTIFY_API_PROXY="%s"\n' "$TUI_API_PROXY"
            fi
            [ "${TUI_LED_VISUALIZER:-white}" = "white" ] || printf 'LED_VISUALIZER="%s"\n' "$TUI_LED_VISUALIZER"
            [ "${TUI_LED_ANIMATIONS:-on}" = "on" ] || printf 'LED_ANIMATIONS="%s"\n' "$TUI_LED_ANIMATIONS"
            [ "${TUI_VOICE_MODE:-spotify}" = "spotify" ] || printf 'VOICE_MODE="%s"\n' "$TUI_VOICE_MODE"
        } > "$INSTALL_DIR/spotify_api.conf"
        chmod 600 "$INSTALL_DIR/spotify_api.conf"
    )
    echo "Конфигурация голосового поиска и параметров сохранена в $INSTALL_DIR/spotify_api.conf"
elif [ "$USING_TUI" = 1 ]; then
    rm -f "$INSTALL_DIR/spotify_api.conf"
elif [ -f "$SCRIPT_DIR/spotify_api.conf" ] && [ ! -f "$INSTALL_DIR/spotify_api.conf" ]; then
    cp -f "$SCRIPT_DIR/spotify_api.conf" "$INSTALL_DIR/spotify_api.conf"
    chmod 600 "$INSTALL_DIR/spotify_api.conf"
elif [ -f "$SCRIPT_DIR/spotify_api.conf.example" ] && [ ! -f "$INSTALL_DIR/spotify_api.conf" ]; then
    cp -f "$SCRIPT_DIR/spotify_api.conf.example" "$INSTALL_DIR/spotify_api.conf.example"
fi

if [ "$USING_TUI" = 1 ]; then
    if [ "$TUI_OAUTH_ACTION" = "save" ]; then
        (
            umask 077
            _tmp_oa="$INSTALL_DIR/data/spotify_oauth.conf.tmp.$$"
            {
                printf 'access_token=%s\n' "$TUI_OAUTH_ACCESS"
                printf 'refresh_token=%s\n' "$TUI_OAUTH_REFRESH"
                printf 'expires_at=%s\n' "${TUI_OAUTH_EXPIRES_AT:-0}"
                printf 'authorized_at=%s\n' "${TUI_OAUTH_ISSUED_AT:-0}"
                printf 'scope=%s\n' "$TUI_OAUTH_SCOPE"
                case "${TUI_OAUTH_PROFILE_ID:-}" in
                    ''|*[!A-Za-z0-9._-]*) ;;
                    *) printf 'profile_id=%s\n' "$TUI_OAUTH_PROFILE_ID" ;;
                esac
            } > "$_tmp_oa"
            chmod 600 "$_tmp_oa"
            mv -f "$_tmp_oa" "$INSTALL_DIR/data/spotify_oauth.conf"
        )
    elif [ "$TUI_OAUTH_ACTION" = "clear" ]; then
        rm -f "$INSTALL_DIR/data/spotify_oauth.conf"
    fi

    if [ -n "$TUI_FAVORITES_URI" ]; then
        printf '%s\n' "$TUI_FAVORITES_URI" > "$INSTALL_DIR/data/favorites.uri"
        chmod 600 "$INSTALL_DIR/data/favorites.uri"
    elif [ "$TUI_FAVORITES_CHANGED" = 1 ]; then
        rm -f "$INSTALL_DIR/data/favorites.uri"
    fi

    printf '%s\n' "$TUI_VOICE_MODE" > "$INSTALL_DIR/data/requests/mode_state"
    if [ "$TUI_LED_VISUALIZER" != "white" ] || [ "$TUI_LED_ANIMATIONS" != "on" ] || \
       [ -f "$INSTALL_DIR/data/requests/.led_v1312_default" ]; then
        printf '1\n' > "$INSTALL_DIR/data/requests/.led_v1312_default"
        if [ "$TUI_LED_VISUALIZER" = "off" ]; then
            printf 'off\n' > "$INSTALL_DIR/data/requests/led_state"
        else
            printf 'on\n' > "$INSTALL_DIR/data/requests/led_state"
        fi
        printf '%s\n' "$TUI_LED_ANIMATIONS" > "$INSTALL_DIR/data/requests/led_fx_state"
    fi
fi

chmod 755 "$INSTALL_DIR/bin/soloist" "$INSTALL_DIR/lib64/ld-linux-aarch64.so.1"
chmod 755 "$INSTALL_DIR/stop.sh" "$INSTALL_DIR/status.sh"

# 9. SSL Certificates & Hosts SNI Proxy (bypass 403 country restrictions)
if [ ! -f /etc/ssl/certs/ca-certificates.crt ] && [ -f /system/vendor/quasar/ca-certificates.crt ]; then
    export CURL_CA_BUNDLE=/system/vendor/quasar/ca-certificates.crt
fi
ENABLE_SNI_PROXY="${ENABLE_SNI_PROXY:-}"
if [ -z "$ENABLE_SNI_PROXY" ]; then
    SNI_DEFAULT=1
    if [ -f "$INSTALL_DIR/scripts/spotify-network.sh" ]; then
        echo "Проверка доступности Spotify API и прокси (может занять до минуты)..."
        NETWORK_RECOMMEND=$(SOLOIST_NET_BASE="$INSTALL_DIR" sh "$INSTALL_DIR/scripts/spotify-network.sh" recommend)
        if [ "$NETWORK_RECOMMEND" = current ]; then
            CURRENT_PROXY=$(SOLOIST_NET_BASE="$INSTALL_DIR" sh "$INSTALL_DIR/scripts/spotify-network.sh" current)
            if [ -n "$CURRENT_PROXY" ]; then
                echo "Spotify API доступен через текущие настройки ($CURRENT_PROXY); рекомендуется сохранить автоматический режим."
            else
                echo "Spotify API доступен через текущую сеть; рекомендуется сохранить текущий DNS."
                SNI_DEFAULT=0
            fi
        elif [ "$NETWORK_RECOMMEND" = proxy ]; then
            echo "Spotify API недоступен через текущую сеть, но найден рабочий прокси; рекомендуется автовыбор."
        else
            echo "Spotify API и проверенные прокси недоступны; текущие настройки сети сохранятся."
            SNI_DEFAULT=0
        fi
    fi
    if [ "$SNI_DEFAULT" = 1 ]; then printf "Включить автовыбор Spotify-прокси? [Y/n]: "; else printf "Включить автовыбор Spotify-прокси? [y/N]: "; fi
    read PROXY_CHOICE
    case "$PROXY_CHOICE" in
        [nN]|[nN][oO]) ENABLE_SNI_PROXY="0" ;;
        [yY]|[yY][eE][sS]) ENABLE_SNI_PROXY="1" ;;
        *) ENABLE_SNI_PROXY="$SNI_DEFAULT" ;;
    esac
fi

echo "Настройка SSL-сертификатов и сети..."
mount -o remount,rw / 2>/dev/null || true
# Always put the rootfs back to read-only, even if a later step fails (set -e)
trap 'mount -o remount,ro / 2>/dev/null || true' EXIT

if [ ! -f "/etc/ssl/certs/ca-certificates.crt" ]; then
    mkdir -p /etc/ssl/certs
    if [ -f "/system/vendor/quasar/ca-certificates.crt" ]; then
        ln -sf /system/vendor/quasar/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
    fi
fi

if [ -f "$INSTALL_DIR/scripts/spotify-network.sh" ]; then
    if [ "$ENABLE_SNI_PROXY" = 1 ]; then NETWORK_MODE=auto; else NETWORK_MODE=off; fi
    printf 'SOLOIST_NETWORK_MODE="%s"\n' "$NETWORK_MODE" > "$INSTALL_DIR/spotify-network.conf"
    if [ "$NETWORK_MODE" = auto ]; then
        SOLOIST_NET_BASE="$INSTALL_DIR" SOLOIST_NET_STATE="$INSTALL_DIR/data" \
          SOLOIST_NET_CONF="$INSTALL_DIR/spotify-network.conf" SOLOIST_NET_ROOT_WRITABLE=1 sh "$INSTALL_DIR/scripts/spotify-network.sh" check || true
    else
        SOLOIST_NET_BASE="$INSTALL_DIR" SOLOIST_NET_STATE="$INSTALL_DIR/data" SOLOIST_NET_ROOT_WRITABLE=1 sh "$INSTALL_DIR/scripts/spotify-network.sh" off || true
    fi
elif [ "$ENABLE_SNI_PROXY" = "1" ]; then
    if ! grep -q "5.175.161.40" /etc/hosts 2>/dev/null; then
        cat << 'HOSTS_EOF' >> /etc/hosts

# Spotify SNI Proxy (Bypass 403 geoblock)
5.175.161.40 accounts.spotify.com
5.175.161.40 api.spotify.com
5.175.161.40 open.spotify.com
5.175.161.40 spclient.wg.spotify.com
HOSTS_EOF
    fi
else
    sed -i -e '/^# Spotify SNI Proxy/d' -e '/^5\.175\.161\.40[[:space:]]/d' /etc/hosts 2>/dev/null || true
fi

# 10. Generate start.sh
echo "Генерация start.sh..."
cat << START_EOF > "$INSTALL_DIR/start.sh"
#!/bin/sh
set -e

# Sanitize PATH and library environment so Entware (/opt) or custom LD_LIBRARY_PATH
# cannot conflict with system tools or soloist bundled glibc
export PATH="/bin:/usr/bin:/sbin:/usr/sbin:\$PATH"
unset LD_LIBRARY_PATH LD_PRELOAD

# Pin cwd to the install dir: soloist-bridge enables relative paths when it
# starts from a directory that contains bin/soloist (the installer's temp
# setup dir). That dir is deleted after install, cwd stays stale, and every
# relative command (auto-next, clean-cache) then fails with
# "can't open './scripts/control.sh'" — the bridge can no longer advance
# tracks at song end (issue #47).
cd /data/opt/soloist

mkdir -p /data/opt/soloist/data /tmp/soloist_cache/cache /tmp/soloist_cache/Storage /data/opt/soloist/data/cache /data/opt/soloist/scripts
if [ ! -L /data/opt/soloist/data/cache/Storage ]; then
    rm -rf /data/opt/soloist/data/cache/Storage 2>/dev/null || true
    ln -sfn /tmp/soloist_cache/Storage /data/opt/soloist/data/cache/Storage 2>/dev/null || true
fi
/data/opt/soloist/stop.sh >/dev/null 2>&1 || true

# 0. Enable zram compressed swap (64MB) if available and inactive to prevent OOM
if [ -e /dev/zram0 ] && [ "\$(cat /sys/block/zram0/disksize 2>/dev/null)" = "0" ]; then
    echo 67108864 > /sys/block/zram0/disksize 2>/dev/null || true
    mkswap /dev/zram0 >/dev/null 2>&1 || true
    swapon /dev/zram0 >/dev/null 2>&1 || true
    sysctl -w vm.swappiness=20 >/dev/null 2>&1 || true
    sysctl -w vm.vfs_cache_pressure=150 >/dev/null 2>&1 || true
fi

for i in \$(seq 1 45); do
    if ip -4 addr show wlan0 2>/dev/null | grep -q "inet "; then
        if ping -c 1 -W 1 1.1.1.1 >/dev/null 2>&1 || ping -c 1 -W 1 8.8.8.8 >/dev/null 2>&1; then
            break
        fi
    fi
    sleep 1
done
sleep 2

_clk_elapsed=0
while [ "\$(date +%Y 2>/dev/null || echo 1970)" -lt 2025 ] && [ "\$_clk_elapsed" -lt 180 ]; do
    sleep 2
    _clk_elapsed=\$((_clk_elapsed + 2))
done

CARD_NAME=\$(awk -F'[][]' '/\\[/{gsub(/[[:space:]]/, "", \$2); if (\$2 != "") {print \$2; exit}}' /proc/asound/cards 2>/dev/null || true)
[ -n "\$CARD_NAME" ] || CARD_NAME="default"
case "$DT_COMPAT" in
    *plum*)
        _plum_alsa="\${SOLOIST_PLUM_ALSA_CONF:-/tmp/soloist_cache/alsa-plum.conf}"
        mkdir -p "\$(dirname "\$_plum_alsa")" 2>/dev/null || true
        if cat << PLUM_ALSA_EOF > "\$_plum_alsa" 2>/dev/null
</usr/share/alsa/alsa.conf>

pcm.soloist48 {
    type plug
    slave {
        pcm "sysdefault:CARD=\$CARD_NAME"
        rate 48000
        format S16_LE
        channels 2
    }
}
PLUM_ALSA_EOF
        then
            export APULSE_PLAYBACK_DEVICE="soloist48"
            export ALSA_CONFIG_PATH="\$_plum_alsa"
        else
            export APULSE_PLAYBACK_DEVICE="sysdefault:CARD=\$CARD_NAME"
        fi
        export APULSE_EXTERNAL_VOLUME=0
        ;;
    *cucumber*|*amlogic,a5*|*amlogic,\ a5*)
        export APULSE_PLAYBACK_DEVICE="plug:default"
        export APULSE_EXTERNAL_VOLUME=1
        export APULSE_YIELD_PATH=/tmp/soloist.yield.disabled
        export SOLOIST_DMIX_FIX=1
        ;;
    *)
        export APULSE_PLAYBACK_DEVICE="plug:default"
        export APULSE_EXTERNAL_VOLUME=1
        ;;
esac
export APULSE_DIAG=0
: "\${APULSE_YIELD_PATH:=/tmp/soloist.yield}"
export APULSE_YIELD_PATH
export ALSA_PLUGIN_DIR=/data/opt/soloist/lib64/alsa-lib
export CURL_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
export MALLOC_ARENA_MAX=1
export MALLOC_TRIM_THRESHOLD_=131072
export MALLOC_MMAP_THRESHOLD_=131072

# Sync initial Soloist volume with current speaker/Alice ALSA Master level
INIT_VOL=\$(amixer get Master 2>/dev/null | awk -F'[][]' '/%/ { gsub(/%/, "", \$2); print \$2; exit }' || true)
if [ -z "\$INIT_VOL" ]; then
    INIT_VOL=\$(amixer get 'Master Playback Volume' 2>/dev/null | awk -F'[][]' '/%/ { gsub(/%/, "", \$2); print \$2; exit }' || true)
fi
case "\$INIT_VOL" in ''|*[!0-9]*) INIT_VOL=20 ;; esac
[ "\$INIT_VOL" -le 100 ] || INIT_VOL=100

API_KEY="$API_KEY"

DUCK_PRELOAD=""
[ -f "/data/opt/soloist/lib64/libsoloist_duck.so" ] && DUCK_PRELOAD="/data/opt/soloist/lib64/libsoloist_duck.so"
LD_LIBRARY_PATH="/data/opt/soloist/lib64" \\
LD_PRELOAD="\$DUCK_PRELOAD" \\
nohup /data/opt/soloist/bin/soloist \\
    -n "$DEVICE_NAME" \\
    -k "\$API_KEY" \\
    -D /data/opt/soloist/data \\
    -C /tmp/soloist_cache \\
    -w 127.0.0.1:9090 \\
    --initial-volume "\$INIT_VOL" > /tmp/soloist.log 2>&1 &

echo \$! > /data/opt/soloist/data/soloist.pid
echo "Spotify Soloist (arm64) started, PID=\$(cat /data/opt/soloist/data/soloist.pid)"

sleep 1

if [ -x /data/opt/soloist/bin/soloist-bridge ]; then
    /sbin/start-stop-daemon -S -b -m -p /data/opt/soloist/data/bridge.pid -a /bin/sh -- -c "exec /data/opt/soloist/bin/soloist-bridge >> /tmp/soloist-bridge.log 2>&1" || /usr/bin/setsid /data/opt/soloist/bin/soloist-bridge > /tmp/soloist-bridge.log 2>&1 < /dev/null &
    echo "Soloist Bridge (Fast Control + Full Search) started, PID=\$(cat /data/opt/soloist/data/bridge.pid 2>/dev/null)"
fi

# Activation & RAM cache guard
/bin/sh /data/opt/soloist/scripts/soloist-ram-guard.sh /data/opt/soloist &
echo \$! > /data/opt/soloist/data/ram_guard.pid

# Mid-track audio-stall watchdog (issue #47): skips a track whose soloist.log
# position freezes mid-play (dead stream after a network blip).
/bin/sh /data/opt/soloist/scripts/soloist-stall-watch.sh &
START_EOF
chmod 700 "$INSTALL_DIR/start.sh"   # contains the Soloist API key

# 11. Autostart setup in init.d
echo "Настройка автозапуска при включении колонки..."
if [ -f "$SCRIPT_DIR/scripts/S99spotify-connect" ]; then
    cp -f "$SCRIPT_DIR/scripts/S99spotify-connect" /etc/init.d/S99spotify-connect
    chmod 755 /etc/init.d/S99spotify-connect
fi

# Make rootfs read-only again
mount -o remount,ro / 2>/dev/null || true

# 12. Start service and verify player health
echo "Запуск службы..."
_start_rc=0
"$INSTALL_DIR/start.sh" || _start_rc=$?
if [ "$_start_rc" != 0 ]; then
    echo "ERROR: Служба Soloist завершилась с ошибкой при запуске (код $_start_rc). Проверьте: soloist logs" >&2
    exit "$_start_rc"
fi

_ctl_status=""
_ctl_try=0
_ld_so="$INSTALL_DIR/lib64/ld-linux-aarch64.so.1"
while [ "$_ctl_try" -lt "${SOLOIST_HEALTH_RETRIES:-6}" ]; do
    if [ -x "$_ld_so" ] && ! LD_LIBRARY_PATH="$INSTALL_DIR/lib64" "$INSTALL_DIR/bin/soloist" --help >/dev/null 2>&1; then
        _ctl_status=$(LD_LIBRARY_PATH="$INSTALL_DIR/lib64" "$_ld_so" --library-path "$INSTALL_DIR/lib64" --argv0 "$INSTALL_DIR/bin/soloist" "$INSTALL_DIR/bin/soloist" ctl -w 127.0.0.1:9090 status 2>/dev/null || true)
    else
        _ctl_status=$(LD_LIBRARY_PATH="$INSTALL_DIR/lib64" "$INSTALL_DIR/bin/soloist" ctl -w 127.0.0.1:9090 status 2>/dev/null || true)
    fi
    [ -n "$_ctl_status" ] && break
    _ctl_try=$((_ctl_try + 1))
    sleep "${SOLOIST_HEALTH_DELAY:-0.5}"
done

if [ -z "$_ctl_status" ]; then
    echo "ERROR: Служба запущена, но плеер не отвечает на 127.0.0.1:9090. Проверьте: soloist status и soloist logs" >&2
    exit 1
fi

echo ""
echo "=== Установка успешно завершена! ==="
echo "Имя устройства в Spotify: $DEVICE_NAME"
echo "Состояние плеера:         отвечает (127.0.0.1:9090)"
case "$_ctl_status" in
    *'logged in: yes'*) echo "Вход в Spotify:           выполнен" ;;
    *'logged in: no'*)  echo "Вход в Spotify:           не выполнен (выберите колонку в Spotify или проверьте API Key/сеть)" ;;
    *)                  echo "Вход в Spotify:           неизвестен (проверьте: soloist status)" ;;
esac
echo ""
echo "Управление голосом:"
echo "  • «Алиса, включи [трек / артиста / дэйлист]»       -> Поиск и запуск в Spotify"
echo "  • «Алиса, включи любимые треки»                    -> Сохранённые треки"
echo "  • «Алиса, поставь лайк» / «убери лайк»             -> Лайки (при подключённом OAuth)"
echo "  • «Алиса, пауза» / «стоп» / «дальше» / «назад»     -> Управление воспроизведением"
echo "  • «Алиса, перемешай» / «по порядку» / «повторяй»   -> Режимы воспроизведения"
echo "  • «Алиса, режим Спотифай / Яндекса / пульта»       -> Переключение режима работы"
echo ""
echo "Сенсорная кнопка на колонке:"
echo "  • Короткое касание центра: Play / Pause"
echo ""
echo "Автозагрузка:"
echo "  • Служба запускается автоматически при включении колонки через /etc/init.d/S99spotify-connect"
echo ""
echo "Управление службой через CLI:"
echo "  soloist setup        - TUI-настройка ключей, OAuth, избранного, сети и LED"
echo "  soloist auth         - подключение OAuth Spotify (status | off)"
echo "  soloist status       - статус плеера, памяти, моста и трека"
echo "  soloist mode         - режим управления (spotify | remote | yandex)"
echo "  soloist led          - эквалайзер и анимации LED-кольца"
echo "  soloist update       - обновление до последней версии с GitHub в 1 команду"
echo "  soloist restart      - перезапуск плеера и моста"
echo "  soloist logs         - просмотр логов в реальном времени (soloist logs bridge)"
echo "=========================================================="

# 12. Cleanup temporary installer files to prevent cluttering /data
if [ -d "/data/local/tmp/soloist-station-lite" ] && [ "$SCRIPT_DIR" = "/data/local/tmp/soloist-station-lite" ]; then
    echo "Очистка временных файлов установки..."
    rm -f /data/local/tmp/soloist-station-lite.tar.gz 2>/dev/null || true
    # Remove installer directory on shell exit
    trap 'rm -rf /data/local/tmp/soloist-station-lite 2>/dev/null || true' EXIT
fi
