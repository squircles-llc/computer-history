import AppKit
import SwiftUI
import Testing
@testable import App

/// The timeline's glass bars: as elements of the system's glass layers, and as SwiftUI
/// shapes when those layers are not as expected.
@MainActor @Suite(.timeLimit(.minutes(1))) struct TimelineBarGlassTests {
    private static let tints: [NSColor] = [.systemBlue, .systemGreen, .systemOrange]

    private func makeGlass(usesElements: Bool? = nil) -> (TimelineBarGlass, NSWindow) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 44), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let glass = usesElements.map { TimelineBarGlass(barHeight: 8, usesElements: $0) } ?? TimelineBarGlass(barHeight: 8)
        glass.frame = NSRect(x: 0, y: 0, width: 600, height: 44)
        window.contentView?.addSubview(glass)
        return (glass, window)
    }

    private func bars(_ count: Int, tints: [NSColor] = TimelineBarGlassTests.tints) -> [TimelineBarGlass.Bar] {
        (0..<count).map { TimelineBarGlass.Bar(id: .init(offset: TimeInterval($0), ordinal: 0), tint: tints[$0 % tints.count], minX: CGFloat($0) * 40, width: 36) }
    }

    /// Has the glass made in the window off screen, as the overlay has before it is
    /// ordered in, and checks that it holds as many tints as asked for.
    private func awaitTints(_ count: Int, in glass: TimelineBarGlass) async throws {
        await glass.glassMade()
        if glass.usesElements { #expect(glass.elementTints.count == count) }
    }

    /// The layers SwiftUI makes for a glass container are those that `GlassElementLayers`
    /// copies. When this fails, a system update has changed the glass's private layers:
    /// the app then draws the bars as SwiftUI shapes, at many times the cost, until
    /// `GlassElementLayers` is corrected for the new arrangement.
    @Test func theSystemsGlassLayersAreAsExpected() async throws {
        try #require(GlassElementLayers.classes != nil, "CASDFElementLayer, CASDFLayer or CABackdropLayer is missing, or an element lacks a property")
        let (glass, window) = makeGlass()
        defer { window.close() }
        #expect(glass.usesElements)
        glass.show(bars(9))
        try await awaitTints(3, in: glass)
        try #require(glass.usesElements, "the glass's layers are not arranged as GlassElementLayers expects")
        #expect(glass.elementTints == Self.tints)
        #expect(glass.shownElementTints == Self.tints)
        // A bar is one element in the layer that shapes the glass and one in its tint's layer.
        #expect(glass.elementCounts.shapes == 9)
        #expect(glass.elementCounts.tints == [3, 3, 3])
    }

    /// A tint that is new joins the glass that is there, from a template of its own.
    @Test func aNewTintJoinsTheGlass() async throws {
        let (glass, window) = makeGlass()
        defer { window.close() }
        glass.show(bars(4, tints: Array(Self.tints.suffix(2))))
        try await awaitTints(2, in: glass)
        try #require(glass.usesElements)
        glass.show(bars(6))
        #expect(glass.elementTints.count == 2)
        try await awaitTints(3, in: glass)
        #expect(glass.elementTints == Array(Self.tints.suffix(2)) + [Self.tints[0]])
        #expect(glass.shownElementTints == Self.tints)
        #expect(glass.elementCounts.shapes == 6)
        #expect(glass.elementCounts.tints == [2, 2, 2])
        // A tint that no bar has is not drawn, and is drawn again when a bar has it.
        glass.show(bars(4, tints: Array(Self.tints.suffix(2))))
        #expect(glass.shownElementTints == Array(Self.tints.suffix(2)))
        glass.show(bars(6))
        #expect(glass.shownElementTints == Self.tints)
    }

    /// The tints' layers are drawn in the order the bars first show them, the first lowest,
    /// whatever order the glass got them in, so the same bars give the same picture.
    @Test func theTintsAreDrawnInTheOrderTheBarsShowThem() async throws {
        let (glass, window) = makeGlass()
        defer { window.close() }
        glass.show(bars(6))
        try await awaitTints(3, in: glass)
        try #require(glass.usesElements)
        #expect(glass.shownElementTints == Self.tints)
        glass.show(bars(6, tints: Self.tints.reversed()))
        #expect(glass.shownElementTints == Self.tints.reversed())
    }

    /// A bar whose tint changes to one the glass does not hold yet is not shown in its old
    /// tint while the new tint's glass is made.
    @Test func aBarThatChangesToANewTintLeavesItsOldTint() async throws {
        let (glass, window) = makeGlass()
        defer { window.close() }
        glass.show(bars(4, tints: Array(Self.tints.suffix(2))))
        try await awaitTints(2, in: glass)
        try #require(glass.usesElements)
        var changed = glass.bars
        changed[0].tint = Self.tints[0]
        glass.show(changed)
        #expect(glass.elementCounts.shapes == 3)
        #expect(glass.elementCounts.tints == [1, 2])
        try await awaitTints(3, in: glass)
        #expect(glass.elementCounts.shapes == 4)
        #expect(glass.elementCounts.tints == [1, 2, 1])
    }

    /// After a change of appearance the glass shown stays until the glass made for the new
    /// appearance holds every tint of the bars, even when a tint comes while it is made.
    @Test func theGlassOfAnotherAppearanceComesWithEveryTint() async throws {
        let (glass, window) = makeGlass()
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        let both = Array(Self.tints.prefix(2))
        glass.show(bars(4, tints: both))
        try await awaitTints(2, in: glass)
        try #require(glass.usesElements)
        glass.show(bars(2, tints: [Self.tints[0]]))
        window.appearance = NSAppearance(named: .darkAqua)
        // The glass of the new appearance is made for the first tint alone, and the second
        // comes back before it is taken.
        glass.show(bars(4, tints: both))
        try #require(glass.takeTemplate())
        // The old glass holds both tints and stays until the new one does.
        #expect(glass.elementCounts.tints == [2, 2])
        try await awaitTints(2, in: glass)
        #expect(glass.elementCounts.shapes == 4)
        #expect(glass.elementCounts.tints == [2, 2])
    }

    /// Without the system's layers the bars are one SwiftUI glass shape for each tint.
    @Test func withoutTheSystemsLayersTheBarsAreSwiftUIShapes() async throws {
        let (glass, window) = makeGlass(usesElements: false)
        defer { window.close() }
        #expect(!glass.usesElements)
        glass.show(bars(9))
        let shapes = try #require(glass.shapes)
        #expect(shapes.shapes.map(\.tint) == Self.tints)
        #expect(shapes.shapes.map(\.bars.count) == [3, 3, 3])
        #expect(shapes.shapes[1].bars[0] == CGRect(x: 40, y: 18, width: 36, height: 8))
        glass.extendLastBar(to: 51)
        #expect(shapes.shapes[2].bars.last == CGRect(x: 320, y: 18, width: 51, height: 8))
        #expect(shapes.shapes[2].bars.first?.width == 36)
        // SwiftUI draws them: its view holds the system's glass.
        func holdsBackdrop(_ layer: CALayer) -> Bool {
            NSStringFromClass(type(of: layer)) == "CABackdropLayer" || (layer.sublayers ?? []).contains(where: holdsBackdrop)
        }
        while !(glass.layer.map(holdsBackdrop) ?? false) {
            window.contentView?.layoutSubtreeIfNeeded()
            window.contentView?.displayIfNeeded()
            CATransaction.flush()
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
