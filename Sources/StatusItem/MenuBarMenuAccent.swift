import AppKit
import OSLog

/// Gives a menu opened from the menu bar the app's accent colour.
///
/// While the Mac's accent colour is Multicolor, AppKit draws the highlighted item of every
/// menu that opens from the menu bar in blue, not in the app's own accent. A menu opened
/// anywhere else has the app's accent. Two things differ in a menu from the menu bar:
///
/// - Its implementation (`NSCocoaMenuImpl`) is told that it uses the menu bar's material.
///   The appearance in which the text on the highlighted item is chosen comes from that
///   answer: white, for blue. `keep(in:)` gives the menu's implementation a subclass of its
///   own class, made here, that always answers no; only that one object changes.
/// - The view that fills the highlighted item has a material of its own, which is blue.
///   `keepSelection(in:)` gives it the material that the same view has in any other menu.
///
/// Both are needed: the first alone leaves dark text on blue, the second alone white text on
/// the app's accent. None of this is in the SDK's headers. Each part is asked for before it
/// is used, and the menu keeps the system's blue where one is missing.
@MainActor
enum MenuBarMenuAccent {
    private static let implementation = NSSelectorFromString("_menuImpl")
    private static let usesMenuBarMaterial = NSSelectorFromString("usesMenuBarMaterial")
    private static let setUsesMenuBarMaterial = NSSelectorFromString("setUsesMenuBarMaterial:")
    private static let suffix = "_AppAccent"
    private static let log = Logger(subsystem: "StatusItem", category: "MenuBarMenuAccent")
    private typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void

    /// Has a menu keep the app's accent colour when the menu bar opens it. A menu makes its
    /// implementation when it first needs one, so call this each time the menu is about to
    /// open; it does nothing once the implementation is of the subclass.
    static func keep(in menu: NSMenu) {
        guard menu.responds(to: implementation), let impl = menu.perform(implementation)?.takeUnretainedValue() else { return }
        let original: AnyClass = type(of: impl)
        let name = NSStringFromClass(original)
        guard !name.hasSuffix(suffix) else { return }
        guard let subclass = subclass(of: original, named: name + suffix) else {
            log.error("AppKit's menu has changed; a menu from the menu bar keeps the system's accent colour")
            return
        }
        object_setClass(impl, subclass)
    }

    /// The subclass of a menu implementation's class in which `setUsesMenuBarMaterial:` always
    /// sets false and `usesMenuBarMaterial` answers false.
    private static func subclass(of original: AnyClass, named name: String) -> AnyClass? {
        if let made = NSClassFromString(name) { return made }
        guard let method = class_getInstanceMethod(original, setUsesMenuBarMaterial),
              let subclass = objc_allocateClassPair(original, name, 0) else { return nil }
        let set = unsafeBitCast(method_getImplementation(method), to: Setter.self)
        let selector = setUsesMenuBarMaterial
        let never: @convention(block) (AnyObject, Bool) -> Void = { object, _ in set(object, selector, false) }
        class_addMethod(subclass, selector, imp_implementationWithBlock(never), method_getTypeEncoding(method))
        if let getter = class_getInstanceMethod(original, usesMenuBarMaterial) {
            let no: @convention(block) (AnyObject) -> Bool = { _ in false }
            class_addMethod(subclass, usesMenuBarMaterial, imp_implementationWithBlock(no), method_getTypeEncoding(getter))
        }
        objc_registerClassPair(subclass)
        return subclass
    }

    /// The material of the selection in a menu the menu bar opened, which is filled with blue
    /// while the Mac's accent colour is Multicolor, and in any other menu, which is filled
    /// with the accent colour. Neither is among the SDK's materials.
    private static let menuBarSelection = 35, selection = 36

    /// Gives the selection of an open menu the material that takes the accent colour. The
    /// selection is one view of AppKit's behind the menu's rows; call this once the menu has
    /// its window.
    static func keepSelection(in window: NSWindow) {
        var views = window.contentView?.superview.map { [$0] } ?? []
        while let view = views.popLast() {
            if let effect = view as? NSVisualEffectView, effect.material.rawValue == menuBarSelection, let material = NSVisualEffectView.Material(rawValue: selection) {
                effect.material = material
            }
            views.append(contentsOf: view.subviews)
        }
    }
}
