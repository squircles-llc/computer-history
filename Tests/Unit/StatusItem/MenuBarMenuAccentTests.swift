import AppKit
import Testing
@testable import App

/// The parts of AppKit that `MenuBarMenuAccent` changes. They are not in the SDK's headers,
/// so a test that fails here says that AppKit has changed and the menu bar menu is blue again.
@MainActor struct MenuBarMenuAccentTests {
    private let uses = NSSelectorFromString("usesMenuBarMaterial")
    private let setUses = NSSelectorFromString("setUsesMenuBarMaterial:")

    private func implementation(of menu: NSMenu) throws -> NSObject {
        try #require(menu.perform(NSSelectorFromString("_menuImpl"))?.takeUnretainedValue() as? NSObject)
    }

    private func usesMenuBarMaterial(_ implementation: NSObject) throws -> Bool {
        try #require(implementation.value(forKey: "usesMenuBarMaterial") as? Bool)
    }

    @Test func aMenuToldThatItIsFromTheMenuBarAnswersThatItIsNot() throws {
        let menu = NSMenu()
        let implementation = try implementation(of: menu)
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        // The method is looked up at each call: the object's class changes below.
        func tell(_ value: Bool) {
            guard let method = class_getInstanceMethod(type(of: implementation), setUses) else { return }
            unsafeBitCast(method_getImplementation(method), to: Setter.self)(implementation, setUses, value)
        }
        // What AppKit does without the change, so that the test is of something real.
        tell(true)
        #expect(try usesMenuBarMaterial(implementation))
        tell(false)

        MenuBarMenuAccent.keep(in: menu)
        tell(true)
        let stillUses = try usesMenuBarMaterial(implementation)
        #expect(!stillUses)
        // A second call changes nothing, and another menu is not changed.
        let kept: AnyClass = type(of: implementation)
        MenuBarMenuAccent.keep(in: menu)
        #expect(type(of: implementation) == kept)
        let other = try self.implementation(of: NSMenu())
        try #require(class_getInstanceMethod(type(of: other), setUses) != nil)
        #expect(type(of: other) != kept)
    }

    @Test func theSelectionOfAMenuFromTheMenuBarTakesTheMaterialOfAnyOtherMenu() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.borderless], backing: .buffered, defer: true)
        let fromMenuBar = NSVisualEffectView(), other = NSVisualEffectView()
        fromMenuBar.material = try #require(NSVisualEffectView.Material(rawValue: 35))
        other.material = .sidebar
        let content = NSView()
        content.addSubview(fromMenuBar)
        fromMenuBar.addSubview(other)
        window.contentView = content
        MenuBarMenuAccent.keepSelection(in: window)
        #expect(fromMenuBar.material.rawValue == 36)
        #expect(other.material == .sidebar)
    }
}
