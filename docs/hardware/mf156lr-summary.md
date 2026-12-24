# MF156LR 硬體與原生驅動資訊摘要（T2）

環境：macOS 26.2（build 25C56），arm64（Apple M4）。
原始輸出：`docs/hardware/mf156lr-raw.txt`（ioreg 全文，約 713 行）。

## 觸控裝置（ILITEK-TP）
- VID/PID：`0x222A`（8746）/ `0x0001`（1），VersionNumber 2
- Manufacturer / Product：ILITEK / ILITEK-TP
- USB 速度：`Device Speed = 1`（Full Speed，12 Mbps）
- 供電：UsbPowerSinkAllocation 400 mA
- Serial Number：無（iSerialNumber = 0）
- HID：DeviceUsagePairs = Digitizer / Touch Screen（Page 13, Usage 4），PrimaryUsagePage 13，PrimaryUsage 4
- MaxInputReportSize：64；Transport：USB；LocationID：0x00100000
- 報告格式含 ReportID 4，含 Tip Switch、Contact Identifier、Contact Count、X/Y 等 Digitizer 元素

## 實際接管的驅動
- 裝置側：`AppleUserUSBHostHIDDevice`（`IOUserClass`，`CFBundleIdentifier` = `com.apple.AppleUserHIDDrivers`，DriverKit）
- 事件側：`AppleUserHIDEventDriver` / `AppleUserHIDEventService`（`CFBundleIdentifier` = `com.apple.AppleUserHIDDrivers`，`IOProviderClass` = `IOHIDInterface`，`IOUserServerName` = `com.apple.driverkit.AppleUserHIDDrivers`）
- 結論：觸控由 Apple 原生 DriverKit HID 驅動接管，未見第三方觸控驅動。
- hidutil 可見兩組 0x222A 節點（ILITEK-TP，AppleUserHIDEventService / AppleUserHIDDevice）。

## 第三方驅動 / 系統擴充
- `systemextensionsctl list`：0 extension(s)
- `kmutil showloaded`：無 hid/touch/ilitek 相關第三方 kext（僅 Apple 的 IOHIDFamily、IOHIDPowerSource、IOUSBHostHIDDevice）

## 顯示器（system_profiler SPDisplaysDataType）
- `SONY TV`：1920×1080 @ 60 Hz，Main Display，Television
- `Sculptor`：1920×2160 @ 100 Hz
- `Sculptor`：1920×1080 @ 60 Hz
- 注意：輸出中**沒有名為 MF156LR 的顯示器**，無法僅憑此輸出確認哪一個是 MF156LR；需人工對照（例如實體連接或顯示器設定）。
- 連接方式未在 SPDisplaysDataType 中明示。

## USB 樹（SPUSBDataType）
- `system_profiler SPUSBDataType` 本次輸出為空，改用 `ioreg -p IOUSB` 取得資料；ILITEK-TP 位於 USB 樹中，其上層 hub/端口的位置未另行確認。

## 待確認
- MF156LR 對應哪一個顯示器節點（見上）。
- 上層 hub 與端口位置（ILITEK-TP 的 parent 未完整追溯）。

## 顯示器對應（使用者確認，2026-10-28）

- MF156LR = 系統名稱「Sculptor」、1920×1080 @ 60Hz 的那台（非主螢幕）。
- 另一台「Sculptor」1920×2160 @ 100Hz 不是 MF156LR；系統中只有一個 ILITEK 觸控裝置。
- 主螢幕為 SONY TV 1920×1080 @ 60Hz。觸控座標必須對應到 MF156LR，不能預設用 `CGMainDisplayID()`。

## 實機驗證紀錄

- 2026-10-28 觸控落點（`mtk-viewer`，`--display` 未指定，auto 選到 id=2 Sculptor `6474:aa15`）：四角與中央落點準確，沒有圓點出現在其他螢幕，10 點同時顯示正常。使用者特別肯定 viewer 的觸控視覺特效，後續的 App／遊戲應沿用此效果。
- 2026-10-28 Unity 6000.3.27f1（測試專案 MultiTouchKitUnityTest，Touch Visualizer，編輯器內 Play Maximized）：10 點正常。D4 修正後重測：滑鼠線誤觸幾乎不再產生持續觸點；Unity 失焦（點主螢幕）不再凍結或殘留觸點；單指長按不會被誤取消。已知：編輯器 Game 視窗內水平位置與手指略有偏差（Game 視窗非全螢幕所致，待以獨立 App 全螢幕驗證）。
- 2026-10-28 Unity Latency Calibration（32 次樣本中位數）：建議判定偏移約 **+16.2 ms**（正值 = 點擊比節拍晚；含觸控延遲＋音訊輸出延遲＋個人習慣），連續 Perfect。第 2 次（Unity 重開後）：約 **-5 ms**，標準差約 31 ms。兩次相差約 21 ms，標準差主要來自人手節奏差異；系統延遲本身很小。遊戲預設判定偏移暫定約 +5 ms（兩次平均），並必須提供玩家自行校正；Perfect 區間需配合約 30 ms 的人手標準差設計。
- 2026-10-28 拔插 USB 與系統睡眠喚醒（Unity Play 中）：觸控自動恢復，不需重新 Play，無殘留觸點。Editor.log 顯示：拔除 →「裝置已移除」→ 重新獨占為新裝置編號、讀到最大觸點數 10；喚醒 →「系統喚醒，重新初始化所有裝置」，之後裝置再次移除並重新接上；回到焦點時事件佇列重新同步（丟棄 0 筆）。
- 2026-10-29 網頁範例（`Examples/web/index.html`，瀏覽器全螢幕於 MF156LR，`mtk-server` WebSocket）：10 點同時顯示正常。觸控螢幕晚於 `mtk-server` 啟動接上時（例如原本被 Unity 獨占），對應顯示器會從主螢幕自動更新為 MF156LR。
- 2026-10-29 9 點觸控校正（`mtk-viewer --calibrate`，透過常駐 `mtk-server`）：平均誤差 0.5 → 0.3 mm，網頁 D 模式驗收偏差變小。使用者觀察：剩餘偏差主要來自**視差**（觸控層與 LCD 之間有玻璃厚度），垂直正對螢幕點擊時明顯更準。建議以平常使用（遊玩）的姿勢與視角進行校正；換姿勢或擺放角度時可重新校正。
- 2026-10-29 常駐服務更新重裝：簽章身分不變，「輔助使用」「輸入監控」授權仍有效，不必重新授權。
- 2026-12-24 獨立 macOS Player（macOS 27.2、M4 Max、Unity 6000.3.27f1、arm64、Mono）以 `edid:6474:aa15` 選到 MF156LR 副螢幕（本次 ID 3，1920×1080、1×）。`KeyWindow` 在移動及縮放視窗前後均通過幾何檢查。真人單指透過常駐 `mtk-server` 的 UDP 輸出點測 1498×830 視窗，首次五筆落點集中於左下，僅第 1 點通過。重測 5/5 通過，最大誤差 13.06 px，低於 16.60 px 門檻。2×、全螢幕、Intel、IL2CPP 與 Unity 2022.3 未驗證。詳見 [兩次點測紀錄](../unity.md#keywindow-驗收獨立-player)。
