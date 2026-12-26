import CoreGraphics
import Dispatch
import MultiTouchKit

/// 與 `ScreenMapping.cocoaPoint` 相同的換算，但沿用查過的顯示器 bounds。
/// `CGDisplayBounds` 與 `CGMainDisplayID` 每次都會同步等待 WindowServer，而 viewer 每個觸點、每次重畫都要換算。
///
/// 顯示器重新設定（解析度、排列、旋轉、主螢幕）時由系統通知清除。通知要經過主執行緒的 run loop，
/// 也沒有辦法確認一定會送達，所以另外設期限：漏掉通知時，最多 `maxAge` 後也會更新。
@MainActor
final class ScreenPointMapper {
    /// 沒有收到通知時，bounds 最多沿用的時間
    static let maxAge: UInt64 = 1_000_000_000

    var mapping: ScreenMapping
    private let displayBounds: (CGDirectDisplayID) -> CGRect
    private let mainDisplayID: () -> CGDirectDisplayID
    private let now: () -> UInt64
    private var cached: (display: CGRect, main: CGRect, id: CGDirectDisplayID, time: UInt64)?

    init(mapping: ScreenMapping = ScreenMapping(),
         displayBounds: @escaping (CGDirectDisplayID) -> CGRect = { CGDisplayBounds($0) },
         mainDisplayID: @escaping () -> CGDirectDisplayID = { CGMainDisplayID() },
         now: @escaping () -> UInt64 = { MultiTouchClock.now() }) {
        self.mapping = mapping
        self.displayBounds = displayBounds
        self.mainDisplayID = mainDisplayID
        self.now = now
    }

    /// AppKit 螢幕座標（原點在主螢幕左下、y 向上）
    func cocoaPoint(x: Double, y: Double) -> CGPoint {
        let (u, v) = mapping.orient(x: x, y: y)
        let (display, main) = currentBounds()
        return CGPoint(x: display.origin.x + u * display.width,
                       y: main.height - (display.origin.y + v * display.height))
    }

    private func currentBounds() -> (display: CGRect, main: CGRect) {
        let time = now()
        if let cached, cached.id == mapping.displayID, time - cached.time < Self.maxAge {
            return (cached.display, cached.main)
        }
        let display = displayBounds(mapping.displayID), main = displayBounds(mainDisplayID())
        cached = (display, main, mapping.displayID, time)
        return (display, main)
    }

    /// 開始接收顯示器重新設定的通知。登記後不會解除，這個物件會保留到程式結束
    func observeReconfiguration() {
        CGDisplayRegisterReconfigurationCallback({ _, flags, context in
            guard let context else { return }
            let mapper = Unmanaged<ScreenPointMapper>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { MainActor.assumeIsolated { mapper.displaysReconfigured(flags) } }
        }, Unmanaged.passRetained(self).toOpaque())
    }

    /// 開始變更時的通知略過（這時查到的還是舊值），變更完成後才清除
    func displaysReconfigured(_ flags: CGDisplayChangeSummaryFlags) {
        guard !flags.contains(.beginConfigurationFlag) else { return }
        cached = nil
    }
}
