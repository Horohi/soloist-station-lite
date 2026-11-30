#!/bin/sh
set -e

export PATH="/bin:/usr/bin:/sbin:/usr/sbin:$PATH"
unset LD_LIBRARY_PATH LD_PRELOAD

echo "=== Удаление Spotify Soloist + Bridge ==="
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Требуются права root!" >&2
    exit 1
fi

[ ! -x "/data/opt/soloist/stop.sh" ] || /data/opt/soloist/stop.sh
killall -9 soloist soloist-bridge 2>/dev/null || true

mount -o remount,rw / 2>/dev/null || true
rm -f /etc/init.d/S99spotify-connect /etc/init.d/S99spotify-soloist 2>/dev/null || true
# Remove the Spotify SNI-proxy entries added by install.sh / spotify-network.sh
if [ -f /data/opt/soloist/scripts/spotify-network.sh ]; then
    SOLOIST_NET_BASE=/data/opt/soloist SOLOIST_NET_STATE=/data/opt/soloist/data SOLOIST_NET_ROOT_WRITABLE=1 \
        sh /data/opt/soloist/scripts/spotify-network.sh off 2>/dev/null || true
fi
sed -i -e '/^# Spotify SNI Proxy/d' -e '/^5\.175\.161\.40[[:space:]]/d' /etc/hosts 2>/dev/null || true
mount -o remount,ro / 2>/dev/null || true

rm -rf /data/opt/soloist /tmp/soloist_cache /tmp/soloist.log /tmp/soloist-bridge.log \
    /tmp/soloist-search.log /tmp/soloist-library.log /data/opt/bin/soloist /data/opt/bin/soloistctl
echo "Spotify Soloist и Bridge успешно удалены."
