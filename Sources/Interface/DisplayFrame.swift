import AppKit

/// A display as a window is put on it: which display it is, and where it stands among the
/// displays now. Its frame changes with the display's resolution and arrangement.
struct DisplayFrame: Equatable {
    /// The Core Graphics identifier of the display.
    var id: CGDirectDisplayID?
    /// The display's frame among the displays, in points.
    var frame: NSRect

    init(id: CGDirectDisplayID?, frame: NSRect) {
        self.id = id
        self.frame = frame
    }

    init(_ screen: NSScreen) {
        self.init(id: screen.displayID, frame: screen.frame)
    }
}
