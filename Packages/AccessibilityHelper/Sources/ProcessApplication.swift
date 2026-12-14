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
/// name. Asking does not put this process on the list. Without them the app is read from
/// the bundle that holds the process's executable, and the log says which function is
/// missing. That names no process whose executable is outside a bundle's `Contents/MacOS`,
/// and for a few processes another identifier than the list has.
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
                "_LSASNCreateWithPid or _LSCopyApplicationInformationItem is missing: the app of a process is read from its bundle"
            )
            return nil
        }
        return (unsafeBitCast(create, to: Create.self), unsafeBitCast(item, to: Item.self))
    }()

    /// The app of the process `process`; nothing when the process is no running app.
    static func of(_ process: pid_t) -> (bundleID: String?, name: String?) {
        guard let functions else { return executable(of: process).map(inBundle(ofExecutable:)) ?? (nil, nil) }
        guard let application = functions.create(nil, process)?.takeRetainedValue() else { return (nil, nil) }
        func item(_ key: CFString) -> String? { functions.item(session, application, key)?.takeRetainedValue() as? String }
        return (item(kCFBundleIdentifierKey), item(nameKey as CFString))
    }

    /// The path of the executable of a process that runs.
    static func executable(of process: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = Int(proc_pidpath(process, &path, UInt32(path.count)))
        return length > 0 ? String(decoding: path[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self) : nil
    }

    /// The app of the bundle whose `Contents/MacOS` folder holds the executable at `path`.
    static func inBundle(ofExecutable path: String) -> (bundleID: String?, name: String?) {
        let folder = URL(filePath: path).deletingLastPathComponent()
        let contents = folder.deletingLastPathComponent()
        guard folder.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents" else { return (nil, nil) }
        guard let bundle = Bundle(url: contents.deletingLastPathComponent()), let bundleID = bundle.bundleIdentifier else { return (nil, nil) }
        let name = bundle.localizedInfoDictionary?[kCFBundleNameKey as String] ?? bundle.infoDictionary?[kCFBundleNameKey as String]
        return (bundleID, name as? String)
    }
}
