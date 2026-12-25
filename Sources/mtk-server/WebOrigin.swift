import Foundation
import MultiTouchKit
import Network

/// `--ws-allow-origin`：WebSocket 握手時檢查網頁來源（Origin 標頭）。只在 WebSocketHub 的 queue 上使用。
///
/// 瀏覽器一定會送出 Origin，網頁無法更改；原生程式通常不送，但可以任意偽造，所以這不是身分驗證。
final class WebOriginGate: @unchecked Sendable {
    private static let marker = (name: "MTK-Origin-Check", value: "accepted")
    /// 兩次紀錄的最短間隔：網頁可以不斷重連，也可以每次換一個來源，所以不分來源一起計算
    static let logInterval: UInt64 = 10_000_000_000

    private let allowed: Set<String>
    private let log: @Sendable (String) -> Void
    private var nextLog: UInt64 = 0
    private var suppressed = 0

    init(allowed: Set<String>, log: @escaping @Sendable (String) -> Void) {
        self.allowed = allowed
        self.log = log
    }

    /// 解析選項值，轉成瀏覽器送出的寫法（小寫、省略預設埠）。只接受 `null` 或 `scheme://host[:port]`。
    /// 瀏覽器不會送出的寫法（路徑、萬用字元、縮寫的 IPv4 等）永遠不會符合，所以視為格式錯誤。
    static func normalize(_ text: String) -> String? {
        if text == "null" { return text }
        guard text.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }), let separator = text.range(of: "://") else { return nil }
        let scheme = text[..<separator.lowerBound].lowercased()
        guard scheme.range(of: "^[a-z][a-z0-9+.-]*$", options: .regularExpression) != nil else { return nil }
        let rest = text[separator.upperBound...].lowercased()
        let host: Substring
        if rest.hasPrefix("[") {
            guard let end = rest.firstIndex(of: "]"),
                  isCanonical(rest[..<end].dropFirst(), family: AF_INET6) else { return nil }
            host = rest[...end]
        } else {
            host = rest.prefix { $0 != ":" }
            guard String(host).range(of: "^[a-z0-9._-]+$", options: .regularExpression) != nil else { return nil }
            // 最後一段是數字時，瀏覽器會當成 IPv4 位址
            let last = host.split(separator: ".").last ?? ""
            if last.allSatisfy(\.isNumber) || last.hasPrefix("0x") {
                guard isCanonical(host, family: AF_INET) else { return nil }
            }
        }
        let suffix = rest[host.endIndex...]
        guard !suffix.isEmpty else { return "\(scheme)://\(host)" }
        let digits = suffix.dropFirst()
        guard suffix.hasPrefix(":"), digits.allSatisfy(\.isNumber), let port = UInt16(digits), port > 0 else { return nil }
        let isDefault = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
        return "\(scheme)://\(host)" + (isDefault ? "" : ":\(port)")
    }

    /// 是不是 IP 位址的標準寫法（IPv6 為最短的壓縮形式，不含 zone 與內嵌的 IPv4）
    private static func isCanonical(_ address: Substring, family: Int32) -> Bool {
        var bytes = in6_addr()
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_pton(family, String(address), &bytes) == 1,
              inet_ntop(family, &bytes, &text, socklen_t(text.count)) != nil else { return false }
        return address.utf8.elementsEqual(text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)))
            && (family == AF_INET || !address.contains("."))
    }

    /// 沒有 Origin（原生程式）放行；有就必須完整符合清單中的一項。
    /// scheme 與 host 不分大小寫，其餘不做任何寬鬆比對。重複的 Origin 會被 Network.framework 併成 "a, b"，不會符合任何一項。
    func allows(_ origins: [String]) -> Bool {
        origins.isEmpty || (origins.count == 1 && allowed.contains(origins[0].lowercased()))
    }

    func respond(to headers: [(name: String, value: String)]) -> NWProtocolWebSocket.Response {
        let origins = headers.filter { $0.name.lowercased() == "origin" }.map(\.value)
        guard allows(origins) else {
            if let line = rejectionLine(origins.joined(separator: ", "), now: MultiTouchClock.now()) { log(line) }
            return .init(status: .reject, subprotocol: nil)
        }
        return .init(status: .accept, subprotocol: nil, additionalHeaders: [Self.marker])
    }

    /// `.reject` 只會回 400，連線仍會進入 `.ready` 並可收發資料，而 handler 不知道是哪一條連線。
    /// 因此以伺服器自己在接受時附上的回應標頭判斷；讀不到就視為拒絕。
    static func accepted(_ connection: NWConnection) -> Bool {
        let metadata = connection.metadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
        return metadata?.additionalServerHeaders?.contains { $0.0 == marker.name && $0.1 == marker.value } == true
    }

    /// 這次拒絕要寫的紀錄；間隔內的只計數，併入下一行
    func rejectionLine(_ origin: String, now: UInt64) -> String? {
        guard now >= nextLog else {
            suppressed += 1
            return nil
        }
        // 內容由對方決定：控制字元與非 ASCII 一律換成 ?，並限制長度
        let printable = String(origin.unicodeScalars.prefix(100).map { (0x20...0x7E).contains($0.value) ? Character($0) : "?" })
        let line = "WebSocket 拒絕網頁來源：\(printable)" + (origin.unicodeScalars.count > 100 ? "…" : "")
            + (suppressed > 0 ? "（先前另有 \(suppressed) 次未列出）" : "")
        nextLog = now + Self.logInterval
        suppressed = 0
        return line
    }
}
