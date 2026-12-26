import CoreGraphics
import Testing
import MultiTouchKit
@testable import mtk_viewer

/// 換算結果必須與 `ScreenMapping.cocoaPoint` 相同，而且顯示器改變後要更新
@MainActor
@Suite struct ScreenPointMapperTests {
    private final class Displays {
        var bounds: [CGDirectDisplayID: CGRect] = [
            1: CGRect(x: 0, y: 0, width: 1512, height: 982),
            2: CGRect(x: -1920, y: -98, width: 1920, height: 1080),
        ]
        var main: CGDirectDisplayID = 1
        var time: UInt64 = 5_000_000_000
        var queries = 0
    }

    private let displays = Displays()

    private func mapper(_ mapping: ScreenMapping) -> ScreenPointMapper {
        let displays = displays
        return ScreenPointMapper(mapping: mapping,
                                 displayBounds: { displays.queries += 1; return displays.bounds[$0] ?? .zero },
                                 mainDisplayID: { displays.main },
                                 now: { displays.time })
    }

    @Test("非主螢幕、負座標、主螢幕高度不同")
    func secondaryDisplay() {
        let m = mapper(ScreenMapping(displayID: 2))
        #expect(m.cocoaPoint(x: 0, y: 0) == CGPoint(x: -1920, y: 1080))
        #expect(m.cocoaPoint(x: 0.25, y: 0.75) == CGPoint(x: -1440, y: 270))
        #expect(m.cocoaPoint(x: 1, y: 1) == CGPoint(x: 0, y: 0))
        m.mapping.rotation = .degrees90
        #expect(m.cocoaPoint(x: 0.25, y: 0.75) == CGPoint(x: -1440, y: 810))
    }

    @Test("與 ScreenMapping 逐位元相同（這台電腦上的所有顯示器）")
    func matchesScreenMapping() {
        var ids = DisplayLocator.onlineDisplays().map(\.id)
        if ids.isEmpty { ids = [CGMainDisplayID()] }
        for id in ids {
            for rotation in [ScreenMapping.Rotation.none, .degrees90, .degrees180, .degrees270] {
                for flip in [false, true] {
                    let mapping = ScreenMapping(displayID: id, rotation: rotation, flipX: flip, flipY: !flip)
                    let m = ScreenPointMapper(mapping: mapping)
                    for i in 0...10 {
                        let x = Double(i) / 7 - 0.1, y = Double(i * i) / 93
                        let old = mapping.cocoaPoint(x: x, y: y), new = m.cocoaPoint(x: x, y: y)
                        #expect(old.x.bitPattern == new.x.bitPattern && old.y.bitPattern == new.y.bitPattern)
                    }
                }
            }
        }
    }

    @Test("沒有改變時只查一次")
    func reusesBounds() {
        let m = mapper(ScreenMapping(displayID: 2))
        for i in 0..<100 { _ = m.cocoaPoint(x: Double(i) / 100, y: 0.5) }
        #expect(displays.queries == 2)
    }

    @Test("收到變更完成的通知後立即更新，包含只有主螢幕改變")
    func reconfiguration() {
        let m = mapper(ScreenMapping(displayID: 2))
        #expect(m.cocoaPoint(x: 0, y: 0) == CGPoint(x: -1920, y: 1080))
        displays.bounds[2] = CGRect(x: 1512, y: 0, width: 1280, height: 720)
        m.displaysReconfigured(.beginConfigurationFlag)
        #expect(m.cocoaPoint(x: 0, y: 0) == CGPoint(x: -1920, y: 1080))
        m.displaysReconfigured([.movedFlag, .setModeFlag])
        #expect(m.cocoaPoint(x: 0, y: 0) == CGPoint(x: 1512, y: 982))
        displays.main = 2
        m.displaysReconfigured(.setMainFlag)
        #expect(m.cocoaPoint(x: 0, y: 0) == CGPoint(x: 1512, y: 720))
    }

    @Test("沒有收到通知時，期限到了也會更新")
    func expires() {
        let m = mapper(ScreenMapping(displayID: 2))
        _ = m.cocoaPoint(x: 0, y: 0)
        displays.bounds[2] = CGRect(x: 1512, y: 0, width: 1280, height: 720)
        displays.time += ScreenPointMapper.maxAge - 1
        #expect(m.cocoaPoint(x: 0, y: 0) == CGPoint(x: -1920, y: 1080))
        displays.time += 1
        #expect(m.cocoaPoint(x: 0, y: 0) == CGPoint(x: 1512, y: 982))
    }

    @Test("換成另一台顯示器時立即更新")
    func displayIDChange() {
        let m = mapper(ScreenMapping(displayID: 2))
        _ = m.cocoaPoint(x: 0, y: 0)
        m.mapping.displayID = 1
        #expect(m.cocoaPoint(x: 0, y: 0) == CGPoint(x: 0, y: 982))
    }
}
