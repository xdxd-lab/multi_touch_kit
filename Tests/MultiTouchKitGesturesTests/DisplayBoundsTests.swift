import CoreGraphics
import Foundation
import MultiTouchKit
import Testing
@testable import MultiTouchKitGestures

/// 座標換算的 bounds 查詢要少（每次都會等 WindowServer），但顯示器設定改變後一定要更新
@Suite(.serialized) struct DisplayBoundsTests {
    /// 假的顯示器與時鐘：可在 displayID 不變時改變 bounds，並計算查詢次數（只在 queue 上存取）
    final class FakeDisplay: @unchecked Sendable {
        var bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        var queries: [CGDirectDisplayID] = []
        var now = 100.0
    }

    let queue = DispatchQueue(label: "test.bounds")
    let display = FakeDisplay()
    let output = RecordingOutput()

    func makeController() -> GestureController {
        let c = GestureController(configuration: .init(), queue: queue, output: output, clock: { [display] in display.now }) { [display] id in
            display.queries.append(id)
            return display.bounds
        }
        c.displayID = 7
        return c
    }

    func frame(_ index: Int, _ touches: [(id: UInt64, phase: TouchPhase, x: Double, y: Double)]) -> TouchFrame {
        TouchFrame(deviceID: 1, sequence: UInt64(index), timestamp: 1_000_000_000 + UInt64(index) * 8_000_000, scanTime: nil,
                   touches: touches.map { Touch(id: $0.id, contactID: Int($0.id), phase: $0.phase, x: $0.x, y: $0.y, rawX: 0, rawY: 0) })
    }

    /// 拖曳中解析度、排列或旋轉改變，displayID 不變、呼叫端也沒有重設 displayID：期限內就要改用新的 bounds
    @Test func boundsChangeAppliesWithinMaxAgeWithSameDisplayID() {
        let c = makeController()
        queue.sync {
            for i in 0..<30 { c.handle(frame(i, [(1, i == 0 ? .began : .moved, 0.3 + Double(i) * 0.005, 0.5)])) }
            #expect(output.events.last == .mouseDragged(.left, CGPoint(x: (0.3 + 29 * 0.005) * 1000, y: 500)))
            #expect(display.queries.count == 1)
            for (i, bounds) in [CGRect(x: -1920, y: 200, width: 1920, height: 1080),  // 排列與解析度
                                CGRect(x: -1080, y: 0, width: 1080, height: 1920)].enumerated() {  // 旋轉
                display.bounds = bounds
                display.now += GestureController.boundsMaxAge
                c.handle(frame(30 + i, [(1, .moved, 0.25, 0.75)]))
                #expect(output.events.last == .mouseDragged(.left, CGPoint(x: bounds.minX + 0.25 * bounds.width,
                                                                           y: bounds.minY + 0.75 * bounds.height)))
            }
            c.shutdown()
        }
        #expect(!output.buttonHeld)
    }

    /// 沒有手指時 bounds 改變：即使還在期限內，下一次點擊也要落在新的位置
    @Test func newSequenceNeverUsesOldBounds() {
        let c = makeController()
        queue.sync {
            c.handle(frame(0, [(1, .began, 0.5, 0.5)]))
            c.handle(frame(1, [(1, .ended, 0.5, 0.5)]))
            display.bounds = CGRect(x: 2000, y: 0, width: 500, height: 500)
            c.handle(frame(2, [(2, .began, 0.5, 0.5)]))
            c.handle(frame(3, [(2, .ended, 0.5, 0.5)]))
            c.shutdown()
        }
        #expect(output.events.last == .mouseUp(.left, CGPoint(x: 2250, y: 250), clickCount: 1))
    }

    @Test func queriesOnlyWhenNeeded() {
        let c = makeController()
        queue.sync {
            // 10 指、100 Hz、共 1 秒：落下時一次，之後每 boundsMaxAge 一次
            for i in 0...100 {
                let phase: TouchPhase = i == 0 ? .began : .moved
                let touches = (0..<10).map { (k: Int) -> (id: UInt64, phase: TouchPhase, x: Double, y: Double) in
                    (UInt64(k + 1), phase, 0.05 + 0.09 * Double(k), 0.5)
                }
                display.now = 100 + Double(i) / 100
                c.handle(frame(i, touches))
            }
            #expect(display.queries == [7, 7, 7])
            // 換了顯示器立刻重查
            c.displayID = 8
            c.handle(frame(101, [(1, .moved, 0.1, 0.5)]))
            #expect(display.queries == [7, 7, 7, 8])
            c.shutdown()
        }
    }

    /// 第一根手指被忽略（手掌）或當時沒有顯示器時沒有查詢：之後需要座標時不能沿用很久以前的 bounds
    @Test func oldCacheIsNotReusedWhenSequenceStartedWithoutQuery() {
        let c = makeController()
        queue.sync {
            c.handle(frame(0, [(1, .began, 0.5, 0.5)]))
            c.handle(frame(1, [(1, .ended, 0.5, 0.5)]))
            c.displayID = nil
            display.now += 60
            display.bounds = CGRect(x: 2000, y: 0, width: 500, height: 500)
            c.handle(frame(2, [(2, .began, 0.5, 0.5)]))
            c.displayID = 7
            c.handle(frame(3, [(2, .moved, 0.5, 0.5), (3, .began, 0.6, 0.5)]))
            #expect(display.queries.count == 2)
            c.shutdown()
        }
    }

    /// 不需要座標時不查詢（暫停、找不到顯示器、沒有觸點）
    @Test func doesNotQueryWhenNothingIsMapped() {
        let c = makeController()
        queue.sync {
            c.handle(frame(0, []))
            c.setPaused(true)
            c.handle(frame(1, [(1, .began, 0.5, 0.5)]))
            c.handle(frame(2, [(1, .ended, 0.5, 0.5)]))
            c.setPaused(false)
            c.displayID = nil
            c.handle(frame(3, [(2, .began, 0.5, 0.5)]))
            c.handle(frame(4, [(2, .ended, 0.5, 0.5)]))
            c.shutdown()
        }
        #expect(display.queries.isEmpty)
    }

    /// 預設的 bounds 來源與 ScreenMapping 的換算逐位元相同
    @Test func defaultMappingMatchesScreenMapping() {
        let id = CGMainDisplayID()
        let c = GestureController(queue: queue, output: output)
        c.displayID = id
        queue.sync {
            c.handle(frame(0, [(1, .began, 0.123456789, 0.987654321)]))
            c.handle(frame(1, [(1, .ended, 0.123456789, 0.987654321)]))
            c.shutdown()
        }
        let p = ScreenMapping(displayID: id).globalPoint(x: 0.123456789, y: 0.987654321)
        #expect(output.events == [.mouseDown(.left, p, clickCount: 1), .mouseUp(.left, p, clickCount: 1)])
    }
}
