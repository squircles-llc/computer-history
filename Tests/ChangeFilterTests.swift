import CoreGraphics
import Testing
@testable import App

struct ChangeFilterTests {
    private func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    @Test func keepsTheFirstFrameAndFramesWithoutChangeInformation() {
        var filter = ChangeFilter(menuBarHeight: 52)
        let result1 = filter.shouldKeepFrame(changedRects: [.zero])
        #expect(result1)
        let result2 = filter.shouldKeepFrame(changedRects: nil)
        #expect(result2)
    }

    @Test func skipsSmallChangesAndKeepsLargeOnes() {
        var filter = ChangeFilter(menuBarHeight: 52)
        _ = filter.shouldKeepFrame(changedRects: nil)
        let result3 = filter.shouldKeepFrame(changedRects: [rect(100, 100, 30, 33)])
        #expect(!result3)
        let result4 = filter.shouldKeepFrame(changedRects: [rect(400, 400, 40, 25)])
        #expect(result4)
    }

    @Test func ignoresTheMenuBar() {
        var filter = ChangeFilter(menuBarHeight: 52)
        _ = filter.shouldKeepFrame(changedRects: nil)
        let result5 = filter.shouldKeepFrame(changedRects: [rect(4836, 10, 242, 36)])
        #expect(!result5)
        // Only the 8 rows below the menu bar count: 100 × 8 pixels.
        let result6 = filter.shouldKeepFrame(changedRects: [rect(0, 0, 100, 60)])
        #expect(!result6)
        let result7 = filter.shouldKeepFrame(changedRects: [rect(0, 0, 200, 60)])
        #expect(result7)
    }

    @Test func addsUpSlowChangesButCountsARepeatedRegionOnce() {
        var filter = ChangeFilter(menuBarHeight: 0)
        _ = filter.shouldKeepFrame(changedRects: nil)
        // A blinking insertion point never adds up.
        for _ in 0..<50 {
            let result8 = filter.shouldKeepFrame(changedRects: [rect(300, 300, 4, 40)])
            #expect(!result8)
        }
        // Letters typed one after another do.
        var kept = false
        for letter in 0..<5 where !kept {
            kept = filter.shouldKeepFrame(changedRects: [rect(310 + CGFloat(letter) * 20, 300, 20, 40)])
        }
        #expect(kept)
    }
}
