#!/bin/sh
set -eu
SDK_DIR="${PEBBLE_SDK_PATH:-$HOME/Library/Application Support/Pebble SDK/SDKs/4.44}"
WAF="$SDK_DIR/sdk-core/pebble/waf"
test -f "$WAF" || { echo "Pebble SDK 4.44 not found; set PEBBLE_SDK_PATH." >&2; exit 1; }
export PATH="$SDK_DIR/toolchain/arm-none-eabi/bin:$PATH"
PYTHON="${PEBBLE_PYTHON:-/usr/bin/python3}"
test -x "$PYTHON" || PYTHON="$(command -v python3)"
cd "$(dirname "$0")"
"$PYTHON" "$WAF" configure build "$@"
