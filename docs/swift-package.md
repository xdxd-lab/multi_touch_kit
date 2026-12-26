# Swift Package 使用說明

同程序直接讀取觸控，延遲最低。適合 Swift／SwiftUI／AppKit／SpriteKit／Metal 程式。

## 加入相依

`Package.swift`：

```swift
dependencies: [
    .package(url: "https://github.com/xdxd-lab/multi_touch_kit.git", branch: "main"),
],
targets: [
    .executableTarget(name: "MyGame", dependencies: [
        .product(name: "MultiTouchKit", package: "multi_touch_kit"),
    ]),
]
```

Xcode：File → Add Package Dependencies… → 貼上 `https://github.com/xdxd-lab/multi_touch_kit.git`，選 `MultiTouchKit` 產品。

需求：macOS 13 以上、Swift 6。目前沒有版本 tag，請用 `branch: "main"`（或指定 commit）。

> **API 穩定性**：1.0 之前公開 API 仍可能有原始碼不相容的改動。2026-10 起以下型別不再公開（只供套件內部使用）：`HIDReportDescriptor`、`HIDField`、`HIDCollection`、`HIDReportKind`、`HIDDescriptorError`（HID 描述元解析），以及 `TouchEventQueue`、`QueuedTouchEvent`（C API 的事件佇列，改為 `package` 層級）。

## 最小範例

```swift
import MultiTouchKit

let manager = MultiTouchManager()          // 預設：所有 HID 觸控螢幕、獨占、初始化多點模式
manager.logHandler = { print($0) }
manager.deviceHandler = { event in print(event) }
manager.frameHandler = { frame in
    for touch in frame.touches where touch.phase == .began {
        print("按下 #\(touch.id) at \(touch.x), \(touch.y)  t=\(frame.timestamp) ns")
    }
}
try manager.start()
dispatchMain()                              // 命令列程式需要讓程序持續執行；App 不需要
```

`manager.stop()` 會釋放裝置，仍在螢幕上的觸點會先以 `.cancelled` 送出。

## 執行緒

所有 handler 都在 `manager.queue`（`userInteractive` 序列佇列）上呼叫，不在主執行緒。請盡快返回；更新 UI 時自行切回主執行緒：

```swift
manager.frameHandler = { frame in
    DispatchQueue.main.async { scene.apply(frame) }
}
```

節奏遊戲的判定請用 `frame.timestamp`（收到 HID 報告的時間），不要用畫面幀時間；音效可直接在 handler 內觸發以減少延遲。

## 設定

```swift
var config = MultiTouchManager.Configuration()
config.vendorID = 0x222A          // nil = 不限
config.productID = 0x0001
config.exclusive = true           // 獨占：系統游標不再跟著觸控移動；同時只有一個程序能獨占
config.initializeMultiTouchMode = true   // 讀 Contact Count Maximum、設 Device Mode（ILITEK 必須）
config.seizeSiblingInterfaces = true     // 一併獨占同裝置的滑鼠相容介面
config.retryInterval = 1.0        // 裝置被其他程式（例如 mtk-server）獨占時每秒重試；0 = 不重試
config.staleTouchTimeout = 30     // 幾乎不動超過 30 秒的觸點視為誤觸並 cancelled（線材等）；0 = 關閉
config.staleTouchTolerance = 0.003 // 「不動」的容許範圍（正規化座標）
config.reportTimeout = 0.5        // 有觸點卻 0.5 秒沒有報告（放開遺失、USB 異常）→ 全部 cancelled
let manager = MultiTouchManager(configuration: config)
```

自動處理：裝置插拔（啟動後才接上也可以）、系統睡眠喚醒後重新初始化、控制器退回滑鼠模式時重新初始化、誤觸與放開遺失（見 [c-api.md 誤觸](c-api.md#誤觸長時間不動的觸點與放開遺失)）。

## 資料型別

`TouchFrame`：一次完整掃描（ILITEK 約每 8 ms 一個）。

| 欄位 | 說明 |
|---|---|
| `deviceID` | 裝置編號（從 1 開始；模擬來源為 0） |
| `sequence` | 每個裝置各自遞增 |
| `timestamp` | 收到 HID 報告的時間，奈秒，`MultiTouchClock` 時基（`mach_absolute_time`） |
| `scanTime` | 控制器的 Scan Time（通常 100 µs 單位）；不支援時為 nil |
| `touches` | 這個 frame 的所有觸點，包含 `.stationary` 與剛放開的 `.ended`／`.cancelled` |
| `activeTouches` | 仍在螢幕上的觸點 |

`Touch`：

| 欄位 | 說明 |
|---|---|
| `id` | 每次觸碰唯一（從 1 遞增，跨裝置不重複）；追蹤手指請用它 |
| `contactID` | 控制器的 Contact Identifier，放開後會被重複使用 |
| `phase` | `.began` `.moved` `.stationary` `.ended` `.cancelled` |
| `x`, `y` | 正規化 0...1，原點在面板左上角 |
| `rawX`, `rawY` | 控制器原始座標 |
| `pressure`, `width`, `height`, `confidence` | 裝置支援才有值（ILITEK 沒有，為 nil） |

`MultiTouchDeviceInfo`（`manager.connectedDevices`、`DeviceEvent`）：VID／PID、廠商與產品名稱、`maxContacts`（讀到 feature 後為 10）、`slotsPerReport`、實體尺寸（mm）、是否獨占。

## 座標換算與顯示器對應

觸控螢幕通常不是主螢幕，系統中也可能有同名顯示器（例如兩台「Sculptor」），所以要先找出觸控螢幕是哪一台：

```swift
// 自動：依觸控面板實體尺寸挑選（需先 start，才有面板尺寸）
let panel = manager.connectedDevices.first
if let match = DisplayLocator.resolve(.automatic, panel: panel) {
    print(match.display, match.note)
}

// 明確指定（最可靠：EDID 廠商:型號）
let selector = DisplaySelector("edid:6474:aa15")!          // 或 "name:Sculptor,size:1920x1080"
var mapping = ScreenMapping(selector: selector, panel: panel) ?? ScreenMapping()

let quartz = mapping.globalPoint(x: touch.x, y: touch.y)   // 全域 Quartz 座標（原點主螢幕左上），可用於 CGEvent
let cocoa = mapping.cocoaPoint(x: touch.x, y: touch.y)     // 全域 Cocoa 座標（原點主螢幕左下），可用於 NSWindow
```

- `DisplaySelector` 文字格式（`auto`、`main`、`id:N`、`uuid:…`、`edid:VVVV:MMMM[:序號]`、`name:…`、`size:WxH`、`hz:N`，逗號串接）見 [c-api.md 顯示器對應](c-api.md#顯示器對應)；`DisplaySelector.environment` 讀取環境變數 `MTK_DISPLAY`。
- `DisplayLocator.onlineDisplays()` 列出所有顯示器（id、名稱、EDID、UUID、bounds、解析度、更新率、實體尺寸）。名稱只有在主執行緒呼叫時才會填入。
- `ScreenMapping(displayID:)` 預設仍是 `CGMainDisplayID()`，請改用上面的方式。顯示器重新接線後 `CGDirectDisplayID` 可能改變，可在 `CGDisplayRegisterReconfigurationCallback` 中重新解析。
- 螢幕在「顯示器」設定中旋轉時設定 `rotation`；面板方向相反時用 `flipX`／`flipY`。
- `mtk-viewer --display SEL`、`mtk-server --display SEL` 使用相同格式；`--list-displays` 可列出目前的顯示器。

## 觸控校正

面板與 LCD 的對位不完美時（MF156LR 實測各角落有方向不同的小偏差），可以建立觸控校正：

要測試模擬校正，請明確執行 `mtk-viewer --simulate --calibrate`。經由 `--server` 收到空裝置清單或連線中斷時，viewer 不會推測模擬裝置，也不會改開直接 HID；`--calibrate-reset` 只在 server 仍連線且回報真實裝置時執行。

1. 執行 `mtk-viewer --calibrate`。常駐的 mtk-server 執行中也可以：viewer 會透過它的 WebSocket 收集（不必暫停服務）；沒有執行時直接讀取觸控螢幕。
2. 畫面同時顯示 9 個十字。以任意順序點擊十字的中心，可以重複點；靠近十字（面板寬度的 8% 內）的觸碰會自動歸給它，太遠的不採用。
   每個十字下方即時顯示點擊次數與殘差，觸點畫在以目前結果校正後的位置（小圓環是原始位置），平均誤差顯示在中間的面板。
3. 覺得位置都對了就按 **Enter**（或 S）儲存；**R** 清除重來；**Esc** 離開。點擊少於 3 次的十字會提示但仍可儲存；
   校正量過大或映射不合理（可能點錯十字）時拒絕儲存。
4. 刪除校正：`mtk-viewer --calibrate-reset`。

校正存在 `~/Library/Application Support/MultiTouchKit/calibration.json`，
存在 `~/Library/Application Support/MultiTouchKit/calibration.json`。之後 MultiTouchManager 會自動套用：觸點的 `x`、`y` 是校正後的值，
校正前的值在 `uncalibratedX`／`uncalibratedY`（沒有套用時為 nil）。所有出口一致（Swift、C、Unity、mtk-server、手勢、viewer）。

- 模型：每軸一個二次多項式，以最小平方擬合 9 個校正點，並以 leave-one-out 剔除一個離群點；點數或分布不足時退回仿射（`TouchCalibration`）。
- 比對：同一個 VID／PID（序號非空時也要相同）；同 VID／PID 有多筆時優先相同的 USB 位置。
- 即時生效：有已開啟的裝置時，每 2 秒檢查校正檔，存檔後會重新套用並記錄在 log。沒有已開啟的裝置時暫停檢查，下次開啟時讀取當時的校正。
- 停用：`config.calibration = .disabled`；執行期間切換 `manager.isCalibrationEnabled`；環境變數 `MTK_CALIBRATION=off` 讓所有程式停用；
  mtk-server／mtk-probe 的 `--no-calibration`；C API `mtk_set_calibration_enabled(0)`；Unity Manager 的 `applyCalibration`。
- 自訂：`config.calibration = .custom(TouchCalibration(…))`；讀寫校正檔用 `TouchCalibrationStore`。

```swift
var config = MultiTouchManager.Configuration()
config.calibration = .disabled          // 預設 .stored（有校正就套用）
```

## 時鐘

`MultiTouchClock.now()` 與 `timestamp` 同一時基（同一台 Mac 所有程序共用），可直接相減得到「收到觸控到現在」的時間，也能和 `mtk-server` 送出的 `t` 比較。

## 無硬體開發

```swift
let sim = SimulatedTouchSource(rate: 125)    // 一指畫圓、一指滑動、四個鼓面輪流點擊
sim.frameHandler = { frame in /* 與 MultiTouchManager 相同 */ }
sim.start()
```

`MultiTouchManager` 與 `SimulatedTouchSource` 都遵循 `TouchSource`（`queue`、`frameHandler`、`connectedDevices`、`start()`、`stop()`），程式只依賴它就能用一個旗標切換實體與模擬：

```swift
let source: TouchSource = simulate ? SimulatedTouchSource() : MultiTouchManager()
source.frameHandler = { frame in /* … */ }
try source.start()
```

測試時可用 `MultiTouchDeviceInfo(id:vendorID:…)` 自行建立裝置資訊（例如傳給 `DisplayLocator.resolve(_:panel:)`）。

## 其他公開工具

- `TouchJSON`：產生 `mtk-server` 使用的 JSON（見 [server-protocol.md](server-protocol.md)）。
- `TUIOEncoder`：產生 TUIO 1.1 `/tuio/2Dcur` OSC bundle。

## 權限與發布

- 獨占 HID 裝置可能需要「輸入監控」權限；`IOHIDDeviceOpen` 回傳 `0xe00002e2`（not permitted）時請到系統設定授權執行的 App。
- 授權綁定的是程式的簽章身分：ad-hoc 簽章的程式每次建置都不同，需要重新授權；以固定的憑證簽章（Developer ID，或本機用的自簽憑證，見 [server-protocol.md 授權與簽章](server-protocol.md#授權與簽章)）時，更新後授權仍有效。
- App Sandbox 需要額外的 entitlement，見下節。

### App Sandbox

開啟 App Sandbox（`com.apple.security.app-sandbox`）後，依用途加上 entitlement：

| 用途 | 需要 |
|---|---|
| `SimulatedTouchSource`、讀取裝置清單與描述元 | 不需要 |
| `MultiTouchManager` 開啟觸控螢幕 | `com.apple.security.device.hid` 或 `com.apple.security.device.usb`，擇一 |
| 連線到 `mtk-server` 的 WebSocket | `com.apple.security.network.client` |
| 接收 `mtk-server` 的 UDP | `com.apple.security.network.server` |

- 缺少裝置 entitlement 時，`start()` 仍會成功，但 `connectedDevices` 是空的，log 出現「無法開啟 …：0xe00002e2」。這個代碼與缺少「輸入監控」授權時相同，沙盒 App 請先檢查 entitlement。
- **讀不到使用者的觸控校正，也不會有提示**：沙盒內的 `TouchCalibrationStore.defaultURL` 指向 App 自己的 container，不是 `mtk-viewer --calibrate` 存檔的位置，預設的 `.stored` 等於沒有校正。請由 App 自行取得校正並以 `config.calibration = .custom(…)` 指定，或改接 `mtk-server`（送出的座標已校正）。

以上於 2026-12-26 在 macOS 27.2、Apple M4 Max 以 ad-hoc 簽章的最小 App 逐項比對 entitlement。當時觸控螢幕由 `mtk-server` 獨占，有裝置 entitlement 的 App 得到「已被獨占」（`0xe00002c5`），表示已通過沙盒檢查。**沒有驗證**：沙盒 App 獨占面板並實際收到觸控、一併獨占滑鼠相容介面、Developer ID 或 App Store 發布。
