import Foundation
import OSLog

/// The app of a process, as the system's list of running apps tells it: the bundle
/// identifier and the name that `NSRunningApplication` gives. The accessibility process
/// names the app of an element with it, at the reading of the element, so the answer
/// arrives complete and the app that asked looks nothing up.
///
/// AppKit is no part of this process, so the list is asked through the functions of
/// Launch Services that `NSRunningApplication` itself uses (`_LSASNCreateWithPid`,
/// `_LSCopyApplicationInformationItem`), which no SDK declares; they are looked up by
/// name. Asking does not put this process on the list. Without them the app of a process
/// is not known, and the log says once which function is missing: nothing else names
/// the same app for every process, and a wrong app is worse than none.
enum ProcessApplication {
    private typealias Create = @convention(c) (CFAllocator?, pid_t) -> Unmanaged<CFTypeRef>?
    private typealias Item = @convention(c) (Int32, CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?

    /// The session of the user that is logged in (`kLSDefaultSessionID`).
    private static let session: Int32 = -2
    /// The key of the name (`_kLSDisplayNameKey`).
    private static let nameKey = "LSDisplayName"

    private static let functions: (create: Create, item: Item)? = {
        let services = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_NOW)
        guard let create = dlsym(services, "_LSASNCreateWithPid"), let item = dlsym(services, "_LSCopyApplicationInformationItem") else {
            Logger(subsystem: "Accessibility", category: "ProcessApplication").fault(
                "_LSASNCreateWithPid or _LSCopyApplicationInformationItem is missing: the app of a process is not known"
            )
            return nil
        }
        return (unsafeBitCast(create, to: Create.self), unsafeBitCast(item, to: Item.self))
    }()

    /// The app of the process `process`.
    static func of(_ process: pid_t) -> AccessibilityApplication {
        guard let functions else { return .unknown }
        guard let application = functions.create(nil, process)?.takeRetainedValue() else { return .noApp }
        func item(_ key: CFString) -> String? { functions.item(session, application, key)?.takeRetainedValue() as? String }
        let (bundleID, name) = (item(kCFBundleIdentifierKey), item(nameKey as CFString))
        return bundleID == nil && name == nil ? .noApp : .app(bundleID: bundleID, name: name)
    }
}
