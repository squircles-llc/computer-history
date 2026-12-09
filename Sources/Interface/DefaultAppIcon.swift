import AppKit
import OSLog

/// An app's icon in its default look: light, in full color, whatever icon style and
/// appearance the user chose.
///
/// The icon the system shows follows the user's choice in Appearance settings: tinted, it
/// is one color for every app; clear, it has none; dark, it is a dark variant. What stands
/// for an app in the library must not change with those choices, so it is taken from the
/// default look, which IconServices renders when asked for appearance 0 (light) and
/// appearance variant 0 (default).
nonisolated enum DefaultAppIcon {
    private static let log = Logger(subsystem: "llc.squircles.computer-history", category: "DefaultAppIcon")

    private static let classes: (icon: NSObject.Type, descriptor: NSObject.Type)? = {
        guard dlopen("/System/Library/PrivateFrameworks/IconServices.framework/IconServices", RTLD_NOW) != nil,
              let icon = NSClassFromString("ISBundleIcon") as? NSObject.Type,
              let descriptor = NSClassFromString("ISImageDescriptor") as? NSObject.Type,
              icon.instancesRespond(to: initWithBundleURL),
              icon.instancesRespond(to: prepare), icon.instancesRespond(to: cgImage),
              descriptor.instancesRespond(to: initWithSize) else {
            log.error("IconServices has no ISBundleIcon or ISImageDescriptor as expected; icons are taken as the system shows them")
            return nil
        }
        return (icon, descriptor)
    }()

    private static let initWithBundleURL = NSSelectorFromString("initWithBundleURL:")
    private static let initWithSize = NSSelectorFromString("initWithSize:scale:")
    private static let prepare = NSSelectorFromString("prepareImagesForImageDescriptors:")
    private static let cgImage = NSSelectorFromString("CGImageForImageDescriptor:")

    /// The default look of the icon of the app at `url`, `side` pixels square; `nil` when
    /// IconServices cannot give it.
    static func image(ofApplicationAt url: URL, side: Int) -> CGImage? {
        guard let classes else { return nil }
        // Each object is made as Objective-C makes it: `alloc` hands over an object that
        // `init…` takes and hands back, both owned by the caller.
        typealias InitURL = @convention(c) (Unmanaged<AnyObject>, Selector, NSURL) -> Unmanaged<NSObject>?
        typealias InitSize = @convention(c) (Unmanaged<AnyObject>, Selector, CGSize, CGFloat) -> Unmanaged<NSObject>?
        typealias Image = @convention(c) (NSObject, Selector, NSObject) -> Unmanaged<CGImage>?
        let alloc = NSSelectorFromString("alloc")
        guard let iconInit = class_getMethodImplementation(classes.icon, initWithBundleURL),
              let descriptorInit = class_getMethodImplementation(classes.descriptor, initWithSize),
              let imageFor = class_getMethodImplementation(classes.icon, cgImage),
              let iconMemory = (classes.icon as AnyObject).perform(alloc),
              let icon = unsafeBitCast(iconInit, to: InitURL.self)(iconMemory, initWithBundleURL, url as NSURL)?.takeRetainedValue(),
              let descriptorMemory = (classes.descriptor as AnyObject).perform(alloc),
              let descriptor = unsafeBitCast(descriptorInit, to: InitSize.self)(
                  descriptorMemory, initWithSize, CGSize(width: side, height: side), 1
              )?.takeRetainedValue() else { return nil }
        descriptor.setValue(0, forKey: "appearance")
        descriptor.setValue(0, forKey: "appearanceVariant")
        // The image is made on request; until then the icon gives an empty one.
        _ = icon.perform(prepare, with: [descriptor])
        guard let image = unsafeBitCast(imageFor, to: Image.self)(icon, cgImage, descriptor)?.takeUnretainedValue() else { return nil }
        // IconServices hands back the nearest size the icon has, which can be larger.
        guard image.width != side || image.height != side else { return image }
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return context.makeImage()
    }
}
