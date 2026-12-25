import Foundation
import MultiTouchKit
import Network

/// 非阻塞 UDP 傳送端（JSON 與 TUIO 共用）。
/// 以 connect() 固定目的地：之後的 send() 不必每次查路由、複製位址（每 frame 的核心成本約少 1/4）。
/// 沒有接收端時下一次 send 可能回傳 ECONNREFUSED，與 sendto 一樣忽略。
/// 程式內沒有待送佇列：系統緩衝區滿或目的地未就緒時 send 立即失敗，該 datagram 直接丟棄，不會累積。
final class UDPSender: @unchecked Sendable {
    let label: String
    private let fd: Int32
    private var address = sockaddr_storage()
    private let addressLength: socklen_t

    init?(host: String, port: UInt16) {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_family = AF_UNSPEC
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let info = result else { return nil }
        defer { freeaddrinfo(result) }
        fd = socket(info.pointee.ai_family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        addressLength = info.pointee.ai_addrlen
        withUnsafeMutableBytes(of: &address) { raw in
            raw.copyMemory(from: UnsafeRawBufferPointer(start: info.pointee.ai_addr, count: Int(info.pointee.ai_addrlen)))
        }
        label = "\(host):\(port)"
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, addressLength) }
        }
        guard connected == 0 else {
            close(fd)
            return nil
        }
    }

    deinit {
        close(fd)
    }

    func send(_ bytes: UnsafeRawBufferPointer) {
        _ = Darwin.send(fd, bytes.baseAddress, bytes.count, 0)
    }

    func send(_ bytes: [UInt8]) {
        bytes.withUnsafeBytes { send($0) }
    }

    func send(_ data: Data) {
        data.withUnsafeBytes { send($0) }
    }

    /// 解析 "HOST:PORT"（IPv6 請寫成 [::1]:7777）
    static func parse(_ text: String) -> (host: String, port: UInt16)? {
        guard let colon = text.lastIndex(of: ":"), let port = UInt16(text[text.index(after: colon)...]) else { return nil }
        var host = String(text[..<colon])
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return (host.isEmpty ? "127.0.0.1" : host, port)
    }
}

/// WebSocket 伺服器：把 JSON 文字訊息廣播給所有連線（Network.framework）
///
/// Network.framework 不限制等待送出的訊息數，握手完成前送出的訊息也會一直保留；
/// 累積數千則後釋放連線會遞迴過深而當機。因此只送給握手完成的連線，並限制每條連線的待送數。
final class WebSocketHub: @unchecked Sendable {
    /// 完成握手的期限（秒）。留時間給瀏覽器的「本機網路」授權詢問；等待期間不累積資料
    static let defaultHandshakeTimeout = 30.0
    /// 每條連線的待送上限（125 Hz 時約 4 秒，另有系統的 socket 緩衝）
    static let defaultMaxPendingMessages = 500

    private final class Client: @unchecked Sendable {
        let connection: NWConnection
        /// 握手完成且已送出 hello，可以接收廣播
        var ready = false
        /// 已交給 Network.framework、尚未寫入系統緩衝的訊息數
        var pending = 0
        var handshakeDeadline: DispatchWorkItem?

        init(_ connection: NWConnection) { self.connection = connection }
    }

    private let queue: DispatchQueue
    private let listener: NWListener
    private var clients: [ObjectIdentifier: Client] = [:]
    private var pauseRequests: Set<ObjectIdentifier> = []
    private let setGesturesPaused: @Sendable (Bool) -> Void
    private let hello: @Sendable () -> String
    private let log: @Sendable (String) -> Void
    private let handshakeTimeout: Double
    private let maxPendingMessages: Int
    private let originGate: WebOriginGate?

    /// - Parameters:
    ///   - lan: false 時只接受本機（loopback）連線
    ///   - allowedOrigins: 允許的網頁來源（`WebOriginGate.normalize` 的結果）；空的表示不檢查
    init(port: UInt16, lan: Bool, allowedOrigins: Set<String> = [], queue: DispatchQueue,
         handshakeTimeout: Double = defaultHandshakeTimeout, maxPendingMessages: Int = defaultMaxPendingMessages,
         setGesturesPaused: @escaping @Sendable (Bool) -> Void,
         hello: @escaping @Sendable () -> String, log: @escaping @Sendable (String) -> Void) throws {
        self.queue = queue
        self.setGesturesPaused = setGesturesPaused
        self.hello = hello
        self.log = log
        self.handshakeTimeout = handshakeTimeout
        self.maxPendingMessages = maxPendingMessages
        let originGate = allowedOrigins.isEmpty ? nil : WebOriginGate(allowed: allowedOrigins, log: log)
        self.originGate = originGate
        let parameters = NWParameters.tcp
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        if let originGate {
            options.setClientRequestHandler(queue) { _, headers in originGate.respond(to: headers) }
        }
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        parameters.allowLocalEndpointReuse = true
        if !lan { parameters.requiredInterfaceType = .loopback }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw NWError.posix(.EINVAL) }
        listener = try NWListener(using: parameters, on: nwPort)
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready: log("WebSocket 伺服器：ws://\(lan ? "<本機 IP>" : "127.0.0.1"):\(listener?.port?.rawValue ?? port)")
            case .failed(let error): log("WebSocket 伺服器錯誤：\(error)")
            default: break
            }
        }
        listener.start(queue: queue)
    }

    func cancel() {
        listener.cancel()
        for key in clients.keys { disconnect(key) }
    }

    /// 有沒有完成握手的用戶端（在 queue 上讀取）
    var hasClients: Bool { clients.values.contains { $0.ready } }

    func broadcast(_ text: String) {
        guard hasClients else { return }
        broadcast(Data(text.utf8))
    }

    /// `data` 為 UTF-8 文字
    func broadcast(_ data: Data) {
        for client in clients.values where client.ready { send(data, to: client) }
    }

    private func accept(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        let client = Client(connection)
        clients[key] = client
        connection.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client, clients[key] === client else { return }
            switch state {
            case .ready:
                client.handshakeDeadline?.cancel()
                client.handshakeDeadline = nil
                if originGate != nil {
                    // 被拒絕的連線也會進入 .ready：不送 hello、不讀取訊息，直接斷線
                    guard WebOriginGate.accepted(client.connection) else {
                        disconnect(key)
                        return
                    }
                    receive(on: client.connection)
                }
                send(Data(hello().utf8), to: client)
                client.ready = true
                log("WebSocket 用戶端連線：\(client.connection.endpoint)")
            case .failed, .cancelled:
                disconnect(key)
            default:
                break
            }
        }
        let deadline = DispatchWorkItem { [weak self, weak client] in
            guard let self, let client, clients[key] === client, !client.ready else { return }
            log("WebSocket 握手逾時，已斷線：\(client.connection.endpoint)")
            disconnect(key)
        }
        client.handshakeDeadline = deadline
        queue.asyncAfter(deadline: .now() + handshakeTimeout, execute: deadline)
        connection.start(queue: queue)
        // 檢查來源時，通過後才開始讀取
        if originGate == nil { receive(on: connection) }
    }

    private func disconnect(_ key: ObjectIdentifier) {
        guard let client = clients.removeValue(forKey: key) else { return }
        client.handshakeDeadline?.cancel()
        requestPause(false, from: key)
        client.connection.cancel()
    }

    private func requestPause(_ paused: Bool, from key: ObjectIdentifier) {
        let wasPaused = !pauseRequests.isEmpty
        if paused { pauseRequests.insert(key) } else { pauseRequests.remove(key) }
        let isPaused = !pauseRequests.isEmpty
        if wasPaused != isPaused { setGesturesPaused(isPaused) }
    }

    private struct GestureRequest: Decodable {
        let type: String
        let paused: Bool
    }

    /// 以連線對端判斷，即使 --ws-lan 也只接受 loopback。未知端點一律略過。
    static func pauseRequest(_ data: Data, from endpoint: NWEndpoint) -> Bool? {
        guard data.count <= 256, case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let ip) where ip.isLoopback: break
        case .ipv6(let ip) where ip.isLoopback || (ip.isIPv4Mapped && ip.asIPv4?.isLoopback == true): break
        default: return nil
        }
        guard let request = try? JSONDecoder().decode(GestureRequest.self, from: data),
              request.type == "gestures" else { return nil }
        return request.paused
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] data, context, complete, error in
            guard let self, let connection else { return }
            let key = ObjectIdentifier(connection)
            guard clients[key]?.connection === connection else { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if error != nil || metadata?.opcode == .close || (data == nil && context == nil) {
                disconnect(key)
                return
            }
            if complete, metadata?.opcode == .text, let data,
               let paused = Self.pauseRequest(data, from: connection.endpoint) {
                requestPause(paused, from: key)
            }
            receive(on: connection)
        }
    }

    /// 待送數到達上限時斷線而不丟棄訊息：最後一個 `ended` 之後不會再有 frame，
    /// 默默丟掉會讓用戶端卡住手指；斷線時用戶端會清除觸點。
    private func send(_ data: Data, to client: Client) {
        guard client.pending < maxPendingMessages else {
            log("WebSocket 用戶端讀取太慢，已斷線：\(client.connection.endpoint)（待送 \(client.pending) 則）")
            disconnect(ObjectIdentifier(client.connection))
            return
        }
        client.pending += 1
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "mtk", metadata: [metadata])
        client.connection.send(content: data, contentContext: context, isComplete: true,
                               completion: .contentProcessed { [weak client] _ in client?.pending -= 1 })
    }
}

/// 把每個 frame 分送給 UDP JSON、WebSocket、TUIO。啟動來源後只在來源的序列 queue 上存取。
/// 沒有接收者時不編碼；JSON 與 TUIO 的位元組緩衝區每 frame 重複使用。
final class OutputFanout: @unchecked Sendable {
    var udp: [UDPSender] = []
    var webSocket: WebSocketHub?
    var tuioSender: UDPSender?
    private var tuio: TUIOEncoder
    private var tuioTimer: DispatchSourceTimer?
    /// 仍在螢幕上的觸點，依 id 排序（TUIO alive；最多約 10 筆，線性搜尋）
    private var alive: [Touch] = []
    private var json: [UInt8] = []
    private var osc: [UInt8] = []

    init(tuioSource: String) {
        tuio = TUIOEncoder(source: tuioSource)
    }

    func startTUIOSnapshots(on queue: DispatchQueue, interval: DispatchTimeInterval = .seconds(1)) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard tuioSender != nil, tuioTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.sendTUIOSnapshot() }
        tuioTimer = timer
        timer.resume()
    }

    func stopTUIOSnapshots() {
        tuioTimer?.cancel()
        tuioTimer = nil
    }

    private func sendTUIOSnapshot() {
        guard let tuioSender else { return }
        tuio.encodeSnapshot(alive: alive, timestamp: MultiTouchClock.now(), into: &osc)
        tuioSender.send(osc)
    }

    func send(_ frame: TouchFrame) {
        let wantsJSON = !udp.isEmpty || webSocket?.hasClients == true
        if wantsJSON {
            json.removeAll(keepingCapacity: true)
            TouchJSON.frameBytes(frame, into: &json)
            json.withUnsafeBytes { bytes in for sender in udp { sender.send(bytes) } }
            if let webSocket, webSocket.hasClients { webSocket.broadcast(Data(json)) }
        }
        updateAlive(frame.touches)
        if let tuioSender {
            tuio.encode(alive: alive, updated: frame.touches, onlyChanged: true, timestamp: frame.timestamp, into: &osc)
            tuioSender.send(osc)
        }
    }

    /// 裝置事件（加入、移除、重新初始化）
    func send(message: String) {
        let data = Data(message.utf8)
        for sender in udp { sender.send(data) }
        webSocket?.broadcast(data)
    }

    private func updateAlive(_ touches: [Touch]) {
        for t in touches {
            let index = alive.firstIndex { $0.id >= t.id }
            if t.phase.isTerminal {
                if let index, alive[index].id == t.id { alive.remove(at: index) }
            } else if let index, alive[index].id == t.id {
                alive[index] = t
            } else {
                alive.insert(t, at: index ?? alive.endIndex)
            }
        }
    }
}
