# mtk-server 使用說明與協定格式

`mtk-server` 獨占觸控螢幕，把觸控以三種格式廣播給其他程式。適合多個程式同時使用觸控、網頁、TUIO App，或在沒有觸控螢幕時用 `--simulate` 開發。

## 執行

```sh
swift build -c release --product mtk-server
.build/release/mtk-server                 # UDP 127.0.0.1:7777、WebSocket 7778、TUIO 127.0.0.1:3333
.build/release/mtk-server --simulate      # 模擬觸控（125 Hz：一指畫圓、一指滑動、四個鼓面輪流點擊）
```

| 選項 | 說明 |
|---|---|
| `--udp HOST:PORT` | UDP JSON 目的地，可重複（預設 `127.0.0.1:7777`）；IPv6 寫成 `[::1]:7777` |
| `--no-udp` | 不送 UDP JSON |
| `--ws PORT` | WebSocket 埠（預設 7778） |
| `--ws-lan` | WebSocket 開放給區網（預設只接受本機） |
| `--ws-allow-origin ORIGIN` | 只允許指定的網頁來源連線 WebSocket，可重複（預設不檢查），見[限制網頁來源](#限制網頁來源) |
| `--no-ws` | 不開 WebSocket |
| `--tuio HOST:PORT` | TUIO 1.1 目的地（預設 `127.0.0.1:3333`） |
| `--no-tuio` | 不送 TUIO |
| `--vid N`／`--pid N` | 只使用指定的 Vendor／Product ID（可寫 `0x222A`） |
| `--shared` | 不獨占裝置（系統游標仍會跟著動） |
| `--display SEL` | 觸控螢幕所在的顯示器，放在 hello 的 `display` 欄位（預設 `auto` 或環境變數 `MTK_DISPLAY`；格式見 [c-api.md 顯示器對應](c-api.md#顯示器對應)） |
| `--list-displays` | 列出顯示器（id、名稱、解析度、EDID、實體尺寸）後離開 |
| `--simulate` | 使用模擬觸控（模擬面板尺寸沿用 MF156LR 的 309x174mm，`auto` 會選到與實機相同的顯示器） |
| `--verbose` | 印出每個觸控事件 |
| `--stale-touch-timeout SEC` | 觸點幾乎不動超過 SEC 秒就以 cancelled 取消（線材等幽靈觸點；預設 30，0 = 關閉；見 [c-api.md 誤觸](c-api.md#誤觸長時間不動的觸點與放開遺失)） |
| `--gestures` | 同時把觸控合成為系統操作（點擊、捲動、縮放等），見 [gestures.md](gestures.md) |
| `--gestures-dry-run`／`--gestures-swipe dock\|keys`／`--gestures-exclude BUNDLE_ID[,…]` | 手勢選項，見 [gestures.md](gestures.md) |
| `--release-buttons` | 送出左／右／中鍵放開後離開（手勢模式異常結束、滑鼠鍵卡住時的復原，見 [gestures.md](gestures.md)） |
| `--simulate-pattern drums\|gestures\|calibration` | 模擬觸控模式（隱含 `--simulate`；預設 `drums`）；`gestures` 依序做出各種手勢（dry-run），`calibration` 輪流點擊校正十字 |

### 完整本機離線檢查

`scripts/test.sh`（含 `--filter` 路徑）涵蓋可攜性及單元回歸。release 執行檔的 TUIO CLI loopback 需要另跑下列專用腳本。

```sh
scripts/test-tuio-cli-loopback.sh  # 建置本 checkout 的 release mtk-server，執行 TUIO CLI／週期快照 loopback 驗證
scripts/test.sh --disable-sandbox  # 完整單元與離線回歸
```

第一個腳本先跑合成快照判定案例，再建置並只向動態指定的 `127.0.0.1` UDP 埠執行 `mtk-server --simulate-pattern calibration --no-udp --no-ws`，不開觸控硬體或權限。Build 與 CLI 子程序都移除繼承的 `MTK_TEST_SIMULATE_GRANT`，並固定 `MTK_CALIBRATION=off`；合成測試會在 mock Popen 下驗證兩個子程序的環境。它驗證實際 release CLI 的 source/alive/set/fseq，並在模擬觸點空閒、普通 125 Hz frame 停送的區段，確認約每秒的 empty-alive 快照；連續序號與 source 用來排除遺失觸控 burst 後的普通 release 假陽性。預設 build 上限 300 秒、整體上限 600 秒，可用 `MTK_TUIO_BUILD_TIMEOUT` 與 `MTK_TUIO_TEST_TOTAL_TIMEOUT` 調整。腳本最後送 SIGTERM 並檢查正常退出；逾時會終止程序群並等待 leader 結束，且確認 process group 已消失。若 build leader 先退出而子程序仍留在 process group，測試會清理後回報失敗；leader 非零退出時，錯誤會同時保留原始狀態碼、build log 與 cleanup 結果。

`Ctrl+C`、SIGTERM、SIGHUP（關閉終端機）、SIGQUIT 都會先放開手勢按住的滑鼠鍵、釋放裝置再結束。

### 登入後自動執行（LaunchAgent）

```sh
scripts/create-signing-identity.sh                   # 第一次：建立固定的簽章身分（只需一次，見下方）
scripts/install-server-agent.sh [mtk-server 選項…]   # 例：scripts/install-server-agent.sh --no-tuio --display edid:6474:aa15
scripts/uninstall-server-agent.sh
```

安裝為 `~/Library/Application Support/MultiTouchKit/MultiTouchKit Server.app`（bundle ID 與 LaunchAgent 標籤都是 `com.xdxd-lab.multitouchkit.server`，沒有 Dock 圖示），LaunchAgent 執行其中的 `Contents/MacOS/mtk-server`，當機自動重啟，紀錄檔 `~/Library/Logs/mtk-server.log`。常駐時 mtk-server 會獨占觸控螢幕，Unity 等程式請改用 UDP 傳輸。舊版安裝的純執行檔 `…/MultiTouchKit/mtk-server` 會在安裝時自動移除。

#### 授權與簽章

由 launchd 啟動的 mtk-server 需要自己的「輸入監控」權限（使用 `--gestures` 時另需「輔助使用」）。啟動時 mtk-server 會主動請求，
系統會把 **MultiTouchKit Server** 加入 系統設定 → 隱私權與安全性 的這兩個清單並跳出詢問：**在清單中打開它的開關即可**。
授權在已執行的程序內不會生效（觸控介面不需要「輸入監控」也能開啟，但一併獨占的滑鼠相容介面需要；原本的程序中仍會失敗），
所以 mtk-server 每 3 秒以子程序檢查一次，發現新取得的授權就正常收尾並結束，由 LaunchAgent 以新的程序重新啟動
（launchd 的節流可能讓重新啟動延後到約 10 秒；紀錄檔會出現「授權：已取得…」「結束並由 LaunchAgent 重新啟動」）。
手動重新啟動：`launchctl kickstart -k gui/$UID/com.xdxd-lab.multitouchkit.server`。
清單中沒有出現時，可用「＋」選取 `~/Library/Application Support/MultiTouchKit/MultiTouchKit Server.app`（在選檔視窗按 ⌘⇧G 輸入路徑）。
紀錄檔中的「授權：」開頭訊息會說明目前缺少哪一項。

從終端機執行 mtk-server 時，授權的對象是終端機 App（Terminal、iTerm2 等），不是 MultiTouchKit Server。

macOS 記錄授權時看的是程式的簽章身分（designated requirement），不是路徑：

| 簽章 | 簽章身分 | 更新（重新建置後安裝）時 |
|---|---|---|
| ad-hoc（沒有建立簽章身分時） | 內容的雜湊，每次建置都不同 | **每次都要重新授權** |
| 本機自簽憑證「MultiTouchKit Local Signing」 | identifier `com.xdxd-lab.multitouchkit.server`＋憑證，固定 | 授權持續有效 |

1. 執行一次 `scripts/create-signing-identity.sh`：在 login keychain 建立 10 年期的自簽程式碼簽章憑證，並允許 codesign 使用它的私鑰（會詢問一次登入密碼；略過時第一次簽章會跳出詢問，按「永遠允許」）。憑證不需要設為信任，只用於本機，Gatekeeper 不接受（本機建置、由 launchd 啟動的程式不經過 Gatekeeper）。
2. 執行 `scripts/install-server-agent.sh`，它會自動使用這個身分，並印出「簽章身分沒有改變，授權仍有效」或「需要重新授權」。第一次安裝（或從 ad-hoc 改為固定身分）時，在清單中打開 MultiTouchKit Server 的開關。
3. 之後的更新都不必再授權。

- 已有 Apple Development／Developer ID 憑證時，可用 `MTK_SIGN_IDENTITY="憑證名稱" scripts/install-server-agent.sh …` 改用它。
- 移除：`scripts/create-signing-identity.sh --remove`（之後安裝回到 ad-hoc）。
- 安全性：能讀取你 login keychain 的人可以用這個憑證簽出相同身分的程式，並沿用這兩項授權；這等同已經能控制你的帳號。不再需要時請移除。

## 共通

- 伺服器送出的訊息都是 UTF-8 JSON 物件，`type` 區分種類，`v` 為協定版本（目前 1）。新版本只會**新增**欄位，用戶端請忽略不認識的欄位。
- UDP：每個 datagram 一則訊息。WebSocket：每個 text frame 一則訊息。
- 時間 `t` 為奈秒，`mach_absolute_time` 時基；同一台 Mac 上與 C API 的 `mtk_now_ns()`、Swift 的 `MultiTouchClock.now()` 可直接比較。
- 座標 `x`、`y` 為 0...1，原點在觸控面板左上角。

## `frame`：一次觸控掃描（約每 8 ms）

```json
{"type":"frame","v":1,"device":1,"seq":1234,"t":5123456789012,"scan":263280,
 "touches":[
  {"id":17,"cid":0,"phase":"began","x":0.41250,"y":0.73333,"rx":3960,"ry":7040},
  {"id":16,"cid":1,"phase":"stationary","x":0.20000,"y":0.80000,"rx":1920,"ry":7680}
 ]}
```

| 欄位 | 說明 |
|---|---|
| `device` | 裝置編號（從 1 開始；`--simulate` 為 0） |
| `seq` | 每個裝置各自遞增 |
| `t` | 收到 HID 報告的時間（奈秒）。節奏遊戲判定請用它而不是收到訊息的時間 |
| `scan` | 控制器 Scan Time（通常 100 µs 單位）；裝置不支援時省略 |
| `touches[].id` | 每次觸碰唯一（從 1 遞增）；追蹤手指用它 |
| `touches[].cid` | 控制器 Contact Identifier，放開後會重複使用 |
| `touches[].phase` | `began`、`moved`、`stationary`、`ended`、`cancelled` |
| `touches[].x`, `y` | 0...1（小數 5 位） |
| `touches[].rx`, `ry` | 控制器原始座標（ILITEK 為 0...9600） |
| `touches[].p`, `w`, `h`, `conf` | 壓力、寬、高（0...1）、是否為有意觸碰；裝置支援才有（ILITEK 沒有） |
| `touches[].ux`, `uy` | 套用觸控校正前的 x、y；只在該裝置套用校正時才有（`x`、`y` 為校正後的值）。校正工具（`mtk-viewer --calibrate`）以它收集原始位置 |

每個 frame 包含所有仍在螢幕上的觸點（含 `stationary`）與這一次剛放開的觸點，所以單一 frame 就能得到完整狀態。所有手指離開後不再送 frame（不會送空 frame）。

## `device`：裝置加入／移除／重新初始化

```json
{"type":"device","v":1,"event":"added","device":{"id":1,"vendorId":8746,"productId":1,
 "manufacturer":"ILITEK","product":"ILITEK-TP","serial":"","locationId":1048576,"maxContacts":10,"slotsPerReport":10,
 "widthMM":309.3,"heightMM":173.9,"exclusive":true,"calibrated":true}}
```

`event`：`added`、`removed`、`reinitialized`（系統喚醒後，或偵測到控制器退回滑鼠模式時重新送出多點模式初始化；套用的觸控校正改變時也會送出）。
`serial`（沒有時為空字串）、`locationId`（USB 位置）用來識別裝置；`calibrated` 表示正在套用觸控校正。`widthMM`／`heightMM` 為觸控面板實體尺寸，未知時省略。UDP 與 WebSocket 都會送。`--simulate` 不送 `device` 訊息。

## `hello`：WebSocket 連線後的第一則訊息（只有 WebSocket）

```json
{"type":"hello","v":1,"server":"mtk-server","version":"0.1.0",
 "devices":[{"id":1,"vendorId":8746,"productId":1,"manufacturer":"ILITEK","product":"ILITEK-TP",
             "serial":"","locationId":1048576,"maxContacts":10,"slotsPerReport":10,"widthMM":309.3,"heightMM":173.9,
             "exclusive":true,"calibrated":true}],
 "display":{"id":2,"name":"Sculptor (1)","edid":"6474:aa15:0","uuid":"2B0DA454-C0ED-4523-96BE-AFD4B00CD7FE",
            "main":false,"bounds":[1920,0,1920,1080],"pixels":[1920,1080],"hz":60}}
```

`display` 為觸控螢幕所在的顯示器（依 `--display` 選擇；找不到時省略）：`bounds` 是全域 Quartz 座標 `[x, y, 寬, 高]`（點，原點在主螢幕左上、y 向下），`pixels` 為目前解析度。把觸控換算成全域螢幕座標：`X = bounds[0] + x * bounds[2]`、`Y = bounds[1] + y * bounds[3]`。

### WebSocket 連線期限與待送上限

- 連上後須在 30 秒內完成 WebSocket 握手，逾時會斷線。握手完成前不送也不保留任何訊息，完成後先收到 `hello`，再收到之後的訊息。
- 每條連線最多保留 500 則待送訊息（125 Hz 時約 4 秒，另有系統的 socket 緩衝）。用戶端讀得太慢或停止讀取而超過上限時，伺服器會直接斷線，不會略過個別訊息，所以連線期間不會漏收 `ended`。其他用戶端不受影響。
- **斷線時請清除所有觸點**（視為 `cancelled`），再重新連線。重新連線後的第一個 `frame` 就包含仍在螢幕上的所有觸點。該連線要求的手勢暫停會解除，須重送。
- 伺服器紀錄會出現「WebSocket 握手逾時，已斷線」或「WebSocket 用戶端讀取太慢，已斷線」。

UDP JSON 與 TUIO 沒有這項上限：伺服器不保留待送資料，送不出去的 datagram 會直接丟棄。

### 限制網頁來源

WebSocket 不受瀏覽器同源政策限制，預設時這台 Mac 的瀏覽器開啟的任何網頁都可能連上 `mtk-server`，讀取觸控並要求[暫停手勢](#gestures-暫停手勢合成本機-websocket-用戶端送出)。指定 `--ws-allow-origin` 後，只有清單內的網頁來源可以連線：

```sh
.build/release/mtk-server --ws-allow-origin https://example.com --ws-allow-origin http://localhost:8000
```

- 來源寫成 `scheme://host[:port]`，結尾不加 `/`，不含路徑，也不支援萬用字元。scheme、host、port 必須完全相同（不分大小寫，`http` 的 80 與 `https` 的 443 可省略）。`localhost` 與 `127.0.0.1` 是不同來源。格式錯誤時 `mtk-server` 會印出原因並以狀態碼 2 結束。
- 不在清單內的網頁會收到 HTTP 400 並被斷線，不會收到 `hello` 或任何觸控，送出的要求也不會處理。伺服器紀錄出現「WebSocket 拒絕網頁來源」，每 10 秒最多一行，並註明略過幾次。
- **沒有 `Origin` 標頭的用戶端照常連線**，包括 Python 範例、Node.js、Swift 的 `URLSession`（`mtk-viewer`）。UDP 與 TUIO 不受影響。
- **這不是身分驗證，只能防網頁**：瀏覽器會自動送出 `Origin`，網頁不能更改，但其他程式可以不送或任意偽造。
- 以檔案開啟的網頁（`file://`，例如直接開啟 `Examples/web/index.html`）來源是 `null`，預設不放行。可以加上 `--ws-allow-origin null`，但**任何網站都能用 sandbox iframe 送出同樣的 `null`**，等於不再限制網頁。建議改用本機網頁伺服器（例如 `python3 -m http.server 8000 --bind 127.0.0.1`），再允許 `http://localhost:8000`。
- 搭配 `--ws-lan` 時使用同一份清單，不另加限制：檢查只看來源，與連線從哪裡來無關。它擋得住其他電腦上的網頁，擋不住區網內的其他程式，這些程式仍可讀取觸控，所以只在可信任的網路使用 `--ws-lan`。暫停手勢仍只接受 loopback。

### 從其他裝置接收

| 傳輸 | `mtk-server` | 接收端 |
|---|---|---|
| UDP | `--udp <接收端 IP>:7777`（指定後不再送預設的 `127.0.0.1:7777`，兩者都要時重複指定） | 監聽 `0.0.0.0` 或自己的區網位址。只監聽 `127.0.0.1` 收不到 |
| WebSocket | `--ws-lan`。沒有這個選項時，連區網位址會被拒絕 | `ws://<mtk-server 那台 Mac 的 IP>:7778` |

- macOS 防火牆開啟時，`--ws-lan` 可能跳出是否接受連入的詢問，回答前連線會停在握手。
- `t` 是伺服器那台 Mac 的時鐘，不能和其他裝置的時間直接相減。

2026-12-26 在同一台 Mac 以區網位址收送模擬資料：UDP 收到約 490 個 frame，序號沒有缺漏；沒有 `--ws-lan` 時連線被拒絕。`--ws-lan` 的測試停在防火牆詢問，**沒有完成**。同一台 Mac 的收送不經過實體網路，**兩台裝置之間尚未驗證**。

## `display`：觸控螢幕對應的顯示器改變（只有 WebSocket）

```json
{"type":"display","v":1,"display":{"id":2,"name":"Sculptor (1)","edid":"6474:aa15:0", … ,"bounds":[1920,0,1920,1080],"pixels":[1920,1080],"hz":60}}
```

hello 只在連線時送一次；之後對應的顯示器改變時另外送出，內容與 hello 的 `display` 相同（找不到顯示器時為 `null`）。
常見情況：觸控螢幕晚於 `mtk-server` 接上（例如原本被 Unity 獨占），`auto` 從主螢幕改為觸控螢幕；或在「顯示器」設定中重新排列。
需要換算螢幕座標的用戶端請以最後收到的 `display` 為準。

在圖形工作階段，伺服器以不開視窗的 AppKit 事件迴圈接收顯示器變更。若重新排列後落點錯位，請比對既有連線的 `display`、新連線的 `hello.display` 與伺服器紀錄的 `bounds`。三者應反映同一個新位置。若紀錄出現「無法註冊顯示器變更通知」，請一併保留 CGError 代碼。

## `gestures` 暫停手勢合成（本機 WebSocket 用戶端送出）

```js
ws.send(JSON.stringify({ type: "gestures", paused: true }))  // 暫停
ws.send(JSON.stringify({ type: "gestures", paused: false })) // 解除這條連線的要求
```

- 用文字訊息送 UTF-8 JSON，最多 256 bytes。`paused` 必須是布林值。其他類型、格式錯誤、過長或二進位訊息會被忽略。伺服器不回覆確認，舊版會忽略要求。
- 每條連線只有一個暫停狀態，重複設定不累加。只要任一條連線要求暫停，系統手勢就維持暫停。送出 `false` 或伺服器偵測到斷線時解除該連線的要求。重新連線後須重送。
- 只接受來自 loopback 的連線，即使開啟 `--ws-lan` 亦同。請連到 `127.0.0.1` 或 `[::1]`。這項檢查只看連線對端。預設不檢查網頁來源，所以這台 Mac 的瀏覽器開啟的任何網頁都可能暫停手勢，可用 [`--ws-allow-origin`](#限制網頁來源) 限制。
- 暫停範圍是整個伺服器的[手勢合成](gestures.md)，所有用戶端仍會收到觸點。沒啟用手勢時，要求不會啟用手勢或改變輸出。

可用 Node.js 22.4 以上版本執行本機整合測試。測試以模擬觸控、動態埠及 dry-run 驗證多連線、斷線與三種輸出，另測未啟用手勢與限制網頁來源的情況。測試手勢辨識需有可對應的顯示器。

```sh
swift build --product mtk-server
node Tests/GesturePause/loopback.mjs
```

## TUIO 1.1

`/tuio/2Dcur` profile，每個觸控 frame 一個 OSC bundle（時間標記 = 立即）：

```
/tuio/2Dcur source MultiTouchKit@<主機名稱>
/tuio/2Dcur alive <s_id…>            所有仍在螢幕上的觸點
/tuio/2Dcur set <s_id> x y X Y m     這個 frame 按下或移動的觸點（速度 X、Y 為每秒正規化單位，m 固定 0）
/tuio/2Dcur fseq <frame 編號>
```

`s_id` = 觸碰 `id` 的低 31 位元。座標 0...1、原點左上（TUIO 標準）。

伺服器每秒另送一次完整快照。快照共用觸控 frame 的 `fseq` 序列，包含跨裝置的完整 `alive` 清單及每個活躍點的 `set`。沒有觸點時仍送空 `alive`，讓漏收放開封包的接收端恢復同步。快照延用最近 100 ms 內仍在移動的速度，其餘觸點以零速度送出，且快照不改變正常 frame 的速度基準。正常 frame 的 moved 速度以該觸點上一個時間戳較新的真實樣本為基準；stationary 會更新時間與位置基準，但不輸出 `set`，所以靜止一段時間後重新移動時不會把靜止期間算進速度。時間戳非遞增的樣本不會倒退速度基準；ended/cancelled 觸點則會移除其基準。

## 範例用戶端

| 檔案 | 說明 |
|---|---|
| `Examples/python/udp_receiver.py [PORT]` | 印出 UDP JSON |
| `Examples/python/ws_client.py [ws://127.0.0.1:7778] [秒數]` | 只用標準函式庫的 WebSocket 用戶端 |
| `Examples/python/tuio_receiver.py [PORT] [秒數]` | 接收 `/tuio/2Dcur`，支援 OSC `s`／`i`／`f` 與最多 16 層 bundle。畸形或不支援的封包會略過，不計入摘要 |
| `Examples/web/index.html` | 瀏覽器開啟即可畫出觸點；`?ws=ws://主機:埠` 可覆寫網址、`?debug` 顯示診斷。位置換算見下節 |
| Unity `UdpTransport` | 見 [unity.md](unity.md) |

Python WebSocket 範例送出升級請求並讀取回應標頭的總期限為 5 秒，標頭上限為 16 KiB（含結束空行）。若標頭未收完就斷線、逾時或超過上限，用戶端會印出錯誤並以非零狀態結束。

### 網頁範例的位置對齊

觸點座標是「整片觸控面板」的 0..1，網頁的內容區（viewport）通常不等於整片面板：視窗模式時只佔一部分；Safari 以綠色按鈕全螢幕時，若「顯示方式 → 在全螢幕中永遠顯示工具列」開著，頂部的工具列／分頁列仍會佔用。
若直接以 `x × 畫布寬`、`y × 畫布高` 換算，就會出現系統性偏差，例如「底部最準、越往上越偏下」。範例的做法：

1. **建議**：把瀏覽器視窗移到觸控螢幕，按 **F**（或右上角「全螢幕」按鈕）以 Fullscreen API 全螢幕。內容區就是整個螢幕，直接相乘即可，各瀏覽器都準。
2. 其他情況（視窗模式、Safari 綠色按鈕全螢幕）：以 `display.bounds` 與視窗位置（`screenX`／`screenY`，加上視窗外框與內容區的高度差＝上方工具列）換算出觸點在內容區中的位置。前提是頁面縮放為 100%，且開發者工具沒有停靠在側邊或下方；不符合時畫面上會出現警告。`screenY` 的起點各瀏覽器不同，見下方說明。
3. 按 **D**（或網址加 `?debug`）顯示診斷資訊（換算方式、bounds、視窗與內容區的位置、devicePixelRatio）與 9 個校正十字：觸碰十字中心，圓點應落在十字上。

#### `screenY` 從哪裡算起（多台螢幕）

`display.bounds` 是全域座標（原點在主螢幕左上）。Safari 的 `screenX`、`screen.availLeft` 也是全域座標，但 `screenY`、`screen.availTop` 是從**視窗所在的那台螢幕**頂端算起。觸控螢幕的 `bounds` y 不是 0 時，直接相減就會上下差一個 y（議題 #26：2026-12-26 以 Safari 27.2、MF156LR 實機量測，兩個視窗位置都差 1607.5 點左右，等於當時的 y 1607；左右差不到 1 點）。

範例的 `screenOrigin` 不看瀏覽器名稱，依下列順序判斷：

| 條件 | 判斷 | 換算 |
|---|---|---|
| 有 `getScreenDetails` 或 `mozInnerScreenY`，或沒有 `screen.availTop` | Y 是全域座標 | 減 `screenY`，加 `bounds` 的 y |
| `screen.availTop` 不在 0 到 `height − availHeight` 之間 | Y 是全域座標 | 同上 |
| 其餘，且螢幕大小、`availLeft` 與 `bounds` 相符 | 視窗在觸控螢幕上，Y 從它的頂端算起 | 減 `screenY`，不加 `bounds` 的 y |
| 其餘，但不相符 | 視窗在另一台螢幕上 | 不換算：觸點固定在內容區外（`mode` 為 `other-screen`），並顯示警告 |

最後一種情況無法換算，因為網頁拿不到另一台螢幕的全域 Y。即使另一台螢幕與觸控螢幕的 X 起點、寬度都相同，只要高度不同就能分辨。

無法分辨的情況（前兩項發生在 Y 從各螢幕頂端算起的瀏覽器，例如 Safari）：

- **上下排列、大小與 X 起點都相同的兩台螢幕**：兩台回報的數值完全一樣，視窗在另一台時仍會當成在觸控螢幕上，圓點會畫在錯誤的位置。請把其中一台左右錯開，或確定視窗在觸控螢幕上再操作。
- **視窗跨兩台螢幕**：以瀏覽器回報的那台為準。回報的是觸控螢幕時照常換算；回報的是另一台時，觸點不會顯示，包括視窗留在觸控螢幕上的部分。
- **沒有上述介面、Y 卻是全域座標的瀏覽器**：觸控螢幕的 `bounds` y 不是 0，但小於選單列與 Dock 的高度時，可能誤差一個 y；視窗在觸控螢幕上方、大小與 X 起點都相同的主螢幕時，會當成在觸控螢幕上。

以 Fullscreen API 全螢幕時不需要判斷，仍以內容區等於整片面板換算；全螢幕所在的螢幕不是觸控螢幕時會顯示警告。

實機驗證（2026-12-26，macOS 27.2、Safari 27.2、MF156LR，三台螢幕，頁面由本機網頁伺服器開啟）：使用者在面板上操作修正後的範例，下列項目都正確，沒有回報失敗測次；為目視確認，未記錄點擊次數與誤差數值。

- 視窗在觸控螢幕的兩個位置：圓點在手指下。
- 視窗搬到超長螢幕（X 起點、寬度與觸控螢幕相同）與主螢幕：不出現圓點，並顯示警告；搬回觸控螢幕後恢復正常。
- 在觸控螢幕上以綠色按鈕全螢幕、按 F 全螢幕：圓點在手指下。

尚未驗證：Chrome、Firefox 的 `screenY`（假設是全域座標）、其他 Safari 與 macOS 版本、其他面板，以及上述無法分辨的情況。

`getScreenDetails` 只在安全環境（HTTPS、localhost 等）提供；以一般 HTTP 從區域網路開啟時，改由表中其餘的數值條件判斷。

換算邏輯的測試：`scripts/test-web-example.sh`（以 macOS 內建、Safari 所用的 JavaScriptCore 執行）。

2026-10-28 以 `--simulate` 驗證：3 秒內 UDP 376 則、WebSocket 377 則（含 hello）、TUIO 376 個 bundle，frame 間隔中位數 8.00 ms。
