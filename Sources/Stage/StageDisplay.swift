#if DEBUG
import AppKit
import OSLog

/// A display that no one looks at, for the stage: the window server draws the app's windows
/// on it as on any display, glass and shadows included, and the user's own displays show
/// nothing of it. It is there as long as this object is.
///
/// CoreGraphics makes such a display through `CGVirtualDisplay`, which is not in the SDK; its
/// classes are looked up by name, and without them there is no stage.
final class StageDisplay {
    /// The size of the display in points; it has two pixels to the point.
    static let size = CGSize(width: 1440, height: 900)
    /// How many stages may be shown at once, each by its own Debug build.
    private static let mostStages = 8

    let id: CGDirectDisplayID
    /// Keeps the display in being.
    private let display: NSObject

    init?() {
        let logger = Logger(subsystem: "Stage", category: "StageDisplay")
        guard let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type
        else {
            logger.fault("CGVirtualDisplay is missing: there is no display for the stage")
            return nil
        }
        let size = Self.size
        let descriptor = descriptorClass.init()
        descriptor.setValue(DispatchQueue.main, forKey: "queue")
        descriptor.setValue("Stage", forKey: "name")
        descriptor.setValue(UInt32(size.width * 2), forKey: "maxPixelsWide")
        descriptor.setValue(UInt32(size.height * 2), forKey: "maxPixelsHigh")
        // 109 points to the inch, as a display of this size at this resolution would have.
        descriptor.setValue(NSValue(size: CGSize(width: size.width * 25.4 / 109, height: size.height * 25.4 / 109)), forKey: "sizeInMillimeters")
        descriptor.setValue(UInt32(0x5374), forKey: "productID")
        descriptor.setValue(UInt32(0x5374), forKey: "vendorID")

        typealias MakeDisplay = @convention(c) (AnyObject, Selector, AnyObject) -> Unmanaged<NSObject>?
        typealias MakeMode = @convention(c) (AnyObject, Selector, UInt, UInt, Double) -> Unmanaged<NSObject>?
        let allocate = NSSelectorFromString("alloc")
        let makeDisplay = NSSelectorFromString("initWithDescriptor:")
        let makeMode = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard displayClass.instancesRespond(to: makeDisplay), modeClass.instancesRespond(to: makeMode) else {
            logger.fault("CGVirtualDisplay could not make a display for the stage")
            return nil
        }
        // CoreGraphics makes no second display with the vendor, product and serial number of
        // one that exists, so a stage that another Debug build already holds takes the next
        // number. The numbers stay few: the system remembers each display's arrangement by them.
        var made: NSObject?
        for serial in 1...Self.mostStages where made == nil {
            descriptor.setValue(UInt32(serial), forKey: "serialNum")
            guard let empty = (displayClass as AnyObject).perform(allocate)?.takeUnretainedValue() else { break }
            made = unsafeBitCast(empty.method(for: makeDisplay), to: MakeDisplay.self)(empty, makeDisplay, descriptor)?.takeUnretainedValue()
        }
        guard let display = made,
              let emptyMode = (modeClass as AnyObject).perform(allocate)?.takeUnretainedValue(),
              let mode = unsafeBitCast(emptyMode.method(for: makeMode), to: MakeMode.self)(emptyMode, makeMode, UInt(size.width), UInt(size.height), 60)?.takeUnretainedValue()
        else {
            logger.fault("CGVirtualDisplay could not make a display for the stage")
            return nil
        }
        let settings = settingsClass.init()
        settings.setValue(UInt32(1), forKey: "hiDPI")
        settings.setValue([mode], forKey: "modes")
        _ = display.perform(NSSelectorFromString("applySettings:"), with: settings)
        guard let id = display.value(forKey: "displayID") as? UInt32, id != 0 else {
            logger.fault("The stage's display has no identifier")
            return nil
        }
        self.display = display
        self.id = id

        // The system puts a new display beside the main one, where the pointer crosses into
        // it. Corner to corner, the pointer has one pixel to cross at.
        let main = CGDisplayBounds(CGMainDisplayID())
        var configuration: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&configuration)
        CGConfigureDisplayOrigin(configuration, id, Int32(main.maxX), Int32(main.maxY))
        CGCompleteDisplayConfiguration(configuration, .forAppOnly)
    }

    /// The display as AppKit knows it, once AppKit has heard of it.
    var screen: NSScreen? { NSScreen.screens.first { $0.displayID == id } }
}
#endif
