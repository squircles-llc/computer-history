import CoreGraphics
import Testing
@testable import App

struct ChangeFilterTests {
    /// A white screen of 400 by 300 with black rectangles, given from the top-left corner.
    private func screen(_ rectangles: [CGRect] = []) -> ScreenImage {
        try! ScreenImage(TestImages.screenImage { context in
            context.setFillColor(.black)
            for rectangle in rectangles {
                context.fill(CGRect(x: rectangle.minX, y: 300 - rectangle.maxY, width: rectangle.width, height: rectangle.height))
            }
        })
    }

    private func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    @Test func keepsTheFirstFrameAndAFrameOfAnotherShape() {
        var filter = ChangeFilter(menuBarHeight: 20)
        let result1 = filter.shouldKeepFrame(screen())
        #expect(result1)
        let result2 = filter.shouldKeepFrame(screen())
        #expect(!result2)
        let result3 = filter.shouldKeepFrame(try! ScreenImage(TestImages.screenImage(width: 200, height: 100)))
        #expect(result3)
    }

    @Test func skipsSmallChangesAndKeepsLargeOnes() {
        var filter = ChangeFilter(menuBarHeight: 20)
        _ = filter.shouldKeepFrame(screen())
        // 30 × 33 = 990 pixels.
        let result4 = filter.shouldKeepFrame(screen([rect(100, 100, 30, 33)]))
        #expect(!result4)
        // 40 × 25 = 1000 pixels.
        let result5 = filter.shouldKeepFrame(screen([rect(200, 200, 40, 25)]))
        #expect(result5)
    }

    @Test func ignoresTheMenuBar() {
        var filter = ChangeFilter(menuBarHeight: 20)
        _ = filter.shouldKeepFrame(screen())
        let result6 = filter.shouldKeepFrame(screen([rect(0, 0, 400, 20)]))
        #expect(!result6)
        // Only the 8 rows below the menu bar count: 100 × 8 pixels, then 200 × 8.
        let result7 = filter.shouldKeepFrame(screen([rect(0, 0, 100, 28)]))
        #expect(!result7)
        let result8 = filter.shouldKeepFrame(screen([rect(0, 0, 200, 28)]))
        #expect(result8)
    }

    @Test func addsUpSlowChangesButNotOneThatComesAndGoes() {
        var filter = ChangeFilter(menuBarHeight: 0)
        _ = filter.shouldKeepFrame(screen())
        // A blinking insertion point never adds up.
        for blink in 0..<50 {
            let result9 = filter.shouldKeepFrame(screen(blink.isMultiple(of: 2) ? [rect(300, 200, 4, 40)] : []))
            #expect(!result9)
        }
        // Letters typed one after another do: each is 300 pixels, and no image differs
        // from the one before it by more than that.
        var letters: [CGRect] = []
        var keptAfter: Int?
        for letter in 0..<5 where keptAfter == nil {
            letters.append(rect(10 + CGFloat(letter) * 20, 100, 10, 30))
            if filter.shouldKeepFrame(screen(letters)) { keptAfter = letter + 1 }
        }
        #expect(keptAfter == 4)
        // The count starts again from the frame that was kept.
        let result10 = filter.shouldKeepFrame(screen(letters + [rect(200, 100, 10, 30)]))
        #expect(!result10)
    }
}
