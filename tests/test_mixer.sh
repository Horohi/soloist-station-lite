#!/bin/sh
# Run the real volume branch against fake mixers, never the host's audio device.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/scripts" "$tmp/bin" "$tmp/system/workdir/bin"
touch "$tmp/scripts/request_state.sh"
unset YAM_PKG YAM_ROOT YAM_VAR YAM_ETC SOLOIST_STATE_DIR SOLOIST_BRIDGE_ADMISSION
sed -e "s|/system/|$tmp/system/|g" -e 's|^export PATH=.*|export PATH="$TEST_BIN"|' \
    "$root/scripts/control.sh" > "$tmp/scripts/control.sh"
export TEST_BIN="$tmp/bin" LOG="$tmp/log"
ln -s "$(command -v dirname)" "$TEST_BIN/dirname"
cat > "$tmp/system/workdir/bin/amixer" <<'EOF'
#!/bin/sh
echo "${LD_LIBRARY_PATH:-none} $*" >> "$LOG"
test "$2" = "${MIXER_CONTROL:-Master}"
EOF
chmod +x "$tmp/system/workdir/bin/amixer"

# The firmware mixer needs the vendor library path, even from a stripped bridge environment.
sh "$tmp/scripts/control.sh" volume 25
test "$(cat "$LOG")" = "$tmp/system/vendor/quasar/libs set Master 25%"

# A normal installation keeps its own mixer, including the alternate control name.
cp "$tmp/system/workdir/bin/amixer" "$TEST_BIN/amixer"
MIXER_CONTROL='Master Playback Volume' sh "$tmp/scripts/control.sh" volume 31
test "$(tail -n 1 "$LOG")" = "none set Master Playback Volume 31%"

# A mixer found on PATH may itself fail to load libasound.
printf '#!/bin/sh\nexit 127\n' > "$TEST_BIN/amixer"
sh "$tmp/scripts/control.sh" volume 0
test "$(tail -n 1 "$LOG")" = "$tmp/system/vendor/quasar/libs set Master 0%"

# No usable mixer must not report success.
if MIXER_CONTROL=missing sh "$tmp/scripts/control.sh" volume 12 2>/dev/null; then
    exit 1
fi
echo "Mixer tests passed"
