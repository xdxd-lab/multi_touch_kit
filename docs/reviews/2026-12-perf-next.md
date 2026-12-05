# Unity UDP 閒置成本與 loopback 反應時間

本輪從 `96ee044` 比較 Unity UDP 接收路徑。空閒時，接收執行緒仍會每 100 ms 檢查是否要結束。原本把正常逾時當成例外，這次改由 `Socket.Receive` 回傳錯誤碼。保留阻塞式接收、停止時的等待方式、成功收到空封包或無效內容時的時間戳記更新，以及觸點失聯取消、溢位對帳和短觸事件順序。這個改動的收益在空閒接收端。Server、HID、C ABI、權限行為與 TUIO 快照時序沿用原設計。 [接收器](../../Unity/com.xdxd-lab.multitouchkit/Runtime/Transports/UdpTransport.cs)、[Microsoft Socket.Receive](https://learn.microsoft.com/en-us/dotnet/api/system.net.sockets.socket.receive?view=net-6.0)

## Unity UDP 前後量測

macOS 27.2 arm64、Swift 6.3.3 release server、Unity 6000.3.27f1 內附的 CoreCLR 6.0.21 與 Mono 6.13.0。使用相同 compiler、編譯設定和舊版／新版 production `UdpTransport.cs`，其餘 C# 來源相同。每次另開程序，使用隔離 HOME、TMP、cache 和動態 loopback 埠。樣本以 AB、BA 交錯。

### 閒置接收

接收器啟動後暖機 0.5 秒，再量 8 秒。沒有啟動 server，也沒有呼叫 `Poll`。CPU 為測試程序的 user＋system CPU 差值，包含 runtime 基本開銷。CoreCLR 另取程序總 managed allocation 差值。例外計數單獨執行，透過 `FirstChanceException` 只記 UDP 接收執行緒的 TimedOut／WouldBlock，CPU 與配置樣本停用此觀察器。

每格為中位數［最小–最大］。

| 指標（每輪 8 秒） | 基線 | 修改後 |
| --- | ---: | ---: |
| CoreCLR 程序 CPU，ms（各 5 輪） | 1.514［1.428–1.688］ | 0.594［0.551–0.640］ |
| CoreCLR 程序 managed allocation，bytes（各 5 輪） | 38,456［38,456–38,736］ | 6,456［6,456–6,456］ |
| CoreCLR UDP 逾時例外（另各 3 輪） | 79［79–80］ | 0［0–0］ |
| Mono 程序 CPU，ms（各 3 輪） | 10.945［10.904–11.109］ | 7.451［6.966–7.620］ |

這次減少閒置例外、配置與樣本中的程序 CPU。接收逾時仍為 100 ms。程式未移除週期喚醒，實際系統喚醒次數與能耗未測。Mono 的離線探針未取得 managed allocation 和例外計數，該 runtime 的閒置比較限於 CPU。基於關閉阻塞 socket 的跨 runtime 風險，本輪保留原停止方法。

### 模擬觸控送到 UdpTransport.Poll

使用同一個 `96ee044` release `mtk-server --simulate`，以 125 Hz drums 透過 UDP JSON 傳到動態 loopback 埠，WebSocket／TUIO 關閉。從第一個收到的 frame 起排除 1 秒，再以來源 timestamp 選出後續 8 秒。每個 frame 以 `Poll` 回傳後讀取的 `CLOCK_UPTIME_RAW` 減去 frame timestamp，測到的時間涵蓋模擬觸控組幀、JSON fanout、UDP loopback、接收解析及等待探針輪詢。探針每輪呼叫 `Thread.Sleep(1)`，實際取樣間隔由排程器決定。每輪按收到的 frame sequence 取一個樣本，sequence 缺口只反映已觀察的範圍。短觸計數只包含量測窗內同時收到 began 和 ended 的觸點。p50／p95／p99 為排序後第 `ceil(p × n)` 筆，表內為各輪分位數的中位數［最小–最大］。

| Runtime／指標（µs） | 基線 | 修改後 |
| --- | ---: | ---: |
| CoreCLR p50，5 輪 | 854.2［832.0–872.1］ | 845.9［823.4–862.4］ |
| CoreCLR p95 | 1,455.1［1,430.8–1,466.8］ | 1,439.0［1,416.4–1,503.7］ |
| CoreCLR p99 | 1,524.3［1,506.6–1,642.4］ | 1,625.7［1,496.2–1,748.9］ |
| Mono p50，3 輪 | 857.4［846.5–859.3］ | 854.6［846.6–883.3］ |
| Mono p95 | 1,456.7［1,440.4–1,462.8］ | 1,452.6［1,439.8–1,463.8］ |
| Mono p99 | 1,523.8［1,522.7–1,550.8］ | 1,516.3［1,512.0–1,584.9］ |

正式樣本的 CoreCLR p99 中位數增加 0.101 ms，五組成對比較有三組升、兩組降，取樣範圍重疊。兩個 runtime 的每輪均收到 1,000 個 frame，已觀察的 sequence 無缺口，並在窗內計得 32 組具有 began／ended 的短觸。這次沒有建立反應加速或穩定退步的證據。

Unity Player 還有自己的更新與繪製時序。Input System 的 `onBeforeUpdate` 入列會進入接下來的更新，Fixed 模式另有事件時間窗。日後可用 signpost 各自記錄 HID 時間戳至解析／fanout、以及 Player 的 `PollNow`／Input System 消費。手指接觸到畫面發光另含裝置掃描與顯示成本，可用外部振動感測器及光電二極體分辨。本輪沒有量到這些環節；Windows 只做條件編譯，未驗 Player、IL2CPP 或實機。 [Unity Input System](https://docs.unity3d.com/Packages/com.unity.inputsystem@1.4/api/UnityEngine.InputSystem.InputSystem.html#UnityEngine_InputSystem_InputSystem_onBeforeUpdate)、[Apple 效能記錄](https://developer.apple.com/documentation/os/recording-performance-data)、[Casiez 等人的端到端量測](https://gery.casiez.net/turbotouch/lagmeter/lagmeterUIST17.php)

現有 IOHID 回呼已提供報告時間戳。CoreHID 也有帶時間戳的 `inputReport` 通知，本輪沒有替換 API 的效能證據。Microsoft Precision Touchpad 的 latency-mode hint 屬於特定裝置規範，未沿用到這款觸控螢幕。 [目前 HID 回呼](../../Sources/MultiTouchKit/TouchDevice.swift)、[Apple CoreHID](https://developer.apple.com/documentation/corehid/hiddeviceclient/notification)、[Microsoft Precision Touchpad](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-windows-precision-touchpad-collection)

## Server 無 frame 的 TUIO 基線

隔離 fixture 只啟動 production `OutputFanout`，沒有來源、裝置或權限 watcher，也不注入 frame。用 `--no-tuio` 與指向動態 loopback 埠的 `--tuio` 交錯量測，窗內以 `getrusage` 記錄測試程序 CPU，窗後讀取累積封包並逐位元組核對空 `alive`、連續 `fseq` 和 `source`。這組數據涵蓋輸出層與測試程序開銷，無法推估整個 LaunchAgent 待機成本。

| 每輪約 4.25 秒（各 3 輪） | `--no-tuio` | 啟用 TUIO |
| --- | ---: | ---: |
| 實收封包（各輪） | 0 | 4 |
| UDP payload bytes（各輪） | 0 | 480 |
| 程序 CPU，µs（中位數［最小–最大］） | 54［33–292］ | 1,163［1,075–1,712］ |

目前預設 TUIO 會送空快照，即使沒有裝置也維持約 1 Hz。TUIO 原始論文描述靜止時仍週期重送 `alive`，以便封包遺失後恢復接收端狀態。空快照能讓漏掉放開封包的接收端清除殘留觸點。僅在不使用此輸出時，以 `--no-tuio` 停用整個 TUIO 通道。應用程式其餘重複計時器有各自條件：裝置重試需要待處理的裝置，校正監看需要已開啟裝置，手勢與報告 watchdog 需要活躍狀態，權限查詢需要欠缺必要授權。這次未執行實際權限探測。 [Server 選項與快照](../server-protocol.md)、[TUIO 原始論文 §2.1](https://opensoundcontrol.stanford.edu/files/tuio_gw2005.pdf#page=2)、[Apple 計時器與事件通知指南](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/Timers.html)

## 重跑

將 `UNITY_EDITOR` 設為已安裝的 `Unity.app` 路徑。比較程式會以該安裝內的 compiler 和獨立 runtime 執行，並以 JSON Lines 輸出逐輪數據。編譯 release server 時可將 scratch 和 cache 設在臨時目錄；活躍比較兩組共用同一個 binary。

```sh
(
    run=$(mktemp -d)
    mkdir -p "$run"/home "$run"/tmp "$run"/cache
    export HOME="$run/home" TMPDIR="$run/tmp" CLANG_MODULE_CACHE_PATH="$run/cache"
    export MTK_CALIBRATION=off
    unset MTK_TEST_SIMULATE_GRANT
    swift build --disable-sandbox --scratch-path "$run/build" -c release --product mtk-server
    bench=Tests/UnityOffline/Benchmarks/measure_udp.py
    python3 -B "$bench" --editor "$UNITY_EDITOR" --base 96ee044 --mode idle
    python3 -B "$bench" --editor "$UNITY_EDITOR" --base 96ee044 --mode idle-exceptions --pairs 3
    python3 -B "$bench" --editor "$UNITY_EDITOR" --base 96ee044 --mode active --server "$run/build/release/mtk-server"
    MTK_BENCH_IDLE_TUIO=1 ./scripts/test.sh --disable-sandbox --scratch-path "$run/build" -c release --filter TUIOSnapshotTests.idleOutputBaseline
)
```

以 `--runtime mono --pairs 3` 重跑 `idle` 和 `active`。一般離線回歸由 [Unity 離線腳本](../../scripts/test-unity-offline.sh) 執行，涵蓋 idle 後同一輪 `Poll` 交付 began／ended、失聯取消、溢位對帳、重複停止與重新綁定、穩定接收的配置量。原有 [TUIO CLI loopback](../../Tests/TUIOCLI/run_cli_loopback.py) 另驗證實際 CLI 的快照。

[後續可取消接收研究](2026-12-perf-deep.md)記錄同步關閉風險與兩個非同步原型的比較。
