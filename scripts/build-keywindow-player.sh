#!/bin/zsh
# 在 repo 外建立一次性 Unity 專案，保留 Player 與每次執行的紀錄。
set -euo pipefail
cd "$(dirname "$0")/.."
unity=${UNITY_EDITOR:-/Applications/Unity/Hub/Editor/6000.3.27f1/Unity.app}/Contents/MacOS/Unity
[[ -x "$unity" ]] || { echo "請設定 UNITY_EDITOR 指向 Unity.app" >&2; exit 2; }
out=$(mktemp -d /private/tmp/mtk-keywindow.XXXXXXXX)
echo "Output: $out"
project=$out/Project
src=Tests/UnityPlayer
mkdir -p "$project"/{Assets/Editor,Assets/Plugins/macOS,Packages,ProjectSettings}
# 有專案版本才會沿用下方的精簡 manifest，否則 Unity 會改裝預設套件。
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${unity:h:h}/Info.plist")
echo "m_EditorVersion: $version" > "$project/ProjectSettings/ProjectVersion.txt"
cp -R Unity/com.xdxd-lab.multitouchkit "$project/Packages/"
cp "$src/BuildKeyWindow.cs" "$project/Assets/Editor/"
cp "$src/KeyWindowProbe.cs" "$project/Assets/"
cp "$src/run.command" "$out/"
cat > "$project/Packages/manifest.json" <<'JSON'
{"dependencies":{
    "com.unity.modules.audio":"1.0.0",
    "com.unity.modules.imgui":"1.0.0",
    "com.unity.modules.imageconversion":"1.0.0",
    "com.unity.modules.screencapture":"1.0.0"
}}
JSON
xcrun clang -dynamiclib -fobjc-arc -Wall -Werror -framework AppKit -framework CoreGraphics \
    -install_name @rpath/libWindowProbe.dylib "$src/WindowProbe.m" \
    -o "$project/Assets/Plugins/macOS/libWindowProbe.dylib"
"$unity" -batchmode -nographics -quit -projectPath "$project" -buildTarget StandaloneOSX \
    -executeMethod BuildKeyWindow.Build -logFile "$out/build.log" || {
    tail -60 "$out/build.log" >&2
    exit 1
}
test -x "$out/KeyWindow.app/Contents/MacOS/KeyWindow"
echo "A: $out/run.command audit"
echo "B: $out/run.command touch"
