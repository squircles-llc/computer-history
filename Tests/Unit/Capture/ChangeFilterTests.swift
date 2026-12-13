import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import App

struct ChangeFilterTests {
    /// A white screen of 400 by 300 with rectangles, given from the top-left corner, black unless a gray is given.
    private func screen(_ rectangles: [CGRect] = [], gray: CGFloat = 0) -> ScreenImage {
        try! ScreenImage(TestImages.screenImage { context in
            context.setFillColor(gray: gray, alpha: 1)
            for rectangle in rectangles {
                context.fill(CGRect(x: rectangle.minX, y: 300 - rectangle.maxY, width: rectangle.width, height: rectangle.height))
            }
        })
    }

    private func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    /// Whether the filter keeps the image.
    private func keeps(_ filter: inout ChangeFilter, _ image: ScreenImage) -> Bool {
        (try! filter.keep(image)) != nil
    }

    /// Whether the filter keeps each of the screens, in order.
    private func kept(_ filter: inout ChangeFilter, _ screens: [[CGRect]]) -> [Bool] {
        screens.map { keeps(&filter, screen($0)) }
    }

    /// Whether two images have the same pixels.
    private func samePixels(_ first: some ScreenPixels, _ second: some ScreenPixels) -> Bool {
        first.width == second.width && first.height == second.height
            && ChangeFilter.changedPixels(from: first, to: second, below: 0, fewerThan: .max)?.isEmpty == true
    }

    @Test func keepsTheFirstFrameAndAFrameOfAnotherShape() {
        var filter = ChangeFilter(menuBarHeight: 20, scale: 2)
        let first = kept(&filter, [[], []])
        #expect(first == [true, false])
        let reshaped = keeps(&filter, try! ScreenImage(TestImages.screenImage(width: 200, height: 100)))
        #expect(reshaped)
    }

    @Test func replacingAFailedSampleUsesAllTheFreshPixels() throws {
        var filter = ChangeFilter(menuBarHeight: 20, scale: 2)
        let original = try #require(try filter.keep(screen()))
        let letter = rect(100, 80, 6, 10)
        #expect(!keeps(&filter, screen([letter])))
        // A new menu and a very small change would both be ignored normally.
        let fresh = screen([rect(0, 0, 400, 20), letter])
        let replacement = try #require(try filter.keep(fresh, replacingFailedSample: true))
        #expect(original === replacement)
        #expect(samePixels(replacement, fresh))
        #expect(!keeps(&filter, fresh))
    }

    @Test func skippedBytesDoNotCountOrHideAPersistentEdit() throws {
        var filter = ChangeFilter(menuBarHeight: 4, scale: 2)
        let original = try TestImages.screenPixels(.noneSkipFirst, fourth: 0)
        #expect(keeps(&filter, original))
        for fourth: UInt8 in [128, 0, 255] {
            let same = try TestImages.screenPixels(.noneSkipFirst, fourth: fourth, padding: fourth, menu: 80)
            #expect(!keeps(&filter, same))
        }
        let edit = try [UInt8(128), 0, 255].map { fourth in
            try TestImages.screenPixels(.noneSkipFirst, fourth: fourth, menu: 80, lastBlue: 29)
        }
        #expect(edit.map { keeps(&filter, $0) } == [false, false, true])
        let kept = try #require(filter.lastKept)
        #expect(samePixels(kept, edit[2]))
        #expect(kept.withPixels { $0[0] == 80 && $0[3] == 255 })
    }

    @Test func realAlphaCountsEvenWhenAllTheBytesMatch() throws {
        let opaque = try TestImages.screenPixels(.noneSkipFirst, fourth: 120)
        let explicit = try TestImages.screenPixels(.premultipliedFirst, fourth: 255)
        let translucent = try TestImages.screenPixels(.premultipliedFirst, fourth: 120)
        #expect(samePixels(opaque, explicit))
        #expect(!samePixels(opaque, translucent))
        var filter = ChangeFilter(menuBarHeight: 4, scale: 2)
        let states = [opaque, explicit, translucent, translucent, opaque, explicit]
        #expect(states.map { keeps(&filter, $0) } == [true, false, true, false, true, false])
        let kept = try #require(filter.lastKept)
        #expect(kept.withPixels { $0[3] } == 255)
    }

    @Test func equalComponentsInDifferentColorSpacesCanLookDifferent() throws {
        var filter = ChangeFilter(menuBarHeight: 4, scale: 2)
        let standard = try TestImages.screenPixels(.noneSkipFirst, fourth: 0)
        let wide = try TestImages.screenPixels(.noneSkipFirst, fourth: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!)
        #expect([standard, wide, wide, standard].map { keeps(&filter, $0) } == [true, true, false, true])
    }

    @Test func keepsALargeChangeAtOnce() {
        // 250 square points: 1000 pixels at two pixels a point, 250 at one.
        var retina = ChangeFilter(menuBarHeight: 0, scale: 2)
        let under = kept(&retina, [[], [rect(100, 100, 30, 33)]])
        #expect(under == [true, false])
        var other = ChangeFilter(menuBarHeight: 0, scale: 2)
        let at = kept(&other, [[], [rect(200, 200, 40, 25)]])
        #expect(at == [true, true])
        var standard = ChangeFilter(menuBarHeight: 0, scale: 1)
        let atStandard = kept(&standard, [[], [rect(200, 200, 10, 25)]])
        #expect(atStandard == [true, true])
        // A notification, the smallest banner there is, seen in one image only: kept, and so is its going.
        var notified = ChangeFilter(menuBarHeight: 0, scale: 1)
        let banner = kept(&notified, [[], [rect(40, 10, 344, 64)], []])
        #expect(banner == [true, true, true])
    }

    @Test func keepsASmallChangeOnceItPersists() {
        // One letter typed, or a box ticked: 6 × 10 pixels, there in three images in a row.
        var filter = ChangeFilter(menuBarHeight: 0, scale: 2)
        let letter = rect(50, 50, 6, 10)
        let typed = kept(&filter, [[], [letter], [letter], [letter], [letter]])
        #expect(typed == [true, false, false, true, false])
        // A single pixel is enough.
        let pixel = rect(300, 200, 1, 1)
        let dot = kept(&filter, [[letter, pixel], [letter, pixel], [letter, pixel]])
        #expect(dot == [false, false, true])
    }

    @Test func doesNotKeepWhatKeepsChanging() {
        var filter = ChangeFilter(menuBarHeight: 0, scale: 2)
        _ = keeps(&filter, screen())
        let caret = rect(300, 200, 4, 40)
        // An insertion point that blinks: on in every other image, or, caught by images in
        // step with its blinking, on in two images and off in the next two.
        for image in 0..<40 {
            let shown = image < 20 ? image.isMultiple(of: 2) : (image / 2).isMultiple(of: 2)
            let keptBlink = keeps(&filter, screen(shown ? [caret] : []))
            #expect(!keptBlink)
        }
        // One that fades: each shade is seen in two images in a row.
        for image in 0..<24 {
            let keptFade = keeps(&filter, screen([caret], gray: [0, 0.5, 1, 0.5][image / 2 % 4]))
            #expect(!keptFade)
        }
        // A spinner whose spoke moves in every image: no pixel keeps its value.
        for turn in 0..<20 {
            let keptSpinner = keeps(&filter, screen([rect(200 + CGFloat(turn % 8) * 3, 100, 3, 20)]))
            #expect(!keptSpinner)
        }
        // A letter typed while the spinner turns is kept once it has persisted.
        let letter = rect(50, 50, 6, 10)
        let typed = kept(&filter, [[letter, rect(200, 100, 3, 20)], [letter, rect(203, 100, 3, 20)], [letter, rect(206, 100, 3, 20)]])
        #expect(typed == [false, false, true])
    }

    @Test func keepsLettersTypedOneAfterAnotherAsTheyPersist() {
        // One letter typed between two images: the earlier letters stay as the later ones come.
        var filter = ChangeFilter(menuBarHeight: 0, scale: 2)
        let letters = (0..<6).map { rect(10 + CGFloat($0) * 12, 100, 8, 12) }
        let typed = kept(&filter, [[]] + (1...6).map { Array(letters.prefix($0)) })
        #expect(typed == [true, false, false, true, false, false, true])
    }

    /// Text in an 11-point font, drawn as a display of `scale` pixels a point draws it.
    private func text(_ string: String, scale: CGFloat) -> ScreenImage {
        try! ScreenImage(TestImages.screenImage(width: Int(400 * scale), height: Int(300 * scale)) { context in
            context.scaleBy(x: scale, y: scale)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [.font: CTFontCreateUIFontForLanguage(.system, 11, nil)!]))
            context.textPosition = CGPoint(x: 20, y: 150)
            CTLineDraw(line, context)
        })
    }

    @Test(arguments: [1.0, 2.0]) func keepsOneTypedCharacterInASmallFont(scale: Double) {
        // The smallest character there is, at the size of text in a list: a few pixels.
        var filter = ChangeFilter(menuBarHeight: 0, scale: scale)
        let before = text("Meeting at 10", scale: scale), after = text("Meeting at 10,", scale: scale)
        let changed = ChangeFilter.changedPixels(from: before, to: after, below: 0, fewerThan: .max)?.count ?? 0
        #expect(changed > 0 && changed < 100)
        let typed = [before, after, after, after].map { keeps(&filter, $0) }
        #expect(typed == [true, false, false, true])
    }

    @Test func theKeptImageIsTheImageKept() throws {
        var filter = ChangeFilter(menuBarHeight: 20, scale: 1)
        /// What the filter keeps of `image`: its own copy, which must have the image's pixels.
        func keptCopy(_ image: ScreenImage) throws -> Bool {
            guard let kept = try filter.keep(image) else { return false }
            return samePixels(kept, image)
        }
        #expect(try keptCopy(screen()))
        // Changes in the menu bar are not kept, but the kept image has them once a change below is kept.
        for _ in 0..<3 { #expect(!keeps(&filter, screen([rect(0, 0, 100, 20)]))) }
        // A large change, after which the comparison stops counting.
        #expect(try keptCopy(screen([rect(0, 0, 100, 20), rect(100, 100, 200, 100)])))
        // A small change, kept once it persists: only its rows and the menu bar's are copied.
        let small = screen([rect(0, 0, 60, 20), rect(100, 100, 200, 100), rect(10, 250, 6, 10)])
        #expect(!keeps(&filter, small))
        #expect(!keeps(&filter, small))
        #expect(try keptCopy(small))
        // An image of another shape.
        #expect(try keptCopy(ScreenImage(TestImages.screenImage(width: 200, height: 100))))
    }

    @Test func ignoresTheMenuBar() {
        var filter = ChangeFilter(menuBarHeight: 20, scale: 2)
        _ = keeps(&filter, screen())
        let inMenuBar = kept(&filter, [[rect(0, 0, 400, 20)], [rect(0, 0, 400, 20)], [rect(0, 0, 400, 20)]])
        #expect(inMenuBar == [false, false, false])
        // One row below the menu bar, the same change counts: 400 pixels, a small change.
        let below = kept(&filter, [[rect(0, 0, 400, 21)], [rect(0, 0, 400, 21)], [rect(0, 0, 400, 21)]])
        #expect(below == [false, false, true])
    }
}
