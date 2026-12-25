import Testing
@testable import App

struct ScreenChangeTests {
    /// A screen of 320 × 180 gray pixels, with the given rectangles white.
    private func screen(white: [PixelRegion] = []) -> PixelImage {
        var bytes = [UInt8](repeating: 128, count: 320 * 180 * 4)
        for region in white {
            for y in region.y..<(region.y + region.height) {
                for x in region.x..<(region.x + region.width) { for channel in 0..<3 { bytes[(y * 320 + x) * 4 + channel] = 255 } }
            }
        }
        return PixelImage(width: 320, height: 180, bytes: bytes)
    }

    /// Whether a region found on a gray screen holds for another screen.
    private func keeps(_ region: PixelRegion, _ screen: PixelImage) -> Bool {
        let change = ScreenChange(screen), changed = change.changedCells(since: ScreenChange(self.screen()))
        return ScreenChange.isSmall(changed) && change.keeps([region], changed: changed)
    }

    @Test func regionsHoldWhereLittleChangedAwayFromThem() {
        let picture = PixelRegion(x: 20, y: 20, width: 100, height: 60)
        let before = ScreenChange(screen())
        // A cursor's worth far from the picture.
        #expect(keeps(picture, screen(white: [PixelRegion(x: 280, y: 150, width: 6, height: 6)])))
        #expect(ScreenChange(screen()).changedCells(since: before).isEmpty)
        // A change inside the picture, or beside it.
        #expect(!keeps(picture, screen(white: [PixelRegion(x: 50, y: 40, width: 6, height: 6)])))
        #expect(!keeps(picture, screen(white: [PixelRegion(x: 125, y: 40, width: 6, height: 6)])))
        // Much changed elsewhere: a new picture may have come.
        #expect(!keeps(picture, screen(white: [PixelRegion(x: 160, y: 90, width: 160, height: 90)])))
    }
}
