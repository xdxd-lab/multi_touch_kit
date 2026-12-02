#!/bin/zsh
set -euo pipefail
ROOT=${0:A:h:h}
cd "$ROOT"

# SwiftPM/Clang 模組快取放在暫存區，避免 nested sandbox 寫入系統 cache 被拒。
CACHE_ROOT="/private/tmp/mtk-tuio-cli-loopback-cache-${UID}"
mkdir -p "$CACHE_ROOT/clang" "$CACHE_ROOT/swift"
export CLANG_MODULE_CACHE_PATH=${CLANG_MODULE_CACHE_PATH:-"$CACHE_ROOT/clang"}
export SWIFTPM_MODULECACHE_OVERRIDE=${SWIFTPM_MODULECACHE_OVERRIDE:-"$CACHE_ROOT/swift"}

swift build -c release --product mtk-server --disable-sandbox
exec /usr/bin/python3 -B Tests/TUIOCLI/test_release_server.py --binary "$ROOT/.build/release/mtk-server"
