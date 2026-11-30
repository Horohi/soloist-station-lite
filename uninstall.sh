#!/bin/sh
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$SCRIPT_DIR/bin/soloist-cli" ]; then
    exec sh "$SCRIPT_DIR/bin/soloist-cli" uninstall "$@"
fi
exec sh /data/opt/soloist/bin/soloist-cli uninstall "$@"
