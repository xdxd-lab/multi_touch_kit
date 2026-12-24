#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
mode=${1:-touch}
[[ "$mode" == audit || "$mode" == touch ]] || { echo "usage: $0 [audit|touch] [vendor:model]" >&2; exit 2; }
run=$(mktemp -d "$PWD/$mode.XXXXXXXX")
echo "Log: $run/player.log"
/usr/bin/open -n -W "$PWD/KeyWindow.app" --args -screen-fullscreen 0 -screen-width 960 -screen-height 600 \
    -logFile "$run/player.log" -mtk-mode "$mode" -mtk-edid "${2:-6474:aa15}" -mtk-output "$run" || {
    tail -40 "$run/player.log" >&2
    exit 1
}
grep '^MTK ' "$run/player.log"
grep -q "^MTK $mode PASS$" "$run/player.log"
