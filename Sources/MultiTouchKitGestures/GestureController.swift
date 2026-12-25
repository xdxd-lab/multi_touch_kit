import AppKit
import CoreGraphics
import Foundation
import MultiTouchKit

/// 把 MultiTouchManager（或 SimulatedTouchSource）的 frame 接到 GestureRecognizer 與 GestureOutput：
/// 座標換算到觸控螢幕所在的顯示器、慣性的計時、前景 App 排除，以及「不讓滑鼠鍵卡住」的各種保護：
/// 結束（`shutdown`）、裝置移除（`cancel`）、系統睡眠、切到被排除的 App、觸控報告中斷（watchdog）時，
/// 都會放開按住的滑鼠鍵並結束進行中的連續手勢。
///
/// `handle(_:)` 必須在建構時指定的 `queue` 上呼叫（通常就是 MultiTouchManager.queue）。
public final class GestureController: @unchecked Sendable {
    /// 建立 controller 時的設定
    public struct Configuration: Sendable {
        /// 手勢辨識參數
        public var recognizer = GestureRecognizer.Configuration()
        /// 這些 bundle ID 的 App 在前景時暫停手勢（手指落下當時判斷）
        public var excludedBundleIDs: Set<String> = []
        /// 計時頻率（慣性捲動）
        public var tickRate: Double = 120
        /// 有手指在螢幕上、卻超過這麼久沒有收到任何觸控報告（裝置斷線、卡住）時，取消手勢並放開按鍵（秒）
        public var watchdogTimeout: Double = 2

        /// 預設值：不排除任何 App、120 Hz 慣性計時、2 秒 watchdog
        public init() {}
    }

    /// 建立時的設定
    public let configuration: Configuration
    /// `handle`／`cancel`／`shutdown` 必須在這個佇列上呼叫；慣性與 watchdog 的計時器也在這裡執行
    public let queue: DispatchQueue
    /// 手勢事件的送出端
    public let output: GestureOutput
    /// 診斷訊息（在 `queue` 或主執行緒上呼叫）；任何執行緒皆可設定
    public var logHandler: (@Sendable (String) -> Void)? {
        get { _logHandler.wrapped }
        set { _logHandler.wrapped = newValue }
    }

    private let _displayID = Locked<CGDirectDisplayID?>(nil)
    private let _frontmostBundleID = Locked<String?>(nil)
    private let _logHandler = Locked<(@Sendable (String) -> Void)?>(nil)
    /// 查詢顯示器的全域 Quartz bounds。CGDisplayBounds 每次都同步等待 WindowServer 回覆（平常約 0.1–0.2 ms，
    /// 忙碌時數 ms），會卡住觸控佇列，所以結果有期限地快取（見 `mappingBounds`）
    private let displayBounds: @Sendable (CGDirectDisplayID) -> CGRect
    /// 快取的 bounds 最多用多久（秒）
    static let boundsMaxAge = 0.5
    /// 目前時間（秒）；測試時可替換
    private let clock: @Sendable () -> Double
    private var observers: [NSObjectProtocol] = []

    // 以下只在 queue 上存取
    private var recognizer: GestureRecognizer
    private var timer: DispatchSourceTimer?
    private var paused = false
    private var suspendedSequence = false
    private var activeTouchIDs: Set<UInt64> = []
    /// 控制器回報 Confidence = false（手掌等非刻意觸碰）的觸點，整個生命週期都不參與手勢。ILITEK 沒有這個欄位
    private var ignoredTouchIDs: Set<UInt64> = []
    private var watchdog: DispatchSourceTimer?
    private var lastFrameTime = 0.0
    private var cachedBounds: (displayID: CGDirectDisplayID, rect: CGRect, time: Double)?
    private var stopped = false

    /// - Parameters:
    ///   - queue: 觸控來源的佇列（通常是 `MultiTouchManager.queue`）
    ///   - output: 送出端，例如 `CGEventGestureOutput` 或 dry-run 用的 `LoggingGestureOutput`
    public convenience init(configuration: Configuration = .init(), queue: DispatchQueue, output: GestureOutput) {
        self.init(configuration: configuration, queue: queue, output: output, displayBounds: { CGDisplayBounds($0) })
    }

    init(configuration: Configuration, queue: DispatchQueue, output: GestureOutput,
         clock: @escaping @Sendable () -> Double = { Double(MultiTouchClock.now()) / 1e9 },
         displayBounds: @escaping @Sendable (CGDirectDisplayID) -> CGRect) {
        self.configuration = configuration
        self.queue = queue
        self.output = output
        self.clock = clock
        self.displayBounds = displayBounds
        recognizer = GestureRecognizer(configuration: configuration.recognizer)
    }

    deinit {
        for o in observers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        timer?.cancel()
        watchdog?.cancel()
    }

    /// 觸控螢幕所在的顯示器；nil 時不送出事件（找不到顯示器）
    public var displayID: CGDirectDisplayID? {
        get { _displayID.wrapped }
        set { _displayID.wrapped = newValue }
    }

    /// 開始追蹤系統睡眠與前景 App（排除清單用）。必須在主執行緒呼叫，且主執行緒要有 run loop。
    @MainActor
    public func startObservingWorkspace() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            queue.async { self.cancel(reason: "系統即將睡眠") }
        })
        guard !configuration.excludedBundleIDs.isEmpty else { return }
        _frontmostBundleID.wrapped = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) {
            [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let self else { return }
            let id = app?.bundleIdentifier
            queue.async { self.frontmostChanged(to: id) }
        })
    }

    /// 前景 App 改變（在 queue 上）。切到被排除的 App 時，進行中的手勢立即取消並忽略到所有手指離開。
    func frontmostChanged(to bundleID: String?) {
        _frontmostBundleID.wrapped = bundleID
        guard let bundleID, configuration.excludedBundleIDs.contains(bundleID), !activeTouchIDs.isEmpty, !suspendedSequence else { return }
        logHandler?("手勢：切換到排除的 App（\(bundleID)），取消進行中的手勢並放開按鍵")
        suspendCurrentSequence()
    }

    /// 在 queue 上暫停或恢復手勢合成。恢復時仍在螢幕上的手指必須先全部離開。
    public func setPaused(_ value: Bool) {
        guard !stopped, paused != value else { return }
        paused = value
        if paused { suspendCurrentSequence() }
        logHandler?(paused ? "手勢：用戶端要求暫停" : "手勢：用戶端已解除暫停")
    }

    private func suspendCurrentSequence() {
        send(recognizer.reset())
        output.releaseAll()
        ignoredTouchIDs.removeAll()
        suspendedSequence = !activeTouchIDs.isEmpty
        updateTimer()
    }

    private var frontmostIsExcluded: Bool {
        guard !configuration.excludedBundleIDs.isEmpty else { return false }
        return _frontmostBundleID.wrapped.map(configuration.excludedBundleIDs.contains) ?? false
    }

    // MARK: - 輸入（在 queue 上）

    /// 處理一個觸控 frame（在 `queue` 上）：換算到觸控螢幕的全域座標、辨識並送出事件。
    /// `displayID` 為 nil（找不到顯示器）時只追蹤手指、不送出事件；進行中的手勢會被取消並放開按鍵
    public func handle(_ frame: TouchFrame) {
        guard !stopped else { return }
        lastFrameTime = clock()
        defer { updateWatchdog() }
        let wasEmpty = activeTouchIDs.isEmpty
        for t in frame.touches {
            if t.phase.isTerminal { activeTouchIDs.remove(t.id) } else { activeTouchIDs.insert(t.id) }
        }
        // watchdog 或裝置重設後若仍收到舊手指的移動，也不能視為新手勢。
        let continued = wasEmpty && frame.touches.contains { !$0.phase.isTerminal && $0.phase != .began }
        if paused || suspendedSequence || continued {
            suspendedSequence = !activeTouchIDs.isEmpty
            return
        }
        // 第一根手指落下時判斷前景 App；被排除就忽略整個手勢直到所有手指離開
        if wasEmpty, frame.touches.contains(where: { $0.phase == .began }), frontmostIsExcluded {
            suspendedSequence = !activeTouchIDs.isEmpty
            send(recognizer.reset())
            updateTimer()
            return
        }
        for t in frame.touches where t.phase == .began && t.confidence == false { ignoredTouchIDs.insert(t.id) }
        let touches = frame.touches.filter { !ignoredTouchIDs.contains($0.id) }
        for t in frame.touches where t.phase.isTerminal { ignoredTouchIDs.remove(t.id) }
        let time = Double(frame.timestamp) / 1e9
        guard let displayID else {
            // 找不到顯示器（例如觸控螢幕的顯示器被拔除）就無法換算座標：手勢進行中時立即取消並放開按鍵，
            // 否則手指離開時的 mouseUp 永遠不會送出，系統會一直認為按鍵按住
            if !recognizer.isIdle {
                logHandler?("手勢：找不到觸控螢幕所在的顯示器，取消進行中的手勢並放開按鍵")
                send(recognizer.reset())
                output.releaseAll()
                updateTimer()
            }
            return
        }
        // 與 ScreenMapping(displayID:).globalPoint 相同的換算，但所有手指共用一份 bounds
        let bounds = touches.isEmpty ? .zero : mappingBounds(of: displayID, newSequence: wasEmpty)
        let mapped = touches.map {
            GestureTouch(id: $0.id,
                         position: CGPoint(x: bounds.origin.x + $0.x * bounds.width, y: bounds.origin.y + $0.y * bounds.height),
                         isDown: !$0.phase.isTerminal)
        }
        send(recognizer.process(mapped, at: time))
        updateTimer()
    }

    /// 換算座標用的 bounds。解析度、排列、旋轉改變時 displayID 可能不變，也不能假設呼叫端會通知，所以：
    /// 第一根手指落下時一定重查（點擊位置不會用到舊的 bounds），手勢進行中最多沿用 `boundsMaxAge` 秒
    private func mappingBounds(of displayID: CGDirectDisplayID, newSequence: Bool) -> CGRect {
        if !newSequence, let cachedBounds, cachedBounds.displayID == displayID,
           lastFrameTime - cachedBounds.time < Self.boundsMaxAge { return cachedBounds.rect }
        let rect = displayBounds(displayID)
        cachedBounds = (displayID, rect, lastFrameTime)
        return rect
    }

    /// 取消進行中的手勢並放開所有按住的鍵（裝置移除、睡眠等）。之後的觸控照常處理。
    public func cancel(reason: String? = nil) {
        let events = recognizer.reset()
        if let reason, !events.isEmpty || !activeTouchIDs.isEmpty { logHandler?("手勢：\(reason)，取消進行中的手勢並放開按鍵") }
        send(events)
        output.releaseAll()
        activeTouchIDs.removeAll()
        ignoredTouchIDs.removeAll()
        suspendedSequence = false
        updateTimer()
        updateWatchdog()
    }

    /// 結束程式前呼叫（在 queue 上）：放開所有按住的鍵、結束連續手勢，之後不再處理任何觸控
    public func shutdown() {
        guard !stopped else { return }
        cancel()
        stopped = true
        timer?.cancel()
        timer = nil
        watchdog?.cancel()
        watchdog = nil
    }

    /// watchdog：有手指在螢幕上卻超過 `watchdogTimeout` 沒有觸控報告時取消（測試用 internal）
    func checkWatchdog(now: Double) {
        guard !activeTouchIDs.isEmpty, now - lastFrameTime > configuration.watchdogTimeout else { return }
        cancel(reason: String(format: "%.1f 秒沒有收到觸控報告（裝置斷線或卡住）", now - lastFrameTime))
    }

    private func updateWatchdog() {
        if !activeTouchIDs.isEmpty && !stopped {
            guard watchdog == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(50))
            t.setEventHandler { [weak self] in self?.checkWatchdog(now: Double(MultiTouchClock.now()) / 1e9) }
            watchdog = t
            t.resume()
        } else if let watchdog {
            watchdog.cancel()
            self.watchdog = nil
        }
    }

    private func send(_ events: [GestureEvent]) {
        guard !events.isEmpty else { return }
        output.send(events)
    }

    private func updateTimer() {
        if recognizer.needsTick {
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: 1 / configuration.tickRate, leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            t.resume()
        } else if let timer {
            timer.cancel()
            self.timer = nil
        }
    }

    private func tick() {
        send(recognizer.tick(at: Double(MultiTouchClock.now()) / 1e9))
        updateTimer()
    }
}
