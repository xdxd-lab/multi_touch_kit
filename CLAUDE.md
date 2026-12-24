# MultiTouchKit

macOS 使用者空間的 HID 多點觸控驅動。架構、目錄與全部指令見 [README.md](README.md)。

## 測試

- 用 `./scripts/test.sh`，不要直接執行 `swift test`（只有 Command Line Tools 時會找不到 Testing 模組）。
- 合併前另跑 `test-unity-offline.sh`、`test-web-example.sh`、`test-tuio-cli-loopback.sh`、`check-signals.sh`。都不需要觸控硬體。同時執行時各用一份 clone。

## 一起更新

- 改 `Sources/MultiTouchKit` 或 `MultiTouchKitC`：執行 `build-unity-plugin.sh` 並提交 bundle。
- 改 `multitouchkit.h` 的結構：欄位只能加在尾端，並依 `docs/c-api.md` 同步 `MTK_API_VERSION`、C# 與 Python 宣告。
- 改版本號：`Touch.swift` 與 Unity `package.json` 要相同。

## 注意

- 面板同時只能由一個程序獨占。不要擅自停止常駐的 `mtk-server`；測試用的實例要換埠或關閉輸出。
- 面板通常不是主螢幕，用 `MTK_DISPLAY` 或 `edid:` 格式指定。
- 不要改寫使用者的校正檔 `calibration.json`。
- repo 是公開的，不可提交本機絕對路徑或個人資料。
- 只有真人在面板上操作過才能寫「實機驗證」，並註明環境、失敗測次與未驗範圍。
- 文件與註解用繁體中文，commit 訊息用英文。
