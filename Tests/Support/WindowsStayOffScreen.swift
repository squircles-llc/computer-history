import AppKit
import ObjectiveC
import Testing

/// Unit tests never show anything on screen: the Mac they run on is in use. What needs the
/// screen (an animation the display drives, a popover, the menu bar) is a UI test.
///
/// Made by XCTest when it loads the test bundle, as the bundle's principal class, this
/// replaces each of AppKit's ways of putting a window, a popover, a status item or an alert
/// on screen with one that does nothing and records an issue against the test that asked.
@objc(WindowsStayOffScreen) final class WindowsStayOffScreen: NSObject {
    override init() {
        super.init()
        Self.install()
        TemporaryFolder.prepare()
    }

    /// Whether a refusal is recorded as an issue; off only while a test checks the refusal.
    nonisolated(unsafe) static var recordsIssues = true
    /// What was refused, for the test of the refusal.
    nonisolated(unsafe) static var refused: [String] = []

    private static let installed: Void = {
        swap(NSWindow.self, #selector(NSWindow.orderFront(_:)), #selector(NSWindow.offScreen_orderFront(_:)))
        swap(NSWindow.self, #selector(NSWindow.orderBack(_:)), #selector(NSWindow.offScreen_orderBack(_:)))
        swap(NSWindow.self, #selector(NSWindow.orderFrontRegardless), #selector(NSWindow.offScreen_orderFrontRegardless))
        swap(NSWindow.self, #selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.offScreen_makeKeyAndOrderFront(_:)))
        swap(NSWindow.self, #selector(NSWindow.order(_:relativeTo:)), #selector(NSWindow.offScreen_order(_:relativeTo:)))
        swap(NSWindow.self, #selector(NSWindow.setIsVisible(_:)), #selector(NSWindow.offScreen_setIsVisible(_:)))
        swap(NSPopover.self, #selector(NSPopover.show(relativeTo:of:preferredEdge:)), #selector(NSPopover.offScreen_show(relativeTo:of:preferredEdge:)))
        swap(NSStatusBar.self, #selector(NSStatusBar.statusItem(withLength:)), #selector(NSStatusBar.offScreen_statusItem(withLength:)))
        swap(NSAlert.self, #selector(NSAlert.runModal), #selector(NSAlert.offScreen_runModal))
        swap(NSAlert.self, #selector(NSAlert.beginSheetModal(for:completionHandler:)), #selector(NSAlert.offScreen_beginSheetModal(for:completionHandler:)))
    }()

    static func install() { _ = installed }

    private static func swap(_ type: AnyClass, _ original: Selector, _ replacement: Selector) {
        guard let a = class_getInstanceMethod(type, original), let b = class_getInstanceMethod(type, replacement) else {
            fatalError("AppKit has no \(original) on \(type)")
        }
        method_exchangeImplementations(a, b)
    }

    static func refuse(_ what: String) {
        refused.append(what)
        if recordsIssues { Issue.record("A unit test put something on screen: \(what). What needs the screen is a UI test.") }
    }
}

extension NSWindow {
    @objc func offScreen_orderFront(_ sender: Any?) { WindowsStayOffScreen.refuse("orderFront(_:) on \(type(of: self))") }
    @objc func offScreen_orderBack(_ sender: Any?) { WindowsStayOffScreen.refuse("orderBack(_:) on \(type(of: self))") }
    @objc func offScreen_orderFrontRegardless() { WindowsStayOffScreen.refuse("orderFrontRegardless() on \(type(of: self))") }
    @objc func offScreen_makeKeyAndOrderFront(_ sender: Any?) { WindowsStayOffScreen.refuse("makeKeyAndOrderFront(_:) on \(type(of: self))") }
    /// Ordering out stays as it is.
    @objc func offScreen_order(_ place: NSWindow.OrderingMode, relativeTo otherWindow: Int) {
        guard place == .out else { return WindowsStayOffScreen.refuse("order(_:relativeTo:) on \(type(of: self))") }
        offScreen_order(place, relativeTo: otherWindow)
    }
    @objc func offScreen_setIsVisible(_ isVisible: Bool) {
        guard !isVisible else { return WindowsStayOffScreen.refuse("setIsVisible(true) on \(type(of: self))") }
        offScreen_setIsVisible(isVisible)
    }
}

extension NSPopover {
    @objc func offScreen_show(relativeTo rect: NSRect, of view: NSView, preferredEdge: NSRectEdge) {
        WindowsStayOffScreen.refuse("NSPopover.show(relativeTo:of:preferredEdge:)")
    }
}

extension NSStatusBar {
    /// The item is made, as tests may need one, but it is kept out of the menu bar.
    @objc func offScreen_statusItem(withLength length: CGFloat) -> NSStatusItem {
        WindowsStayOffScreen.refuse("NSStatusBar.statusItem(withLength:)")
        let item = offScreen_statusItem(withLength: length)
        removeStatusItem(item)
        return item
    }
}

extension NSAlert {
    @objc func offScreen_runModal() -> NSApplication.ModalResponse {
        WindowsStayOffScreen.refuse("NSAlert.runModal()")
        return .abort
    }
    @objc func offScreen_beginSheetModal(for window: NSWindow, completionHandler: ((NSApplication.ModalResponse) -> Void)?) {
        WindowsStayOffScreen.refuse("NSAlert.beginSheetModal(for:completionHandler:)")
    }
}

/// The refusal itself: each way of putting something on screen is refused and recorded.
@MainActor struct WindowsStayOffScreenTests {
    @Test func everyWayOntoTheScreenIsRefused() throws {
        WindowsStayOffScreen.recordsIssues = false
        defer { WindowsStayOffScreen.recordsIssues = true }
        let before = WindowsStayOffScreen.refused.count
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        window.orderBack(nil)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        window.order(.above, relativeTo: 0)
        window.setIsVisible(true)
        let popover = NSPopover()
        popover.contentViewController = NSViewController()
        popover.contentViewController?.view = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        popover.show(relativeTo: .zero, of: try #require(window.contentView), preferredEdge: .minY)
        #expect(!window.isVisible)
        #expect(!popover.isShown)
        #expect(WindowsStayOffScreen.refused.count - before == 7)
        window.orderOut(nil)
        window.close()
    }
}
