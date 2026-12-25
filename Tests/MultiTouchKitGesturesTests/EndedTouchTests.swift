import CoreGraphics
import Testing
@testable import MultiTouchKitGestures

/// 已離開的手指不能在手勢進行中累積（一指按住、其他手指反覆點擊），但點擊判定仍要用到它們的起點
@Suite struct EndedTouchTests {
    /// 一指按住，其他手指點 `taps` 次（每次都是新編號）。`dragging` 為 false 時第一指完全不動，一直停在等待判定
    func holdAndTap(_ d: inout Driver, taps: Int, dragging: Bool) {
        for i in 0...30 { d.frame([(1, dragging ? 100 + Double(i) * 5 : 250, 300, true)]) }
        #expect(d.take().isEmpty == !dragging)
        for i in 0..<taps {
            d.frame([(1, 250, 300, true), (UInt64(i + 2), 600, 300, true)])
            d.frame([(1, 250, 300, true), (UInt64(i + 2), 600, 300, false)])
        }
    }

    @Test(arguments: [false, true]) func endedTouchesDoNotAccumulate(dragging: Bool) {
        var d = Driver()
        holdAndTap(&d, taps: 200, dragging: dragging)
        #expect(d.recognizer.order == [1])
        #expect(Set(d.recognizer.starts.keys) == [1])
        // 按住的手指照常結束，下一次點擊不受影響
        d.frame([(1, 250, 300, false)])
        #expect(d.take() == (dragging ? [.mouseUp(.left, CGPoint(x: 250, y: 300), clickCount: 1)] : []))
        #expect(d.recognizer.isIdle && d.recognizer.order.isEmpty && d.recognizer.starts.isEmpty)
        d.frame([(900, 700, 300, true)])
        d.frame([(900, 700, 300, false)])
        #expect(d.take() == [.mouseDown(.left, CGPoint(x: 700, y: 300), clickCount: 1),
                             .mouseUp(.left, CGPoint(x: 700, y: 300), clickCount: 1)])
    }

    /// 按住不動時點過很多次，之後兩指一起移動仍要辨識成捲動，並以仍在螢幕上的兩指為準
    @Test func scrollAfterManyTapsUsesFingersStillDown() {
        var d = Driver()
        holdAndTap(&d, taps: 200, dragging: false)
        for i in 0...10 { d.frame([(1, 250, 300 + Double(i) * 5, true), (900, 350, 300 + Double(i) * 5, true)]) }
        let events = d.take()
        #expect(events.first == .pointer(CGPoint(x: 300, y: 300)))
        #expect(events.reduce(0.0) { if case .scroll(_, let dy, _) = $1 { $0 + dy } else { $0 } } == 50)
    }

    /// 兩指輪流接觸（從未三指同時），共三指：右鍵在最先落下兩指的起點中點，不論誰先離開
    @Test(arguments: [[2, 3, 1], [1, 2, 3]] as [[UInt64]]) func staggeredTapUsesFirstTwoLandings(liftOrder: [UInt64]) {
        let x: [UInt64: Double] = [1: 100, 2: 200, 3: 600]
        var d = Driver()
        var live: [UInt64] = [1]
        func step(lifting: UInt64? = nil) {
            for i in 0..<3 {
                d.frame(live.map { ($0, x[$0]! + Double(i), 300, !($0 == lifting && i == 2)) })
            }
            live.removeAll { $0 == lifting }
        }
        step()
        live.append(2)
        step()
        step(lifting: liftOrder[0])
        live.append(3)
        step()
        step(lifting: liftOrder[1])
        step(lifting: liftOrder[2])
        let c = CGPoint(x: 150, y: 300)
        #expect(d.take() == [.pointer(c), .mouseDown(.right, c, clickCount: 1), .mouseUp(.right, c, clickCount: 1)])
    }
}
