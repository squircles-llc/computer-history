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
    /// The size of the display in points when it is made, and the largest it takes; it has
    /// two pixels to the point.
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
              NSClassFromString("CGVirtualDisplaySettings") != nil, NSClassFromString("CGVirtualDisplayMode") != nil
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
        let allocate = NSSelectorFromString("alloc")
        let makeDisplay = NSSelectorFromString("initWithDescriptor:")
        guard displayClass.instancesRespond(to: makeDisplay) else {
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
        guard let display = made, Self.apply(size, to: display) else {
            logger.fault("CGVirtualDisplay could not make a display for the stage")
            return nil
        }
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

    /// Gives the display another size in points, as a change of resolution in System
    /// Settings or by a remote desktop does; returns whether the system took it.
    func resize(to size: CGSize) -> Bool {
        size.width >= 1 && size.height >= 1 && size.width <= Self.size.width && size.height <= Self.size.height && Self.apply(size, to: display)
    }

    /// Makes `size`, in points, the display's one mode.
    private static func apply(_ size: CGSize, to display: NSObject) -> Bool {
        typealias MakeMode = @convention(c) (AnyObject, Selector, UInt, UInt, Double) -> Unmanaged<NSObject>?
        let makeMode = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type, modeClass.instancesRespond(to: makeMode),
              let emptyMode = (modeClass as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
              let mode = unsafeBitCast(emptyMode.method(for: makeMode), to: MakeMode.self)(emptyMode, makeMode, UInt(size.width), UInt(size.height), 60)?.takeUnretainedValue()
        else { return false }
        let settings = settingsClass.init()
        settings.setValue(UInt32(1), forKey: "hiDPI")
        settings.setValue([mode], forKey: "modes")
        return display.perform(NSSelectorFromString("applySettings:"), with: settings) != nil
    }

    /// The display as AppKit knows it, once AppKit has heard of it.
    var screen: NSScreen? { NSScreen.screens.first { $0.displayID == id } }
}
#endif
