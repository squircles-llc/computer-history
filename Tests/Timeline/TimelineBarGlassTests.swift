import AppKit
import SwiftUI
import Testing
@testable import App

/// The timeline's glass bars: as elements of the system's glass layers, and as SwiftUI
/// shapes when those layers are not as expected.
@MainActor @Suite(.timeLimit(.minutes(1))) struct TimelineBarGlassTests {
    /// In the order of their layers, the lowest first.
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
        (0..<count).map { TimelineBarGlass.Bar(id: TimeInterval($0), tint: tints[$0 % tints.count], minX: CGFloat($0) * 40, width: 36) }
    }

    /// Has SwiftUI make a template's layers, as a refresh of the display does on screen,
    /// until the glass holds as many tints as asked for.
    private func awaitTints(_ count: Int, in glass: TimelineBarGlass, _ window: NSWindow) async throws {
        while glass.usesElements, glass.elementTints.count < count {
            window.contentView?.layoutSubtreeIfNeeded()
            window.contentView?.displayIfNeeded()
            CATransaction.flush()
            glass.takeTemplate()
            try await Task.sleep(for: .milliseconds(5))
        }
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
        try await awaitTints(3, in: glass, window)
        try #require(glass.usesElements, "the glass's layers are not arranged as GlassElementLayers expects")
        #expect(glass.elementTints == Self.tints)
        // A bar is one element in the layer that shapes the glass and one in its tint's layer.
        #expect(glass.elementCounts.shapes == 9)
        #expect(glass.elementCounts.tints == [3, 3, 3])
    }

    /// A tint that is new joins the glass that is there, from a template of its own.
    @Test func aNewTintJoinsTheGlass() async throws {
        let (glass, window) = makeGlass()
        defer { window.close() }
        glass.show(bars(4, tints: Array(Self.tints.suffix(2))))
        try await awaitTints(2, in: glass, window)
        try #require(glass.usesElements)
        glass.show(bars(6))
        #expect(glass.elementTints.count == 2)
        try await awaitTints(3, in: glass, window)
        // The tint that came last is the lowest: the order follows from the colors alone.
        #expect(glass.elementTints == Self.tints)
        #expect(glass.elementCounts.shapes == 6)
        #expect(glass.elementCounts.tints == [2, 2, 2])
        // A tint that no bar has is not drawn, and is drawn again when a bar has it.
        glass.show(bars(4, tints: Array(Self.tints.suffix(2))))
        #expect(glass.shownElementTints == Array(Self.tints.suffix(2)))
        glass.show(bars(6))
        #expect(glass.shownElementTints == Self.tints)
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
