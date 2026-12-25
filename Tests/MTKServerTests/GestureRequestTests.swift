import Foundation
import Network
import Testing
@testable import mtk_server

@Suite struct GestureRequestTests {
    private let pause = #"{"type":"gestures","paused":true}"#

    private func request(_ text: String, _ host: NWEndpoint.Host = "127.0.0.1") -> Bool? {
        WebSocketHub.pauseRequest(Data(text.utf8), from: .hostPort(host: host, port: 55555))
    }

    @Test func onlyNumericLoopbackPeers() {
        for peer: NWEndpoint.Host in ["127.0.0.1", "::1", "::ffff:127.0.0.1"] {
            #expect(request(pause, peer) == true)
            #expect(request(#"{"paused":false, "type":"gestures"}"#, peer) == false)
        }
        for peer: NWEndpoint.Host in ["192.0.2.1", "2001:db8::1", "::ffff:192.0.2.1", "localhost", "0.0.0.0", "::"] {
            #expect(request(pause, peer) == nil)
        }
        #expect(WebSocketHub.pauseRequest(Data(pause.utf8), from: .unix(path: "socket")) == nil)
    }

    @Test func ignoresUnknownAndMalformedRequests() {
        for text in ["", "{", "null", "[]", "{}", pause + pause, pause + String(repeating: " ", count: 256),
                     #"{"type":"other","paused":true}"#, #"{"type":"gestures","paused":"true"}"#,
                     #"{"type":"gestures","paused":1}"#, #"{"type":"gestures","paused":null}"#] {
            #expect(request(text) == nil)
        }
    }
}
