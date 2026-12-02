import Foundation
import MultiTouchKit

/// 從執行中的 mtk-server（WebSocket，見 docs/server-protocol.md）接收觸控。
///
/// 校正時使用：常駐的 mtk-server 獨占著觸控螢幕，viewer 不必請使用者暫停它，直接以 frame 中校正前的座標
/// （`ux`／`uy`，沒有套用校正時就是 `x`／`y`）收集。存檔後 mtk-server 會自動重新載入校正檔。
final class ServerTouchSource: TouchSource, @unchecked Sendable {
    let queue = DispatchQueue(label: "mtk-viewer.server", qos: .userInteractive)
    private let queueKey = DispatchSpecificKey<UInt8>()
    let url: URL
    private let _frameHandler = Locked<(@Sendable (TouchFrame) -> Void)?>(nil)
    private let _disconnectHandler = Locked<(@Sendable () -> Void)?>(nil)
    private let _deviceListHandler = Locked<(@Sendable ([MultiTouchDeviceInfo]) -> Void)?>(nil)
    private let devices = Locked<[MultiTouchDeviceInfo]>([])
    private let startupStateStorage = Locked<ViewerStartupPolicy.ServerState>(.unavailable)
    /// 只在來源佇列上維護；僅保留已交付給接收端的活躍觸點。
    private var activeTouches: [Int: [UInt64: Touch]] = [:]
    private var lastSequences: [Int: UInt64] = [:]
    private var disconnected = false
    /// 只在來源 queue 存取；人工 stop 不會設為 true。
    private var transportFailurePending = false
    private var disconnectNotificationDelivered = false
    private let helloReceived = DispatchSemaphore(value: 0)
    /// stop() 在主執行緒、receive 的回呼在 URLSession 的佇列上存取
    private let connection = Locked<(task: URLSessionWebSocketTask, session: URLSession)?>(nil)

    var frameHandler: (@Sendable (TouchFrame) -> Void)? {
        get { _frameHandler.wrapped }
        set { _frameHandler.wrapped = newValue }
    }

    var disconnectHandler: (@Sendable () -> Void)? {
        get { _disconnectHandler.wrapped }
        set {
            _disconnectHandler.wrapped = newValue
            guard newValue != nil else { return }
            queue.async { [weak self] in self?.deliverDisconnectIfReady() }
        }
    }

    var deviceListHandler: (@Sendable ([MultiTouchDeviceInfo]) -> Void)? {
        get { _deviceListHandler.wrapped }
        set {
            _deviceListHandler.wrapped = newValue
            guard let newValue else { return }
            queue.async { [weak self] in
                guard let self else { return }
                newValue(self.devices.wrapped)
            }
        }
    }

    var connectedDevices: [MultiTouchDeviceInfo] { devices.wrapped }
    var hasConnectionResources: Bool { connection.wrapped != nil }
    var startupState: ViewerStartupPolicy.ServerState { startupStateStorage.wrapped }

    /// Runs a short calibration-store operation only while a hello-backed connection and device
    /// are still live. Serializing this gate with disconnect cleanup prevents stale devices being
    /// treated as the simulated 0/0 device during a reset.
    func withCurrentDevice<T>(matching expected: MultiTouchDeviceInfo,
                              _ body: @escaping @Sendable (MultiTouchDeviceInfo) throws -> T) throws -> T? {
        let operation = { () throws -> T? in
            guard !self.disconnected, self.startupStateStorage.wrapped == .connected,
                  let device = self.devices.wrapped.first(where: { $0.vendorID != 0 || $0.productID != 0 }),
                  Self.sameCalibrationIdentity(device, expected) else { return nil }
            return try body(device)
        }
        if DispatchQueue.getSpecific(key: queueKey) != nil { return try operation() }
        return try queue.sync(execute: operation)
    }

    private static func sameCalibrationIdentity(_ lhs: MultiTouchDeviceInfo, _ rhs: MultiTouchDeviceInfo) -> Bool {
        lhs.id == rhs.id && lhs.vendorID == rhs.vendorID && lhs.productID == rhs.productID
            && lhs.serialNumber == rhs.serialNumber && lhs.locationID == rhs.locationID
    }

    private init(url: URL) {
        self.url = url
        queue.setSpecific(key: queueKey, value: 1)
    }

    /// 連線並等待 hello；`timeout` 內沒有回應（mtk-server 沒有執行或沒開 WebSocket）時回傳 nil
    static func connect(to url: URL, timeout: TimeInterval) -> ServerTouchSource? {
        let source = ServerTouchSource(url: url)
        let session = URLSession(configuration: .ephemeral)
        let task = session.webSocketTask(with: url)
        source.connection.wrapped = (task, session)
        task.resume()
        source.receive()
        guard source.helloReceived.wait(timeout: .now() + timeout) == .success else {
            source.stop()
            return nil
        }
        return source
    }

    /// 連線時就已開始接收
    func start() throws {}

    func stop() {
        // 在來源佇列序列化結束狀態、觸點取消及連線資源釋放。
        if DispatchQueue.getSpecific(key: queueKey) == nil { queue.sync { finishConnection(notifyDisconnect: false) } }
        else { finishConnection(notifyDisconnect: false) }
    }

    private func receive() {
        connection.wrapped?.task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.string(let text)):
                queue.async { self.handle(text) }
                receive()
            case .success(.data(let data)):
                queue.async { self.handle(String(decoding: data, as: UTF8.self)) }
                receive()
            case .success:
                receive()
            case .failure:
                queue.async { self.finishConnection(notifyDisconnect: true) }
            }
        }
    }

    func handle(_ text: String) {
        guard !disconnected,
              let message = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = message["type"] as? String else { return }
        switch type {
        case "hello":
            devices.wrapped = (message["devices"] as? [[String: Any]] ?? []).compactMap(Self.device)
            startupStateStorage.wrapped = .connected
            publishDeviceList()
            helloReceived.signal()
        case "device":
            guard let info = (message["device"] as? [String: Any]).flatMap(Self.device) else { return }
            devices.withLock { list in
                list.removeAll { $0.id == info.id }
                if message["event"] as? String != "removed" { list.append(info) }
            }
            publishDeviceList()
        case "frame":
            guard let deliver = frameHandler, let frame = Self.frame(message) else { return }
            var active = activeTouches[frame.deviceID, default: [:]]
            for touch in frame.touches {
                if touch.phase.isTerminal { active.removeValue(forKey: touch.id) }
                else { active[touch.id] = touch }
            }
            if active.isEmpty { activeTouches.removeValue(forKey: frame.deviceID) }
            else { activeTouches[frame.deviceID] = active }
            lastSequences[frame.deviceID] = frame.sequence
            deliver(frame)
        default:
            break
        }
    }

    /// 傳輸失敗與明確 stop 共用此收尾；只由第一個呼叫者完成清理。
    private func finishConnection(notifyDisconnect: Bool) {
        guard !disconnected else { return }
        disconnected = true
        if startupStateStorage.wrapped == .connected {
            startupStateStorage.wrapped = .disconnectedAfterHello
        }
        transportFailurePending = notifyDisconnect
        let resources = connection.withLock { current in
            defer { current = nil }
            return current
        }
        // 先離開連線鎖再取消，避免 URLSession 回呼與鎖互相等待。
        resources?.task.cancel(with: .goingAway, reason: nil)
        resources?.session.invalidateAndCancel()
        let timestamp = MultiTouchClock.now()
        for (deviceID, active) in activeTouches.sorted(by: { $0.key < $1.key }) where !active.isEmpty {
            let touches = active.values.sorted(by: { $0.id < $1.id }).map { touch -> Touch in
                var cancelled = touch
                cancelled.phase = .cancelled
                return cancelled
            }
            frameHandler?(TouchFrame(deviceID: deviceID, sequence: (lastSequences[deviceID] ?? 0) &+ 1,
                                     timestamp: timestamp, scanTime: nil, touches: touches))
        }
        activeTouches.removeAll()
        lastSequences.removeAll()
        devices.wrapped = []
        publishDeviceList()
        deliverDisconnectIfReady()
    }

    private func publishDeviceList() {
        dispatchPrecondition(condition: .onQueue(queue))
        _deviceListHandler.wrapped?(devices.wrapped)
    }

    /// 觸點與裝置清理完成後，才送出保留的一次性傳輸中斷通知。
    private func deliverDisconnectIfReady() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard transportFailurePending, !disconnectNotificationDelivered,
              let handler = _disconnectHandler.wrapped else { return }
        disconnectNotificationDelivered = true
        handler()
    }

    static func device(_ d: [String: Any]) -> MultiTouchDeviceInfo? {
        guard let id = d["id"] as? Int else { return nil }
        return MultiTouchDeviceInfo(
            id: id, vendorID: d["vendorId"] as? Int ?? 0, productID: d["productId"] as? Int ?? 0,
            manufacturer: d["manufacturer"] as? String ?? "", product: d["product"] as? String ?? "",
            serialNumber: d["serial"] as? String ?? "", locationID: d["locationId"] as? Int ?? 0,
            maxContacts: d["maxContacts"] as? Int ?? 0, slotsPerReport: d["slotsPerReport"] as? Int ?? 0,
            physicalWidthMillimeters: d["widthMM"] as? Double, physicalHeightMillimeters: d["heightMM"] as? Double,
            hasScanTime: false, exclusive: d["exclusive"] as? Bool ?? false, isCalibrated: d["calibrated"] as? Bool ?? false)
    }

    static func frame(_ m: [String: Any]) -> TouchFrame? {
        guard let touches = m["touches"] as? [[String: Any]] else { return nil }
        let phases: [String: TouchPhase] = ["began": .began, "moved": .moved, "stationary": .stationary, "ended": .ended, "cancelled": .cancelled]
        return TouchFrame(
            deviceID: m["device"] as? Int ?? 0, sequence: (m["seq"] as? NSNumber)?.uint64Value ?? 0,
            timestamp: (m["t"] as? NSNumber)?.uint64Value ?? 0, scanTime: nil,
            touches: touches.compactMap { t in
                guard let id = (t["id"] as? NSNumber)?.uint64Value, let phase = (t["phase"] as? String).flatMap({ phases[$0] }),
                      let x = t["x"] as? Double, let y = t["y"] as? Double else { return nil }
                return Touch(id: id, contactID: t["cid"] as? Int ?? 0, phase: phase, x: x, y: y,
                             rawX: t["rx"] as? Int ?? 0, rawY: t["ry"] as? Int ?? 0,
                             uncalibratedX: t["ux"] as? Double, uncalibratedY: t["uy"] as? Double)
            })
    }
}
