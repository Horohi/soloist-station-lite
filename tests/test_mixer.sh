#!/bin/sh
# Isolate both mixer locations from the host's audio devices.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/scripts" "$tmp/bin" "$tmp/system/workdir/bin"
export LOG="$tmp/log"
vendor="$tmp/system/vendor/quasar/libs"
sed "s|/system/|$tmp/system/|g" "$root/scripts/soloist-mixer.sh" > "$tmp/scripts/soloist-mixer.sh"
ln -s "$(command -v awk)" "$tmp/bin/awk"
mix() {
    PATH="$tmp/bin" /bin/sh "$tmp/scripts/soloist-mixer.sh" "$@"
}
cat > "$tmp/system/workdir/bin/amixer" <<'FAKE'
#!/bin/sh
echo "${LD_LIBRARY_PATH:-none} $*" >> "$LOG"
test "$2" = "${MIXER_CONTROL:-Master}" || exit 1
if [ "$1" = get ]; then
    echo "  Front Left: Playback 8 [25%] [-24.00dB] [on]"
fi
FAKE
chmod +x "$tmp/system/workdir/bin/amixer"

# The same firmware mixer must handle startup, diagnostics and Connect.
test "$(mix initial)" = 25
test "$(mix get)" = "  Front Left: Playback 8 [25%] [-24.00dB] [on]"
mix set 25
test "$(cat "$LOG")" = "$vendor get Master
$vendor get Master
$vendor set Master 25%"

# Prefer the system mixer and keep the vendor libraries out of its environment.
cp "$tmp/system/workdir/bin/amixer" "$tmp/bin/amixer"
(MIXER_CONTROL='Master Playback Volume' mix set 31)
test "$(tail -n 1 "$LOG")" = "none set Master Playback Volume 31%"
test "$(MIXER_CONTROL='Master Playback Volume' mix initial)" = 25
test "$(tail -n 1 "$LOG")" = "none get Master Playback Volume"

# A mixer on PATH can also fail to load libasound.
printf '#!/bin/sh\nexit 127\n' > "$tmp/bin/amixer"
mix set 0
test "$(tail -n 1 "$LOG")" = "$vendor set Master 0%"
if MIXER_CONTROL=missing mix set 12 2>/dev/null; then exit 1; fi
if mix set 101 2>/dev/null; then exit 1; fi

# Exercise the unmodified controller with a stub in the package.
cp "$root/scripts/control.sh" "$tmp/scripts/"
touch "$tmp/scripts/request_state.sh"
printf '#!/bin/sh\necho "$*" > "$LOG"\n' > "$tmp/scripts/soloist-mixer.sh"
unset YAM_PKG YAM_ROOT YAM_VAR YAM_ETC SOLOIST_STATE_DIR SOLOIST_BRIDGE_ADMISSION
sh "$tmp/scripts/control.sh" volume 19
test "$(cat "$LOG")" = "set 19"
echo "Mixer tests passed"
