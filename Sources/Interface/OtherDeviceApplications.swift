import AppKit
import OSLog

/// The apps of the user's other devices as macOS registers them on this Mac: for each app on
/// the iPhone used with iPhone Mirroring, LaunchServices keeps a placeholder bundle with the
/// app's name and icon, which iPhone Mirroring and Spotlight show. `NSWorkspace` does not
/// return these placeholders; LaunchServices' `LSApplicationRecord` does, through its private
/// initializer for remote placeholders.
nonisolated enum OtherDeviceApplications {
    private static let logger = Logger(subsystem: "Interface", category: "OtherDeviceApplications")
    private static let initializer = NSSelectorFromString("initWithRemotePlaceholderBundleIdentifier:error:")

    private static let recordClass: NSObject.Type? = {
        guard let type = NSClassFromString("LSApplicationRecord") as? NSObject.Type, type.instancesRespond(to: initializer) else {
            logger.fault("LaunchServices has no -[LSApplicationRecord initWithRemotePlaceholderBundleIdentifier:error:]; apps of other devices are not read from this Mac")
            return nil
        }
        return type
    }()

    /// The app with this bundle identifier, in any letter case, as the system registers it
    /// for one of the user's other devices; `nil` when it registers none.
    static func application(bundleID: String) -> (name: String, url: URL)? {
        guard let recordClass else { return nil }
        typealias Initializer = @convention(c) (Unmanaged<AnyObject>, Selector, NSString, UnsafeMutablePointer<NSError?>?) -> Unmanaged<NSObject>?
        // `alloc` hands over an object that the initializer takes and hands back, owned by the caller.
        guard let implementation = class_getMethodImplementation(recordClass, initializer),
              let memory = (recordClass as AnyObject).perform(NSSelectorFromString("alloc")),
              let record = unsafeBitCast(implementation, to: Initializer.self)(memory, initializer, bundleID as NSString, nil)?.takeRetainedValue(),
              let url = record.value(forKey: "URL") as? URL else { return nil }
        let name = record.value(forKey: "localizedName") as? String ?? url.deletingPathExtension().lastPathComponent
        return (name, url)
    }
}
