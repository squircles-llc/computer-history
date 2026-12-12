import AppKit

extension NSTextAlignment {
    /// The alignment to the trailing edge in the app's layout direction: right in a language
    /// written from left to right, left in one written from right to left. AppKit's `.right`
    /// is the right edge in every language.
    @MainActor static var trailing: NSTextAlignment {
        NSApp.userInterfaceLayoutDirection == .rightToLeft ? .left : .right
    }
}
