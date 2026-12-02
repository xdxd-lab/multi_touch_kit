#!/bin/zsh
set -euo pipefail
ROOT=${0:A:h:h}
cd "$ROOT"

# SwiftPM/Clang 模組快取放在暫存區，避免 nested sandbox 寫入系統 cache 被拒。
CACHE_ROOT="/private/tmp/mtk-tuio-cli-loopback-cache-${UID}"
mkdir -p "$CACHE_ROOT/clang" "$CACHE_ROOT/swift"
export CLANG_MODULE_CACHE_PATH=${CLANG_MODULE_CACHE_PATH:-"$CACHE_ROOT/clang"}
export SWIFTPM_MODULECACHE_OVERRIDE=${SWIFTPM_MODULECACHE_OVERRIDE:-"$CACHE_ROOT/swift"}
export MTK_TUIO_TEST_TOTAL_TIMEOUT=${MTK_TUIO_TEST_TOTAL_TIMEOUT:-600}
export MTK_TUIO_BUILD_TIMEOUT=${MTK_TUIO_BUILD_TIMEOUT:-300}

exec /usr/bin/python3 -B Tests/TUIOCLI/run_cli_loopback.py --root "$ROOT"
