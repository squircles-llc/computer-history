import AppKit

extension NSScreen {
    /// The Core Graphics identifier of the display this screen is.
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
