import Darwin
import Foundation
import Testing
@testable import mtk_server

/// 不完成握手或不讀取的用戶端不可拖垮伺服器（以本機 loopback 的動態埠連線）
@Suite(.serialized) struct WebSocketBackpressureTests {
    /// 修正前：未握手的連線累積約 3000 則後釋放，會讓整個測試程序以 SIGBUS 結束。
    @Test func unfinishedHandshakeDoesNotAccumulate() async throws {
        let server = try await HubFixture()
        defer { server.stop() }
        let stalled = try RawClient(port: server.port)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!server.hasClients)
        for _ in 0..<8000 { server.broadcast(frame) }
        server.flush()
        stalled.close()
        // 當機發生在 Network.framework 的執行緒：斷線後再以正常連線確認伺服器仍在運作
        try await Task.sleep(for: .seconds(1))
        let healthy = try await HealthyClient(port: server.port)
        server.broadcast("after")
        #expect(try await healthy.next() == "after")
        healthy.close()
    }

    @Test func handshakeDeadlineClosesConnection() async throws {
        let server = try await HubFixture(handshakeTimeout: 1.5)
        defer { server.stop() }
        let healthy = try await HealthyClient(port: server.port)
        let stalled = try RawClient(port: server.port)
        defer { stalled.close() }
        #expect(stalled.drainUntilClosed(timeout: 5))
        #expect(server.logs.contains { $0.contains("握手逾時") })
        // 已完成握手的連線不受期限影響
        server.broadcast("still here")
        #expect(try await healthy.next() == "still here")
        healthy.close()
    }

    @Test func stalledReaderIsDisconnectedWithoutAffectingOthers() async throws {
        let server = try await HubFixture()
        defer { server.stop() }
        let healthy = try await HealthyClient(port: server.port)
        let stalled = try RawClient(port: server.port)
        defer { stalled.close() }
        try stalled.handshake()
        try stalled.sendText(#"{"type":"gestures","paused":true}"#)
        try await server.wait { server.pauses == [true] }

        // 等正常用戶端收到才送下一則：它一則都不能少，順序也不變
        let padding = String(repeating: "x", count: 4096)
        var sent = 0
        while server.pauses == [true], sent < 20_000 {
            server.broadcast("\(sent) \(padding)")
            #expect(try await healthy.next()?.hasPrefix("\(sent) ") == true)
            sent += 1
        }
        #expect(server.pauses == [true, false])
        #expect(sent > WebSocketHub.defaultMaxPendingMessages)
        #expect(server.logs.contains { $0.contains("讀取太慢") })
        #expect(server.hasClients)
        // 停止讀取的一端恢復讀取後會發現斷線，不會在缺少訊息的情況下繼續
        #expect(stalled.drainUntilClosed(timeout: 5))
        healthy.close()
    }

    private let frame = #"{"type":"frame","v":1,"device":0,"seq":1,"t":1,"touches":[{"id":1,"cid":0,"phase":"moved","x":0.5,"y":0.5}]}"#
}

/// 使用動態埠的 WebSocketHub。與伺服器相同，所有存取都在同一個序列 queue 上。
final class HubFixture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "test.websocket-hub")
    private let hub: WebSocketHub
    private let events = Events()
    let port: UInt16

    private final class Events: @unchecked Sendable {
        let lock = NSLock()
        var logs: [String] = []
        var pauses: [Bool] = []
        func sync<T>(_ body: (Events) -> T) -> T { lock.withLock { body(self) } }
    }

    var logs: [String] { events.sync { $0.logs } }
    var pauses: [Bool] { events.sync { $0.pauses } }
    var hasClients: Bool { queue.sync { hub.hasClients } }

    init(handshakeTimeout: Double = WebSocketHub.defaultHandshakeTimeout, allowedOrigins: Set<String> = []) async throws {
        let events = events
        hub = try WebSocketHub(port: 0, lan: false, allowedOrigins: allowedOrigins, queue: queue,
                               handshakeTimeout: handshakeTimeout,
                               setGesturesPaused: { value in events.sync { $0.pauses.append(value) } },
                               hello: { "hello" },
                               log: { line in events.sync { $0.logs.append(line) } })
        var found: UInt16?
        for _ in 0..<500 where found == nil {
            try await Task.sleep(for: .milliseconds(10))
            found = events.sync { $0.logs.lazy.compactMap { $0.components(separatedBy: "ws://127.0.0.1:").last.flatMap(UInt16.init) }.first }
        }
        port = try #require(found)
    }

    func broadcast(_ text: String) { queue.async { [hub] in hub.broadcast(text) } }
    func flush() { queue.sync {} }
    func stop() { queue.sync { hub.cancel() } }

    func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }
}

final class HealthyClient {
    private let session = URLSession(configuration: .ephemeral)
    private let task: URLSessionWebSocketTask

    init(port: UInt16) async throws {
        task = session.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)")!)
        task.resume()
        #expect(try await next() == "hello")
    }

    func next() async throws -> String? {
        guard case .string(let text) = try await task.receive() else { return nil }
        return text
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}

/// 直接操作 socket，才能停在握手前、停止讀取或指定 Origin
final class RawClient {
    private var fd: Int32

    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var on: Int32 = 1, receiveBuffer: Int32 = 4096
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, 4)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(result == 0)
    }

    func handshake() throws {
        try #require(try handshake(headers: []).hasPrefix("HTTP/1.1 101 "))
    }

    /// 送出握手（`early` 接在握手後一起送出），回傳回應的標頭區段
    func handshake(headers: [String], early: String? = nil) throws -> String {
        let lines = ["GET / HTTP/1.1", "Host: 127.0.0.1", "Upgrade: websocket", "Connection: Upgrade",
                     "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "Sec-WebSocket-Version: 13"] + headers
        try write(Array((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + (early.map(Self.textFrame) ?? []))
        // 依協定等到 101 回應才能送訊息；提早送的訊息，Network.framework 偶爾不會交給伺服器
        var response: [UInt8] = [], byte: UInt8 = 0
        while !response.suffix(4).elementsEqual("\r\n\r\n".utf8) {
            try #require(read(fd, &byte, 1) == 1)
            response.append(byte)
        }
        return String(decoding: response, as: UTF8.self)
    }

    func sendText(_ text: String) throws { try write(Self.textFrame(text)) }

    /// 用戶端送出的 frame 必須加遮罩；這裡用全零遮罩。只支援 125 bytes 以內
    private static func textFrame(_ text: String) -> [UInt8] {
        let bytes = Array(text.utf8)
        return [0x81, 0x80 | UInt8(bytes.count), 0, 0, 0, 0] + bytes
    }

    /// 讀一則伺服器送來的短文字訊息（125 bytes 以內）
    func nextText() throws -> String {
        var header = [UInt8](repeating: 0, count: 2)
        try #require(recv(fd, &header, 2, MSG_WAITALL) == 2)
        try #require(header[0] == 0x81 && header[1] < 126)
        var body = [UInt8](repeating: 0, count: Int(header[1]))
        try #require(recv(fd, &body, body.count, MSG_WAITALL) == body.count)
        return String(decoding: body, as: UTF8.self)
    }

    private func write(_ bytes: [UInt8]) throws {
        try #require(Darwin.write(fd, bytes, bytes.count) == bytes.count)
    }

    /// 讀完剩餘資料並等到對方斷線（EOF 或 RST）；逾時回傳 false
    func drainUntilClosed(timeout: Double) -> Bool { readUntilClosed(timeout: timeout) != nil }

    /// 對方斷線前送來的所有資料；逾時回傳 nil
    func readUntilClosed(timeout: Double) -> [UInt8]? {
        var received: [UInt8] = []
        var interval = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &interval, socklen_t(MemoryLayout<timeval>.size))
        var buffer = [UInt8](repeating: 0, count: 65536)
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { return received }
            if count < 0, errno != EAGAIN, errno != EINTR { return received }
            if count > 0 { received += buffer[..<count] }
        }
        return nil
    }

    func close() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }

    deinit { close() }
}
