import Foundation
import Testing
@testable import MultiTouchKitC

@Suite struct WindowGeometryTests {
    private let offsetBounds = CGRect(x: 10, y: 20, width: 200, height: 100)
    private let point = CGPoint(x: 50, y: 30)

    @Test func nonFlippedOffsetBounds() {
        #expect(windowPixelPoint(point, bounds: offsetBounds, isFlipped: false, scale: 2)
                == CGPoint(x: 80, y: 20))
    }

    @Test func flippedOffsetBounds() {
        #expect(windowPixelPoint(point, bounds: offsetBounds, isFlipped: true, scale: 2)
                == CGPoint(x: 80, y: 180))
    }

    @Test func zeroOriginPreservesExistingMapping() {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
        #expect(windowPixelPoint(point, bounds: bounds, isFlipped: false, scale: 2)
                == CGPoint(x: 100, y: 60))
        #expect(windowPixelPoint(point, bounds: bounds, isFlipped: true, scale: 2)
                == CGPoint(x: 100, y: 140))
    }

    @Test func outsidePointIsNotClamped() {
        let outside = CGPoint(x: 225, y: 5)
        #expect(windowPixelPoint(outside, bounds: offsetBounds, isFlipped: false, scale: 2)
                == CGPoint(x: 430, y: -30))
        #expect(windowPixelPoint(outside, bounds: offsetBounds, isFlipped: true, scale: 2)
                == CGPoint(x: 430, y: 230))
    }
}
