import Foundation
import Testing
@testable import mtk_server

/// `--ws-allow-origin` 的格式與紀錄
@Suite struct WebOriginGateTests {
    @Test(arguments: [
        ("https://example.com", "https://example.com"),
        ("HTTPS://Example.COM", "https://example.com"),
        ("https://example.com:443", "https://example.com"),
        ("http://example.com:80", "http://example.com"),
        ("http://example.com:443", "http://example.com:443"),
        ("http://localhost:8000", "http://localhost:8000"),
        ("http://127.0.0.1:08000", "http://127.0.0.1:8000"),
        ("http://[::1]:8000", "http://[::1]:8000"),
        ("http://[FE80::1]", "http://[fe80::1]"),
        ("chrome-extension://abcdefghijklmnop", "chrome-extension://abcdefghijklmnop"),
        ("null", "null"),
    ])
    func normalizes(text: String, expected: String) {
        #expect(WebOriginGate.normalize(text) == expected)
    }

    /// 瀏覽器不會送出的寫法都要在啟動時報錯，否則使用者以為已經放行
    @Test(arguments: [
        "", "*", "NULL", "example.com", "example.com:8000", "https://", "https://*.example.com", "://example.com",
        "https://example.com/", "https://example.com/page", "https://example.com?x", "https://example.com#x",
        "https://user@example.com", "https://user:pw@example.com", "https://a.example,https://b.example",
        "https://a.example https://b.example", " https://example.com", "https://example.com\n", "https://例子.tw",
        "http://localhost:", "http://localhost:0", "http://localhost:65536", "http://localhost:+80", "http://localhost:80:80",
        "http://127.1", "http://0x7f.0.0.1", "http://127.0.0.0x1", "http://2130706433", "http://256.0.0.1", "http://.",
        "http://[::1", "http://[::1]x", "http://[]", "http://[fe80::1%en0]", "http://[0:0:0:0:0:0:0:1]",
        "http://[::ffff:127.0.0.1]", "file:///tmp/index.html", "file://",
    ])
    func rejectsMalformed(text: String) {
        #expect(WebOriginGate.normalize(text) == nil)
    }

    @Test func logIsSanitizedAndRateLimited() throws {
        let gate = WebOriginGate(allowed: ["https://example.com"], log: { _ in })
        let first = try #require(gate.rejectionLine("https://a\u{1B}[31m\n中" + String(repeating: "x", count: 5000), now: 1))
        #expect(first.hasPrefix("WebSocket 拒絕網頁來源：https://a?[31m??xxx"))
        #expect(first.count < 130)
        #expect(gate.rejectionLine("https://b", now: 2) == nil)
        #expect(gate.rejectionLine("https://c", now: WebOriginGate.logInterval) == nil)
        let next = try #require(gate.rejectionLine("https://d", now: 1 + WebOriginGate.logInterval))
        #expect(next == "WebSocket 拒絕網頁來源：https://d（先前另有 2 次未列出）")
    }
}

/// 以原始 socket 指定 Origin，連線到真正的 WebSocketHub
@Suite(.serialized) struct WebOriginConnectionTests {
    private static let pause = #"{"type":"gestures","paused":true}"#
    private static let allowed: Set<String> = ["https://example.com", "http://localhost:8000"]

    private func expectAccepted(_ headers: [String], by server: HubFixture) async throws {
        let before = server.pauses
        let client = try RawClient(port: server.port)
        defer { client.close() }
        #expect(try client.handshake(headers: headers).hasPrefix("HTTP/1.1 101 "), "\(headers)")
        #expect(try client.nextText() == "hello")
        server.broadcast("frame")
        #expect(try client.nextText() == "frame")
        try client.sendText(Self.pause)
        try await server.wait { server.pauses == before + [true] }
        client.close()
        try await server.wait { server.pauses == before + [true, false] }
    }

    private func expectRejected(_ headers: [String], by server: HubFixture) throws {
        let pauses = server.pauses
        let client = try RawClient(port: server.port)
        defer { client.close() }
        // 暫停要求隨握手一起送出；連線期間持續廣播
        let response = try client.handshake(headers: headers, early: Self.pause)
        server.broadcast("secret")
        #expect(response.hasPrefix("HTTP/1.1 400 "), "\(headers)")
        // 400 之後沒有 hello 或 frame，而且由伺服器斷線
        let rest = client.readUntilClosed(timeout: 5)
        #expect(rest != nil, "沒有斷線：\(headers)")
        #expect(!String(decoding: rest ?? [], as: UTF8.self).contains("hello"))
        #expect(!String(decoding: rest ?? [], as: UTF8.self).contains("secret"))
        server.flush()
        #expect(server.pauses == pauses)
    }

    @Test func withoutListEveryOriginIsAccepted() async throws {
        let server = try await HubFixture()
        defer { server.stop() }
        for headers in [[], ["Origin: https://evil.example"], ["Origin: null"], ["Origin: "], ["Origin: a", "Origin: b"]] {
            try await expectAccepted(headers, by: server)
        }
        let client = try RawClient(port: server.port)
        defer { client.close() }
        #expect(try !client.handshake(headers: ["Origin: https://evil.example"]).contains("MTK-Origin-Check"))
        #expect(!server.logs.contains { $0.contains("拒絕") })
    }

    @Test func listAcceptsMatchingOriginsAndNativeClients() async throws {
        let server = try await HubFixture(allowedOrigins: Self.allowed)
        defer { server.stop() }
        for headers in [[], ["Origin: https://example.com"], ["origin:HTTPS://Example.com"], ["Origin: http://localhost:8000"]] {
            try await expectAccepted(headers, by: server)
        }
        let native = try await HealthyClient(port: server.port)
        native.close()
    }

    @Test func listRejectsOtherOriginsWithoutAffectingOthers() async throws {
        let server = try await HubFixture(allowedOrigins: Self.allowed)
        defer { server.stop() }
        let healthy = try await HealthyClient(port: server.port)
        let rejected = [
            ["Origin: https://evil.example"], ["Origin: null"], ["Origin: "],
            ["Origin: http://example.com"], ["Origin: https://example.com:8443"], ["Origin: https://example.com.evil.example"],
            ["Origin: https://sub.example.com"], ["Origin: https://example.com/"], ["Origin: http://localhost"],
            ["Origin: http://localhost:8001"], ["Origin: http://127.0.0.1:8000"],
            ["Origin: https://example.com", "Origin: https://evil.example"],
            // 用戶端自己帶上伺服器的標記不能冒充已通過
            ["Origin: https://evil.example", "MTK-Origin-Check: accepted"],
        ]
        for headers in rejected {
            try expectRejected(headers, by: server)
            #expect(try await healthy.next() == "secret")
        }
        #expect(server.hasClients)
        healthy.close()
        try await server.wait { !server.hasClients }
        #expect(server.logs.first { $0.contains("拒絕網頁來源") } == "WebSocket 拒絕網頁來源：https://evil.example")
        #expect(server.pauses.isEmpty)
    }

    @Test func nullMustBeListedExplicitly() async throws {
        let server = try await HubFixture(allowedOrigins: ["null"])
        defer { server.stop() }
        try await expectAccepted(["Origin: null"], by: server)
        try await expectAccepted([], by: server)
        try expectRejected(["Origin: https://example.com"], by: server)
    }

    /// 接受與拒絕的連線交錯時，結果要對應到正確的連線
    @Test func concurrentHandshakesKeepTheirOwnResult() async throws {
        let server = try await HubFixture(allowedOrigins: Self.allowed)
        defer { server.stop() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<60 {
                group.addTask {
                    let client = try RawClient(port: server.port)
                    defer { client.close() }
                    let good = index.isMultiple(of: 2)
                    let response = try client.handshake(headers: ["Origin: \(good ? "https://example.com" : "https://evil.example")"])
                    #expect(response.hasPrefix(good ? "HTTP/1.1 101 " : "HTTP/1.1 400 "))
                    if good {
                        #expect(try client.nextText() == "hello")
                    } else {
                        let rest = client.readUntilClosed(timeout: 10)
                        #expect(rest.map { !String(decoding: $0, as: UTF8.self).contains("hello") } == true)
                    }
                }
            }
            try await group.waitForAll()
        }
    }
}
