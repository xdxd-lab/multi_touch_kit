# Unity 套件使用說明

套件 `com.xdxd-lab.multitouchkit`（`Unity/com.xdxd-lab.multitouchkit`）：C# 包裝、Native／UDP 兩種傳輸、Input System 虛擬觸控螢幕、範例場景。目標 Unity 2022.3 LTS 以上，macOS 編輯器與 macOS 執行檔（Apple Silicon 與 Intel）。

> 狀態（2026-12）：
> - **已在 Unity 6000.3.27f1 實機驗證**（MF156LR、Native 傳輸、Touch Visualizer、編輯器內 Play Maximized）：10 點正常；失焦時不凍結也不殘留觸點；滑鼠線誤觸不再產生持續觸點；單指長按不會被誤取消（紀錄見 [hardware/mf156lr-summary.md](hardware/mf156lr-summary.md)）。
> - 已知：`FullScreen` 假設 Game 畫面佔滿觸控面板。`KeyWindow` 使用 macOS 選到的 Editor 視窗內容區，停靠的 Game View 只有其中一部分，落點可能偏移。
> - 程式碼審查（[reviews/2026-10-code-review.md](reviews/2026-10-code-review.md)）後的修正，2026-10-29 已在 Unity 內實機確認：Native 回歸正常；Profiler（Deep Profile）`PollNow` 與範例 `OnGUI` GC Alloc 皆 0 B（`PlayerLoop` 約 1.3 KB 為編輯器本身開銷，與觸碰無關）；Udp 傳輸搭配 `mtk-server` 顯示正常；`mtk-server` 被 `kill -9` 後按住的觸點在逾時後 Cancelled；Play 中加入重複的 Manager 會被移除，觸控與 Input System 裝置不受影響。
> - 獨立 macOS Player（arm64、Mono）的 `KeyWindow` 已通過兩組視窗幾何檢查。在 1× 副螢幕以視窗模式執行，UDP 真人單指點測首次 1/5，重測 5/5 通過。
> - bundle 已以 Python ctypes 在 arm64／x86_64 驗證可載入並開啟觸控螢幕。

## 安裝

Package Manager → `+` → **Add package from git URL…**：

```
https://github.com/xdxd-lab/multi_touch_kit.git?path=/Unity/com.xdxd-lab.multitouchkit
```

或在 `Packages/manifest.json` 加入：

```json
"com.xdxd-lab.multitouchkit": "https://github.com/xdxd-lab/multi_touch_kit.git?path=/Unity/com.xdxd-lab.multitouchkit"
```

本機開發時也可以用 **Add package from disk…** 選 `Unity/com.xdxd-lab.multitouchkit/package.json`。

範例：Package Manager 選 MultiTouchKit → Samples → 匯入 **Touch Visualizer**（顯示每根手指的位置與編號）或 **Latency Calibration**（跟著節拍器點擊，量出判定偏移）。

Input System（`com.unity.inputsystem` 1.4.0 以上）為選用；安裝後自動啟用 `MTK_INPUT_SYSTEM`，觸控會送進虛擬 `Touchscreen`。

## 基本用法

場景放一個 `MultiTouchKit Manager`（Add Component → MultiTouchKit → MultiTouchKit Manager），或由程式建立：

```csharp
using MultiTouchKit;
using UnityEngine;

public class Drums : MonoBehaviour
{
    void OnEnable() => MultiTouchKitManager.TouchReceived += OnTouch;
    void OnDisable() => MultiTouchKitManager.TouchReceived -= OnTouch;

    void OnTouch(MultiTouchTouch touch)
    {
        if (touch.Phase != MultiTouchPhase.Began) return;
        double hitTime = touch.DspTime;           // 觸碰當下的 AudioSettings.dspTime，用來判定
        Vector2 screen = touch.ScreenPosition;    // Unity 螢幕像素（原點左下）
        Debug.Log($"{touch} dsp={hitTime:F4} screen={screen}");
    }
}
```

- `TouchReceived`：每個事件（began／moved／ended／cancelled，預設不含 stationary）在主執行緒觸發一次。
- `MultiTouchKitManager.Instance.ActiveTouches`：目前仍在螢幕上的觸點（key = `Id`）。
- `GetActiveTouches(List<MultiTouchTouch>)`：把仍在螢幕上的觸點依 `Id` 排序複製到你的 List，重複使用同一個 List 時不配置記憶體。每幀列舉請用它，不要 `foreach (… ActiveTouches.Values)`（透過介面列舉每次都會配置）。
- `TouchesThisFrame`：這一幀收到的所有事件，依時間順序（用 `for` 與索引讀取）。

### GC

穩定狀態下 MultiTouchKit 每幀不配置記憶體：Native 傳輸直接把原生事件複製到固定的陣列；Udp 傳輸在接收執行緒用固定的緩衝區接收，並以專用的解析器直接讀取 UTF-8 位元組（不經過字串與 JsonUtility）。範例的 OnGUI 也只在內容改變時才重建字串。可在 Profiler 的 CPU 模組看 `MultiTouchKitManager.PollNow` 的 GC Alloc 欄位確認。
- 有 Input System 時，`MultiTouchKitManager` 會在 Input System 更新前取出觸控，遊戲當幀就讀得到。

`MultiTouchTouch` 欄位：`Id`（每次觸碰唯一）、`ContactId`、`DeviceId`、`Phase`、`Normalized`（0..1，原點左上）、`ScreenPosition`、`TimestampNs`、`Pressure`（不支援為 -1）、`FrameSequence`，以及換算屬性 `DspTime`、`RealtimeSinceStartup`。

## Manager 設定

| 欄位 | 說明 |
|---|---|
| `transport` | `Native`：程序內直接讀取（最低延遲）。`Udp`：接收 `mtk-server` 的 UDP JSON |
| `udpPort` | Udp 模式監聽的埠（預設 7777） |
| `udpBindAddress` | Udp 模式監聽的位址。空白 = 127.0.0.1（只接收本機）；接收其他電腦的 `mtk-server` 時填 `0.0.0.0` |
| `udpTimeout` | Udp 模式：有觸點時超過此秒數沒有收到資料就全部 Cancelled（預設 0.5；0 = 關閉）。`mtk-server` 按住時約以 125 Hz 送出，被強制結束或重新啟動時最後的 ended 會遺失 |
| `exclusive` | 獨占觸控螢幕，系統游標不再跟著動（Native） |
| `vendorId`／`productId` | 只使用指定裝置（0 = 不限） |
| `screenMapping` | `FullScreen`：假設遊戲全螢幕顯示在觸控螢幕上，正規化座標直接乘上 `Screen` 尺寸。`KeyWindow`：依目前視窗在觸控螢幕上的位置換算（視窗模式；需要原生外掛） |
| `displaySelector` | 觸控螢幕所在的顯示器（KeyWindow 使用）。空白 = 自動依面板實體尺寸挑選；例：`edid:6474:aa15`、`name:Sculptor,size:1920x1080`。格式見 [c-api.md 顯示器對應](c-api.md#顯示器對應) |
| `displayId` | 直接指定 `CGDirectDisplayID`；非 0 時優先於 `displaySelector`（重新接線後可能改變，不建議） |
| `feedInputSystem` | 把觸控送進 Input System 的虛擬 `Touchscreen` |
| `logNativeMessages` | 把原生診斷訊息（裝置開啟、選到哪台顯示器等）印到 Console |
| `dontDestroyOnLoad` | 切換場景時保留 |
| `runInBackground` | 預設 true：設定 `Application.runInBackground`，失去焦點時繼續接收觸控（觸控螢幕通常是第二螢幕，使用者點主螢幕時遊戲不應停住）。關閉時失焦期間的觸控會在回到前景時重新同步 |
| `applyCalibration` | Native 模式：套用 `mtk-viewer --calibrate` 建立的觸控校正（預設 true；沒有校正時沒有作用）。Udp 模式由 mtk-server 決定（`--no-calibration`） |
| `staleTouchTimeout` | 觸點幾乎不動超過此秒數就以 Cancelled 取消（線材等幽靈觸點；預設 30，0 = 關閉）。Udp 傳輸時由 `mtk-server --stale-touch-timeout` 決定 |

修改設定後呼叫 `Restart()`。`TouchDisplayId` 可查目前對應到的顯示器。

### 失去焦點、暫停與誤觸

- Unity 失去焦點或暫停時若停止 Update，原生佇列可能溢位。溢位**不會遺失觸點狀態**：回來後第一次取出時會先重新同步（已離開的觸點 Cancelled、仍在的 Began／Moved），Console 會出現警告與丟棄筆數（`DroppedEventCount`）。`OnApplicationFocus(true)`／`OnApplicationPause(false)` 時 Manager 也會主動 `RequestResync()` 對帳。
- 長時間不動的觸點（例如滑鼠線碰到面板）會在 `staleTouchTimeout` 秒後以 Cancelled 取消。**遊戲請把 Cancelled 當成放開**（長按音符判失敗），不要當作仍按著。
- TouchVisualizer 讀的是 `GetActiveTouches`（原生觸點），不是 Input System；本套件不會啟用 Input System 的 TouchSimulation（滑鼠模擬觸控）。

## 選擇傳輸方式

| 情況 | 傳輸 |
|---|---|
| 只有 Unity 使用觸控 | `Native` |
| `mtk-server` 已在執行（例如裝成 LaunchAgent），或要和其他程式共用 | `Udp`（Native 會因裝置已被獨占而持續重試） |
| 沒有觸控螢幕，想開發／測試 | `Udp` ＋ `mtk-server --simulate` |
| Windows／Linux 編輯器 | 原生外掛只支援 macOS；可用 `Udp`（`udpBindAddress` 設為 `0.0.0.0`）接收另一台 Mac 上 `mtk-server --udp <這台 IP>:7777` 的資料（未驗證；請注意防火牆，UDP 沒有驗證來源） |

UDP 模式的保護：佇列最多保留 1024 個封包（約 8 秒），主執行緒暫停導致溢位時會丟棄舊資料，並依下一個 frame 對帳（不在其中的觸點 Cancelled、新的觸點 Began）；有觸點卻超過 `udpTimeout` 沒有資料時全部 Cancelled。

UDP 模式下時間戳記與原生時鐘相同時基（同一台 Mac）；`DspTime` 換算需要原生外掛可載入（macOS），否則以 `Stopwatch` 近似。

## Input System

安裝 Input System 且 `feedInputSystem = true` 時，會新增名為「MultiTouchKit Touchscreen」的 `Touchscreen` 裝置，可直接使用：

```csharp
using UnityEngine.InputSystem.EnhancedTouch;
EnhancedTouchSupport.Enable();
foreach (var t in UnityEngine.InputSystem.EnhancedTouch.Touch.activeTouches) { /* 與 iOS／Android 寫法相同 */ }
```

事件時間會換算成 Input System 時間（`InputState.currentTime`），`touch.time` 對應觸碰當下而非幀時間。UI（EventSystem＋Input System UI Input Module）也能用觸控操作。

## 節奏遊戲建議

- 判定用 `touch.DspTime` 與譜面的 dspTime 比較，不要用 `Time.time`；`MultiTouchClock.DspTimeToNs` 可反向換算。
- 收到 `Began` 立即播放打擊音效；使用有線音訊（藍牙延遲大且不固定）。
- 用 Latency Calibration 範例量出「觸控＋音訊輸出＋個人習慣」的總偏移，作為遊戲的判定偏移。
- 實測 ILITEK 回報率約 125 Hz（8 ms），時間戳記取自 HID 報告到達時間。

## 建置 macOS 執行檔

外掛 `Runtime/Plugins/macOS/MultiTouchKit.bundle` 已設定為 Editor（OSX）與 Standalone OSXUniversal，建置時自動包入。bundle 為 ad-hoc 簽章；若要簽章／公證你的 App，請連同 bundle 以你的身分重新簽章。執行檔首次開啟觸控螢幕時可能需要授權「輸入監控」。

### KeyWindow 驗收（獨立 Player）

2026-12-24 使用驗收工具 `1e81c09`，在 macOS 27.2、Apple M4 Max、Unity 6000.3.27f1（arm64、Mono）執行視窗式 Player。SONY TV 為主螢幕，兩台同名 Sculptor 中以 `edid:6474:aa15` 選到 MF156LR 副螢幕（1920×1080、1×，本次 ID 3）。Player 載入 bundle，`IsAvailable=true`，`TouchDisplayId` 和 AppKit 回報的視窗所在顯示器相符。

**A 段幾何檢查通過。** 視窗移動並從 1133×641 調整為 1498×830，前後各測五點。兩次獨立啟動均為 10/10，原生回傳碼均為 0，原生與 Manager 座標一致。相對於 AppKit 幾何推算的目標，最大換算誤差為 0.000017 px。

**B 段真人單指點測重測通過。** 兩次都使用 1498×830 內容區，只計入本機 UDP 的 `Began`（裝置 1），忽略滑鼠。每次五筆原生回傳碼均為 0，原生與 Manager 座標一致。下表列出落點到當次指定目標的距離，門檻為 830 × 2% = 16.60 px。

| 測次 | 左下 (px) | 右下 (px) | 中央 (px) | 左上 (px) | 右上 (px) | 結果 |
|---|---:|---:|---:|---:|---:|---|
| 首次 `touch.Lw78tQyu` | 9.20 | 1201.09 | 689.24 | 666.33 | 1371.07 | FAIL，1/5 |
| 重測 `touch.MnKPjUdy` | 5.80 | 13.06 | 4.59 | 9.92 | 4.18 | PASS，5/5 |

首次五筆落點都集中在左下，第 2 至 5 個目標未命中。重測時五個目標均命中，最大誤差 13.06 px。真人點測只涵蓋上述單一視窗尺寸，未驗證 Retina 2×、全螢幕、Intel、IL2CPP 或 Unity 2022.3。

#### 重跑專用 Player

在 Apple Silicon Mac 上安裝 Unity 6000.3.27f1（含 Mac Standalone Support、Mono）與 Xcode Command Line Tools。從 repo 根目錄執行下列指令。腳本用 `mktemp` 建立獨立暫存目錄，複製目前的 Unity 套件，在其中建置測試用的 AppKit 外掛和視窗式 Player。保留輸出的目錄，兩階段使用同一個 Player。

```sh
./scripts/build-keywindow-player.sh
# 將 OUT 換成上方 Output 印出的目錄
OUT=/private/tmp/mtk-keywindow.XXXXXXXX
"$OUT/run.command" audit
"$OUT/run.command" touch
```

預設面板為 `edid:6474:aa15`。其他面板請在 `audit` 和 `touch` 後面加上相同的十六進位 `廠商:型號`。找不到唯一符合的顯示器時驗收失敗。兩階段都需要可用的本機 UDP 監聽埠 `127.0.0.1:7777`，不會開啟 HID 或修改校正。保留現有的 `mtk-server`，確認它將 JSON 傳到這個埠。

啟動後請讓 Player 保持在前景。測試時曾遇到 `Player is not the active application`，這次未取得測點。若啟動後 10 秒內未能完成視窗定位，請檢查面板與前景狀態，再執行相同指令。

- **A · 幾何核對**。執行 `audit` 時讓 Player 保持在前景，無須碰觸面板。工具移動並縮放自己的視窗，各取五點。獨立的 AppKit 外掛從 `NSScreen.frame` 與 `contentRectForFrameRect:` 量出顯示器和視窗內容區，以內容區的比例反算面板輸入（左上為原點），預期像素則直接用比例乘 Unity 畫面尺寸（左下為原點）。工具核對焦點、顯示器 ID、內容區乘 backing scale 與 Unity 尺寸，記錄 `IsAvailable`、`TouchDisplayId`、視窗位置、每點原生回傳碼及 Manager 座標。這一步只驗映射，不會產生輸入事件。
- **B · 真人落點**。執行 `touch`，視窗會自動移至面板。用單指依序點黃色圓心，每點放開再點下一個。順序是左下、右下、中央、左上、右上。請勿切換視窗或調整大小。白點代表實際落點，綠圈表示通過，紅圈表示失敗。第五點後顯示總結果並自動退出。只計算 Manager 經 UDP 送來的 `Began`，排除模擬裝置 0 和重複 ID。處理該筆事件時若已有其他手指按住，就略過這一筆。啟用 `--gestures` 時仍可能看到系統游標移動或點擊，Player 不會用滑鼠計分。UDP 本身不驗證來源，請確認只有預期的 server 在傳送資料。

每點都要求原生回傳 `Ok`、原生與 Manager 像素完全一致、到目標的直線距離不超過畫面短邊的 2%。每次執行會印出獨立的 `player.log` 路徑；A 留下 `preview.png`，B 完成五點後留下 `result.png`（僅 Player 畫面）。以該次紀錄的 `MTK audit PASS` 或 `MTK touch PASS` 判定各階段，提前關閉或缺少結果均不算通過。建置紀錄在 `$OUT/build.log`。

#### 在自己的場景交叉檢查

離線測試可編譯 macOS Editor 與 Standalone Player 的 C# 分支，並以合成視窗結果驗證 `ToScreen` 的路由。原生映射成功時沿用回傳的像素座標，包含視窗外的點。外掛不可用或映射回傳錯誤時，使用目前 Unity `Screen` 尺寸做 `FullScreen` 換算。以下步驟可檢查實際遊戲的設定、其他縮放比例與全螢幕對照。

1. 以 **Touch Visualizer** 建置 macOS Standalone Player。場景放一個 Manager，指定 `KeyWindow` 與觸控面板的 `displaySelector`。先以非全螢幕、非最大化的視窗執行，讓畫面位於觸控面板內。記錄 Player 架構、Unity 版本、顯示器排列與縮放、`Screen.width × Screen.height`。核對 `TouchDisplayId` 是面板的顯示器 ID。未解析到面板時，原生映射可能改用主螢幕。
2. 在 Touch Visualizer 的 `OnTouch` 中，於 Began 暫時記錄 `touch.Normalized`、`touch.ScreenPosition` 與 `Screen.width/height`。確認 `MultiTouchKitNative.IsAvailable` 為 true 後，呼叫 `MultiTouchKitNative.mtk_map_to_window(touch.Normalized.x, touch.Normalized.y, manager.displayId, out var x, out var y)`，記錄原生回傳碼與座標以辨別 fallback。這裡的 `manager` 是 `MultiTouchKitManager.Instance`。
3. 在 Player 內容區選五個測點，各點按一次。以內容區左下為原點，測點相對寬高為 `(10%,10%)`、`(90%,10%)`、`(50%,50%)`、`(10%,90%)`、`(90%,90%)`。以實際內容區像素位置核對數值及可視化圓心。建議條件為五點原生回傳皆為 `Ok`，原生像素與 Manager 記錄相同，圓心到目標不超過內容區短邊的 2%。出現軸反轉、固定偏移或比例偏差時保存紀錄及畫面。
4. 移動並調整視窗大小後重測五點。若第二顯示器配置可用，將觸控面板設為副螢幕後再重測，記錄面板相對主螢幕的位置。另以 `FullScreen` 模式在整片觸控面板上執行對照。Editor 停靠的 Game View 結果另記，獨立 Player 結論只採用 Player 的紀錄。

## 更新原生外掛

C# 改動後可執行 `scripts/test-unity-offline.sh`。腳本直接使用 Unity 內建的 Roslyn 與 dotnet，編譯 Runtime 與範例，並執行座標路由、Udp 傳輸、JSON 解析差分及零配置測試。找到 Unity.InputSystem.dll 時會另編譯 macOS Editor 和 Standalone Player 的 Input System 分支。

原生程式碼（`Sources/MultiTouchKit`、`Sources/MultiTouchKitC`）改動後執行 `scripts/build-unity-plugin.sh`，並 commit 產出的 bundle。新增 C# 檔後執行 `python3 scripts/generate-unity-meta.py`（以 git URL 安裝的套件是唯讀的，缺 `.meta` 的檔案會被忽略）。C# 結構必須與 `multitouchkit.h` 一致（見 [c-api.md](c-api.md)）。

## 圖示

`MultiTouchKitManager` 元件在 Inspector 與 Add Component 選單中使用 MultiTouchKit 的品牌圖示（`Editor/Icons/MultiTouchKitManager.png`，由 `scripts/generate-art.sh` 產生；放在 `Editor` 資料夾，不會包進遊戲）。
