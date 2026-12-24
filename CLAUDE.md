# MultiTouchKit

macOS 使用者空間的 HID 多點觸控驅動，讓 ILITEK 面板（Sculptor MF156LR）提供 10 點觸控給 Swift、C、Unity、Python 和網頁使用。架構圖、目錄說明與目前狀態見 [README.md](README.md)。

## 指令

| 指令 | 用途 |
|---|---|
| `swift build` | 建置全部 |
| `./scripts/test.sh` | 可攜性檢查、Python 與 Swift 測試。參數會傳給 `swift test`，例如 `--filter GestureRecognizerTests` |
| `./scripts/test-unity-offline.sh` | 不開 Editor 編譯並測試 Unity C#（需安裝 Unity） |
| `./scripts/test-web-example.sh` | 網頁範例的座標換算與頁面腳本 |
| `./scripts/test-tuio-cli-loopback.sh` | release 版 `mtk-server` 的 TUIO 收發，約 1 分鐘 |
| `./scripts/check-signals.sh` | 三個執行檔收到訊號後正常收尾。會短暫開啟全螢幕視窗 |
| `./scripts/build-unity-plugin.sh` | 重建 Unity 的 universal bundle |
| `.build/release/mtk-server --simulate` | 沒有面板時模擬 125 Hz 觸控（先執行 `swift build -c release`） |

以上測試都不需要觸控硬體。repo 沒有 CI，合併前在本機跑完五個測試腳本。要同時執行時，各用一份 clone，避免共用 `.build`。

## 改動時要一起更新

- **`Sources/MultiTouchKit` 或 `Sources/MultiTouchKitC`**：執行 `build-unity-plugin.sh`，並提交產生的 bundle。
- **C 結構（`multitouchkit.h`）**：欄位只能加在尾端，不可重排或刪除。同步更新 `MTK_API_VERSION`、`MultiTouchKitNative.cs`（含 `ExpectedApiVersion`）、`Examples/python/native_ctypes.py` 和 `docs/c-api.md`。只新增函式時不改 `MTK_API_VERSION`。
- **版本號**：`Sources/MultiTouchKit/Touch.swift` 與 Unity 套件的 `package.json` 必須相同。
- **`Sources/MultiTouchKitArt`**：執行 `generate-art.sh`，並提交產生的素材。

## 容易踩到的地方

- 只有 Command Line Tools 時，直接執行 `swift test` 會找不到 Testing 模組，請用 `test.sh`。
- 同一時間只有一個程序能獨占面板。`mtk-server` 可能以 LaunchAgent 常駐，這時 Unity 改用 `Udp` 傳輸，其他程式改收網路訊息。不要為了測試擅自停止常駐服務。
- `mtk-server` 預設使用 UDP 7777、WebSocket 7778、TUIO 3333。測試時另開的實例要換埠，或用 `--no-udp --no-ws --no-tuio` 關閉。
- 面板通常不是主螢幕，也可能有同名顯示器。請用 `edid:6474:aa15` 這類選擇格式或 `MTK_DISPLAY` 指定，不要假設是 `CGMainDisplayID()`。
- 觸控輸入座標以面板左上為原點，Unity 畫面座標以左下為原點。
- `KeyWindow` 對應視窗內容區。原生換算失敗時，會改用 `FullScreen` 換算。
- 校正檔 `~/Library/Application Support/MultiTouchKit/calibration.json` 是使用者資料，測試時不要改寫。
- repo 是公開的。已追蹤的檔案（含 bundle）不可有本機絕對路徑或個人檔案，`check-portability.sh` 會檢查。

## 驗證與文件

- 文件與程式註解用繁體中文，commit 訊息用英文。
- 模擬測試不能證明實機行為。只有真人在面板上操作過，才能寫成「實機驗證」，並註明版本、環境、失敗的測次與未驗範圍。
- 實機結果寫入 `docs/hardware/mf156lr-summary.md`，並更新 README 的「狀態」。
- 獨立 Unity Player 的落點驗收使用 `scripts/build-keywindow-player.sh`，步驟見 [docs/unity.md](docs/unity.md#keywindow-驗收獨立-player)。
