#!/bin/sh
# Audio-stall watchdog v2: skip to the next track when soloist's own playback
# position freezes mid-track (stream died, e.g. after a network/VPN blip;
# soloist never re-fetches the current track — only a new track reconnects).
#
# Sensor: /tmp/soloist.log writes "[pos / dur]" every ~10 s. Normal playback
# advances it; a wedged track repeats the same position. The bridge watchdog
# only acts at track end, so a mid-track wedge would otherwise play silence
# for minutes.
#
# Guards: soloist must report playing/buffering (pause freezes the log too,
# but is gated here), the track URI must stay the same, and a cooldown
# applies after each skip. Requires the position to be unchanged across two
# samples 12 s apart (>= ~12 s frozen beyond the log's 10 s cadence).

LOG=/tmp/soloist.log
WATCH_LOG=/tmp/soloist-stall-watch.log
PIDFILE=/tmp/soloist-stall-watch.pid
POLL=12
FREEZE_SAMPLES=2
COOLDOWN=60
BASE=/data/opt/soloist
CONTROL="$BASE/scripts/control.sh"

# Single instance: start.sh, an init script, or a manual launch may race.
if [ -f "$PIDFILE" ]; then
    oldpid=$(cat "$PIDFILE" 2>/dev/null)
    if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then
        exit 0
    fi
fi
echo $$ > "$PIDFILE"

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$WATCH_LOG"
}

log "watchdog v2 started (poll=${POLL}s freeze=${FREEZE_SAMPLES} samples cooldown=${COOLDOWN}s)"

prev_pos=""
prev_uri=""
freeze=0
last_skip=0
sensors_logged=0

while true; do
    sleep "$POLL"

    if [ ! -r "$LOG" ]; then
        prev_pos=""
        freeze=0
        continue
    fi

    last_line=$(tail -1 "$LOG")
    case "$last_line" in
        *playing*) ;;
        *)
            prev_pos=""
            freeze=0
            continue
            ;;
    esac

    pos=$(echo "$last_line" | sed -n 's/.*\[\([0-9][0-9]*:[0-9][0-9]*\) \/ .*/\1/p')
    uri=$(echo "$last_line" | sed -n 's/.*playing \([^ ]*\) .*/\1/p')
    if [ -z "$pos" ] || [ -z "$uri" ]; then
        prev_pos=""
        freeze=0
        continue
    fi

    now_play=$(LD_LIBRARY_PATH="$BASE/lib64" "$BASE/bin/soloist" ctl -w 127.0.0.1:9090 now 2>/dev/null)
    case "$now_play" in
        *playing*|*buffering*) ;;
        *)
            prev_pos=""
            freeze=0
            continue
            ;;
    esac

    if [ "$sensors_logged" -eq 0 ]; then
        sensors_logged=1
        log "sensors ok: uri=$uri pos=$pos"
    fi

    if [ "$uri" = "$prev_uri" ] && [ "$pos" = "$prev_pos" ]; then
        freeze=$((freeze + 1))
    else
        freeze=0
    fi
    prev_pos=$pos
    prev_uri=$uri

    if [ "$freeze" -ge "$FREEZE_SAMPLES" ]; then
        t=$(date +%s)
        if [ $((t - last_skip)) -ge "$COOLDOWN" ]; then
            log "stall: position $pos frozen on $uri — next track"
            sh "$CONTROL" next >> "$WATCH_LOG" 2>&1
            rc=$?
            log "control.sh next rc=$rc"
            last_skip=$t
        fi
        freeze=0
        prev_pos=""
    fi
done
