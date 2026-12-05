# Unity UDP 可取消接收研究

基線為 `f0b0144`。本輪比較兩個暫存原型。**Idle Async** 保留專用接收執行緒，第一次 100 ms 空閒逾時後掛一筆 `SocketAsyncEventArgs` 接收，資料抵達或收到停止訊號才繼續。**全 Async** 每次只掛一筆接收，由 completion 排下一筆，連續同步完成時分批讓出執行緒。兩者共用基線 parser、佇列、觸點和失聯規則。

## 為什麼不能直接關閉 socket

`b514b9d` 之前先 `Close()` 再 `Join(200)`。在 macOS 27.2 arm64 的獨立 CoreCLR 6.0.21 程序，`UdpClient.Receive` 與目前使用的同步 `Socket.Receive` 都重現同一個問題。另一執行緒呼叫 `Close()` 後 500 ms 仍未返回，接收端再等 200 ms 仍卡住，送入本機 datagram 才釋放。附於 Unity 6000.3.27f1 的獨立 Mono 6.13.0 在相同探針中兩者都能返回。這支持保留明確的解除等待機制，且關閉順序需在各目標 runtime 驗證。 [Q1 紀錄](2026-10-code-review.md)、[.NET issue #64551](https://github.com/dotnet/runtime/issues/64551)、[CoreCLR Unix socket handle](https://github.com/dotnet/runtime/blob/v6.0.36/src/libraries/System.Net.Sockets/src/System/Net/Sockets/SafeSocketHandle.Unix.cs#L164-L203)

`ReceiveAsync(Memory<byte>, SocketFlags, CancellationToken)` 可用本機 Unity 4.8 與 .NET Standard 2.1 參考組件編譯。300 ms 取消探針在 CoreCLR 三次都於 326–330 ms 回報取消。在獨立 Mono，無封包的單次探針等到 5 秒外限，另三次於 1.2 秒送入 datagram 時都因 completion 執行緒上的未處理 `OperationCanceledException` 以 255 退出。Unity 2022.3 Mono 的相容層在接收 callback 內先檢查取消，再進入讓 task 捕捉錯誤的區段，與本機的堆疊一致。這個 overload 未用於兩個原型。 [Unity 2022.3 API profile](https://docs.unity3d.com/2022.3/Documentation/Manual/dotnetProfileSupport.html)、[Microsoft Socket.ReceiveAsync](https://learn.microsoft.com/en-us/dotnet/api/system.net.sockets.socket.receiveasync?view=net-7.0)、[Unity Mono 的 SocketTaskExtensions](https://github.com/Unity-Technologies/mono/blob/unity-2022.3-mbe/mcs/class/System/System.Net.Sockets/SocketTaskExtensions.cs)

## 前後對照

同一台 Mac、同一個 release `mtk-server`、相同編譯器與框架，三組差異限於 UDP 接收實作。使用 CoreCLR 與 Unity 隨附 Mono 的獨立程序、隔離 HOME/TMP/cache、動態 loopback 埠。每輪啟動新程序。三種實作以六種執行順序交錯。

- **閒置**不送資料且不呼叫 `Poll`，暖機 0.5 秒後量 8 秒的程序 CPU 與 CoreCLR managed 配置。另一輪只計同步接收的 TimedOut／WouldBlock 返回次數，計數器不在 CPU 或配置樣本裡。
- **連續**用 125 Hz drums，暖機後從模擬 frame timestamp 量到 `Poll` 回傳，包含約 1 ms 取樣排程。每個 sequence 記一次。p95／p99 取每輪排序後的第 `ceil(p × n)` 筆。
- **稀疏**用本機程序每 250 ms 連送一組 began／ended，先暖機四組，再量送出到首個事件由 `Poll` 取回的時間。驗證每組的階段完整且依序。此探針的同程序 sender 也會配置。稀疏樣本每輪 32 組，p99 是該輪最大值，適合揭露明顯退步，細微尾端差異需更大樣本。 [既有 UDP 效能基準與時鐘說明](2026-12-perf-next.md)

每格為各輪的中位數［最小–最大］。配置量是整個探針程序的 GC 統計，並含探針自身開銷。

| 閒置 8 秒，每組 6 輪 | 基線 | Idle Async | 全 Async |
| --- | ---: | ---: | ---: |
| CoreCLR 程序 CPU，ms | 0.681［0.557–0.730］ | 0.106［0.065–0.135］ | 0.113［0.086–0.125］ |
| CoreCLR managed 配置，bytes | 6,456 | 40 | 40 |
| Mono 程序 CPU，ms | 6.935［6.749–6.976］ | 1.461［1.284–1.568］ | 1.361［1.235–1.721］ |

另以每組兩次 3 秒觀察逐次計數。兩個 runtime 的基線每次均返回 29 次同步逾時，兩個原型在暖機後均為 0。這是應用程式接收迴圈的計數，沒有測系統喚醒或能耗。

| 反應時間，µs | 基線 | Idle Async | 全 Async |
| --- | ---: | ---: | ---: |
| CoreCLR 連續 p95 | 1,660.0［1,635.3–1,672.5］ | 1,653.7［1,643.9–1,657.4］ | 1,701.4［1,673.9–1,848.7］ |
| CoreCLR 連續 p99 | 1,753.2［1,728.1–1,764.8］ | 1,740.6［1,733.2–1,758.0］ | 1,816.9［1,806.8–6,080.4］ |
| CoreCLR 稀疏 p95 | 1,979.2［1,964.0–1,984.8］ | 2,037.5［1,964.3–2,159.0］ | 2,009.8［2,007.5–2,051.8］ |
| CoreCLR 稀疏 p99 | 1,990.4［1,990.0–2,017.5］ | 2,201.6［2,089.2–2,378.2］ | 2,083.2［2,043.5–2,200.6］ |
| Mono 連續 p95 | 1,464.8［1,449.2–1,486.9］ | 1,456.3［1,444.8–1,478.3］ | 1,529.8［1,515.9–1,543.9］ |
| Mono 連續 p99 | 1,553.2［1,510.5–2,037.5］ | 1,544.0［1,511.1–1,784.8］ | 1,637.8［1,613.3–2,085.2］ |
| Mono 稀疏 p95 | 1,703.8［1,694.5–1,736.4］ | 1,779.2［1,714.3–1,796.0］ | 1,739.6［1,716.5–1,915.5］ |
| Mono 稀疏 p99 | 1,726.4［1,719.6–1,785.9］ | 1,928.1［1,804.7–2,264.4］ | 1,912.7［1,810.7–2,156.1］ |

連續各 6 輪、稀疏各 3 輪。每輪連續樣本均收到 1,000 frames、32 組短觸，觀察到的 sequence 無缺口。稀疏每輪 32 組均依序交付。在 CoreCLR 的稀疏樣本，兩個原型的 p99 範圍皆高於基線，且程序配置中位數由 22,008 bytes 增至 58,168／42,672 bytes。全 Async 的 125 Hz 連續 p95 在兩個 runtime 上都較高。Mono 無該 managed 配置統計。

CoreCLR 追加的「空閒後連續」探針在接收端就緒後停 450 ms 再啟動 server，排除下一秒，再取 6 秒。各組 3 輪，每輪收到 749–750 frames，已觀察的 sequence 無缺口。基線、Idle Async，以及隔離每次啟動的 buffer 並由 worker 關 socket 的修正版，程序 managed 配置中位數依序為 1,584／146,064／146,064 bytes。兩種 Idle Async 在這個窗內都多約 193 B/frame。這筆差異持續出現在暖機後，範圍涵蓋空閒結束後的連續接收。CoreCLR 的 p95 中位數依序為 1,450.7／1,515.5／1,504.4 µs，p99 為 1,513.5／1,586.7／1,604.5 µs。獨立探針以 `fcntl` 讀取資料 socket 的旗標，CoreCLR 掛上第一筆非同步接收後，原生 handle 設為 non-blocking，完成後仍保持，C# 的 `Socket.Blocking` 屬性仍為 true。同一探針在 Mono 的 handle 維持 blocking。CoreCLR 的實作會在非同步路徑設定該旗標，之後同步接收若需等資料會配置等待物件，與量到的配置增量一致。 [CoreCLR 6.0.21 收包實作](https://github.com/dotnet/runtime/blob/v6.0.21/src/libraries/System.Net.Sockets/src/System/Net/Sockets/SocketAsyncContext.Unix.cs#L1360-L1470)

## 生命週期與失敗

- CoreCLR 與 Mono 都通過 IPv4／IPv6 的 loopback 與 wildcard 綁定、空閒後短觸順序、遺失 began 時補 began、遺失 ended 時逾時取消一次，以及停止後立即用新 instance 重綁同埠。各原型在兩個 runtime 分別完成 20 次錯開時序的停止及重綁。Idle Async 的最慢停止仍約 102 ms，因轉入非同步等待前仍可能在第一次同步接收。
- 另將一筆 began 留在舊批次，對同一 instance 執行 `Dispose → Start → Poll`。基線與兩個初版都回傳一筆舊事件。每次啟動擁有獨立 buffer、停止時清批次且由 worker 關閉 socket 的修正版，兩個 runtime 都回傳零筆並通過同埠重綁探針。全 Async 初版在一次 Mono 同 instance 重啟探針結束時另出現 abort-thread 診斷，尚未驗證其原因。
- 注入持續 `NetworkDown` 結果，探針為控制負載在同步注入路徑加 1 ms 等待。基線約 240 ms 內重試 217／218 次，原型均完成一次後停止接收。這是注入故障測試，未推論正常網路下會發生此錯誤。

完整的事件式接收會將每包交給 runtime 的 I/O completion 路徑，active 和失效後的 callback 都需要獨立驗證。Idle Async 只在空閒轉換時走 completion，仍須保證上一輪的 callback 和 buffer 生命週期與新一輪隔離。另一方案是獨立可靠控制 socket 加 `Select`，可在 worker 退出後才關資料 socket。它需要額外控制 socket、啟動失敗及收尾處理，Unity 2022.3 Mono 的 `Select` 也會建立暫存集合。這輪未實作控制 socket。 [Microsoft SocketAsyncEventArgs](https://learn.microsoft.com/en-us/dotnet/api/system.net.sockets.socketasynceventargs?view=net-7.0)、[Unity Mono 的 Select 與接收實作](https://github.com/Unity-Technologies/mono/blob/unity-2022.3-mbe/mcs/class/System/System.Net.Sockets/Socket.cs#L374-L449)

## 決策

本輪只提交研究。兩個原型降低空閒的程序成本，但稀疏觸控的 p99 有代價，Idle Async 另有空閒後的持續配置增量。產品保留 `f0b0144` 的 100 ms 檢查及錯誤碼路徑。後續若研究獨立控制通道，仍須比對稀疏觸控與長空閒後持續接收，並在 Unity 2022.3／Player 的 Mono 與 IL2CPP 驗證停止、重綁與 domain teardown。本輪未執行 Player、IL2CPP、Windows 或實機測試。
