#!/bin/sh
# Idempotently add missing runtime audio/yield/ducking exports to legacy
# standalone start.sh while keeping API_KEY, device name, and local edits intact.
set -e

INSTALL_DIR="${1:-/data/opt/soloist}"
case "$INSTALL_DIR" in ''|*[!A-Za-z0-9_./-]*) exit 1;; esac
START="$INSTALL_DIR/start.sh"
[ -f "$START" ] || exit 0

# Older start.sh files pin 127.0.0.1:9090. The launch may also be wrapped as
# "nohup env ... /bin/soloist", so find it by the -w line.
if [ -f "$INSTALL_DIR/scripts/soloist-port.sh" ] &&
   grep -Eq '^[[:space:]]*-w 127\.0\.0\.1:[0-9]+ \\$' "$START" && ! grep -q '^WS_PORT=' "$START"; then
    (
        umask 077
        TMP_PORT=$(mktemp "$INSTALL_DIR/.start.sh.XXXXXX") || exit 1
        trap 'rm -f "$TMP_PORT"' EXIT
        awk -v dir="$INSTALL_DIR" '
            {lines[NR] = $0}
            !at && /^[[:space:]]*-w 127\.0\.0\.1:[0-9]+ \\$/ {at = NR; sub(/-w 127\.0\.0\.1:[0-9]+/, "-w \"127.0.0.1:$WS_PORT\"", lines[NR])}
            END {
                first = at
                while (first > 1 && lines[first - 1] ~ /\\$/) first--
                for (i = 1; i <= NR; i++) {
                    if (i == first) print "WS_PORT=$(/bin/sh " dir "/scripts/soloist-port.sh pick 2>/dev/null || echo 9090)"
                    print lines[i]
                }
            }
        ' "$START" > "$TMP_PORT"
        sh -n "$TMP_PORT"
        chmod 700 "$TMP_PORT"
        mv -f "$TMP_PORT" "$START"
    )
fi

COMPAT="${SOLOIST_DT_COMPAT:-}"
if [ -z "$COMPAT" ] && [ -f /proc/device-tree/compatible ]; then
    COMPAT=$(tr '\0' ' ' < /proc/device-tree/compatible 2>/dev/null || true)
fi
case "$COMPAT" in
    *plum*) IS_PLUM=1; IS_CUCUMBER=0; TARGET_EXTVOL=0; TARGET_YIELD="/tmp/soloist.yield" ;;
    *cucumber*|*amlogic,a5*|*amlogic,\ a5*) IS_PLUM=0; IS_CUCUMBER=1; TARGET_EXTVOL=1; TARGET_YIELD="/tmp/soloist.yield.disabled" ;;
    *) IS_PLUM=0; IS_CUCUMBER=0; TARGET_EXTVOL=1; TARGET_YIELD="/tmp/soloist.yield" ;;
esac

NEED_YIELD=0
FIX_CUCUMBER_YIELD=0
NEED_CUCUMBER_DMIX_FIX=0
NEED_EXTVOL=0
FIX_PLUM_EXTVOL=0
FIX_PLUM_PCM=0
NEED_DUCK=0
NEED_ALSA_PLUGINS=0
FIX_CARD_NAME=0

LEGACY_CARD='CARD_NAME=$(cat /proc/asound/cards 2>/dev/null | awk '\''/\[/{print $2; exit}'\'' || echo "default")'
LEGACY_PLUM_PCM='export APULSE_PLAYBACK_DEVICE="sysdefault:CARD=$CARD_NAME"'

if ! grep -q 'APULSE_YIELD_PATH=' "$START" 2>/dev/null; then
    NEED_YIELD=1
elif [ "$IS_CUCUMBER" = 1 ] && grep -Fxq 'export APULSE_YIELD_PATH=/tmp/soloist.yield' "$START" 2>/dev/null; then
    FIX_CUCUMBER_YIELD=1
fi
if [ "$IS_CUCUMBER" = 1 ] && ! grep -q 'SOLOIST_DMIX_FIX=' "$START" 2>/dev/null; then
    NEED_CUCUMBER_DMIX_FIX=1
fi
if ! grep -q 'APULSE_EXTERNAL_VOLUME=' "$START" 2>/dev/null; then
    NEED_EXTVOL=1
elif [ "$IS_PLUM" = 1 ] && grep -Fxq 'export APULSE_EXTERNAL_VOLUME=1' "$START" 2>/dev/null; then
    FIX_PLUM_EXTVOL=1
fi
if [ "$IS_PLUM" = 1 ] && grep -Fxq "$LEGACY_PLUM_PCM" "$START" 2>/dev/null &&
   ! grep -q 'ALSA_CONFIG_PATH=' "$START" 2>/dev/null; then
    FIX_PLUM_PCM=1
fi
grep -q 'libsoloist_duck\.so' "$START" 2>/dev/null || NEED_DUCK=1
grep -q 'ALSA_PLUGIN_DIR=' "$START" 2>/dev/null || NEED_ALSA_PLUGINS=1
if grep -Fxq "$LEGACY_CARD" "$START" 2>/dev/null; then
    FIX_CARD_NAME=1
fi

HAS_NOHUP=0
if grep -Eq '^nohup[[:space:]].*/bin/soloist([[:space:]]|$)' "$START" 2>/dev/null; then
    HAS_NOHUP=1
fi

if [ "$HAS_NOHUP" != 1 ]; then
    NEED_YIELD=0
    NEED_CUCUMBER_DMIX_FIX=0
    NEED_EXTVOL=0
    NEED_DUCK=0
    NEED_ALSA_PLUGINS=0
fi

if [ "$NEED_YIELD" = 0 ] && [ "$FIX_CUCUMBER_YIELD" = 0 ] && [ "$NEED_CUCUMBER_DMIX_FIX" = 0 ] &&
   [ "$NEED_EXTVOL" = 0 ] && [ "$FIX_PLUM_EXTVOL" = 0 ] &&
   [ "$FIX_PLUM_PCM" = 0 ] && [ "$NEED_DUCK" = 0 ] && [ "$NEED_ALSA_PLUGINS" = 0 ] &&
   [ "$FIX_CARD_NAME" = 0 ]; then
    exit 0
fi

umask 077
TMP_START=$(mktemp "$INSTALL_DIR/.start.sh.XXXXXX") || exit 1
trap 'rm -f "$TMP_START"' EXIT

SOLOIST_INSTALL_DIR="$INSTALL_DIR" \
SOLOIST_LEGACY_CARD="$LEGACY_CARD" \
SOLOIST_LEGACY_PLUM_PCM="$LEGACY_PLUM_PCM" \
awk \
    -v need_yield="$NEED_YIELD" \
    -v target_yield="$TARGET_YIELD" \
    -v fix_cucumber_yield="$FIX_CUCUMBER_YIELD" \
    -v need_cucumber_dmix_fix="$NEED_CUCUMBER_DMIX_FIX" \
    -v need_extvol="$NEED_EXTVOL" \
    -v target_extvol="$TARGET_EXTVOL" \
    -v fix_plum_extvol="$FIX_PLUM_EXTVOL" \
    -v fix_plum_pcm="$FIX_PLUM_PCM" \
    -v need_duck="$NEED_DUCK" \
    -v need_alsa_plugins="$NEED_ALSA_PLUGINS" \
    -v fix_card="$FIX_CARD_NAME" '
{
    lines[NR] = $0
}
END {
    dir = ENVIRON["SOLOIST_INSTALL_DIR"]
    legacy_card = ENVIRON["SOLOIST_LEGACY_CARD"]
    legacy_plum_pcm = ENVIRON["SOLOIST_LEGACY_PLUM_PCM"]

    nohup_i = 0
    for (i = 1; i <= NR; i++) {
        if (lines[i] ~ /^nohup[[:space:]].*\/bin\/soloist([[:space:]]|$)/) {
            nohup_i = i
            break
        }
    }

    block_start = nohup_i
    while (block_start > 1 && lines[block_start - 1] ~ /\\$/) {
        block_start--
    }

    for (i = 1; i <= NR; i++) {
        if (nohup_i > 0 && i == block_start) {
            if (need_extvol) print "export APULSE_EXTERNAL_VOLUME=" target_extvol
            if (need_yield) print "export APULSE_YIELD_PATH=" target_yield
            if (need_cucumber_dmix_fix) print "export SOLOIST_DMIX_FIX=1"
            if (need_alsa_plugins) print "export ALSA_PLUGIN_DIR=\"" dir "/lib64/alsa-lib\""
            if (need_duck) {
                print "DUCK_PRELOAD=\"\""
                print "[ -f \"" dir "/lib64/libsoloist_duck.so\" ] && DUCK_PRELOAD=\"" dir "/lib64/libsoloist_duck.so\""
            }
        }
        if (nohup_i > 0 && i == nohup_i && need_duck) {
            print "LD_PRELOAD=\"$DUCK_PRELOAD\" \\"
        }
        if (fix_card && lines[i] == legacy_card) {
            print "CARD_NAME=$(awk -F\047[][]\047 \047/\\[/{gsub(/[[:space:]]/, \"\", $2); if ($2 != \"\") {print $2; exit}}\047 /proc/asound/cards 2>/dev/null || true)"
            print "[ -n \"$CARD_NAME\" ] || CARD_NAME=\"default\""
            continue
        }
        if (fix_cucumber_yield && lines[i] == "export APULSE_YIELD_PATH=/tmp/soloist.yield") {
            print "export APULSE_YIELD_PATH=/tmp/soloist.yield.disabled"
            continue
        }
        if (fix_plum_extvol && lines[i] == "export APULSE_EXTERNAL_VOLUME=1") {
            print "export APULSE_EXTERNAL_VOLUME=0"
            continue
        }
        if (fix_plum_pcm && lines[i] == legacy_plum_pcm) {
            print "_plum_alsa=\"${SOLOIST_PLUM_ALSA_CONF:-/tmp/soloist_cache/alsa-plum.conf}\""
            print "mkdir -p \"$(dirname \"$_plum_alsa\")\" 2>/dev/null || true"
            print "if cat << PLUM_ALSA_EOF > \"$_plum_alsa\" 2>/dev/null"
            print "</usr/share/alsa/alsa.conf>"
            print ""
            print "pcm.soloist48 {"
            print "    type plug"
            print "    slave {"
            print "        pcm \"sysdefault:CARD=$CARD_NAME\""
            print "        rate 48000"
            print "        format S16_LE"
            print "        channels 2"
            print "    }"
            print "}"
            print "PLUM_ALSA_EOF"
            print "then"
            print "    export APULSE_PLAYBACK_DEVICE=\"soloist48\""
            print "    export ALSA_CONFIG_PATH=\"$_plum_alsa\""
            print "else"
            print "    export APULSE_PLAYBACK_DEVICE=\"sysdefault:CARD=$CARD_NAME\""
            print "fi"
            continue
        }
        print lines[i]
    }
}
' "$START" > "$TMP_START"

sh -n "$TMP_START"
chmod 700 "$TMP_START"
mv -f "$TMP_START" "$START"
