import AppKit
import Synchronization
import OSLog

/// The app a process works for: the process macOS holds responsible for it, when that
/// process is an app. A helper that plays or listens for an app is not the app: every app
/// that shows web pages through WebKit plays its sound from a process of WebKit's own
/// (`com.apple.WebKit.GPU`), and Chromium browsers and Electron apps from a helper app
/// inside their bundle. macOS gives each such process the app that launched it as the
/// responsible process, the one its permissions are asked for, and that is the app here.
///
/// The responsible process is read through `responsibility_get_pid_responsible_for_pid`,
/// which no SDK declares; it is looked up by name. Without it, each process is taken as
/// responsible for itself, so a helper's sound is not the app's, and the log says which
/// function is missing.
nonisolated enum ResponsibleApp {
    /// The app a process works for.
    struct App: Equatable, Sendable {
        /// The responsible process.
        var processID: pid_t
        /// Its bundle identifier, when the responsible process is an app.
        var bundleID: String?
    }

    /// Posted on the main thread when it became known which app a process is that had not said so
    /// in time, and was taken for no app until then.
    static let didIdentifyNotification = Notification.Name("ResponsibleAppDidIdentify")

    private typealias Responsible = @convention(c) (pid_t) -> pid_t

    private static let responsible: Responsible? = {
        guard let function = dlsym(dlopen(nil, RTLD_NOW), "responsibility_get_pid_responsible_for_pid") else {
            Logger(subsystem: "Sound", category: "ResponsibleApp").fault(
                "responsibility_get_pid_responsible_for_pid is missing: a helper's sound is not taken as its app's"
            )
            return nil
        }
        return unsafeBitCast(function, to: Responsible.self)
    }()

    /// The app the process `processID` works for.
    static func of(_ processID: pid_t) -> App {
        let responsibleID = responsible.map { $0(processID) }.flatMap { $0 > 0 ? $0 : nil } ?? processID
        // Launch Services knows a running app's identifier without reading its bundle, which
        // can wait without end on a volume that does not answer.
        let bundleID = NSRunningApplication(processIdentifier: responsibleID)?.bundleIdentifier
            ?? ProcessInfo.executablePath(of: responsibleID).flatMap { appBundleID(ofExecutable: $0) }
        return App(processID: responsibleID, bundleID: bundleID)
    }

    /// The identifiers read from bundles, by the bundle's path: a bundle that answered once,
    /// even late, is not read again.
    private static let identifiers = Mutex<[String: String]>([:])

    /// The bundle identifier of the app whose main executable is at `path`: a file in the
    /// `Contents/MacOS` folder of a bundle whose name ends in `.app`. A program outside such
    /// a bundle (a daemon, a command-line tool, an XPC service) is no app.
    /// - Parameter read: Reads a bundle's identifier; it can wait without end.
    static func appBundleID(
        ofExecutable path: String, read: @escaping @Sendable (URL) -> String? = { Bundle(url: $0)?.bundleIdentifier }
    ) -> String? {
        let executable = URL(filePath: path)
        let macOS = executable.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let bundle = contents.deletingLastPathComponent()
        guard macOS.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents", bundle.pathExtension == "app" else { return nil }
        let path = bundle.path
        if let known = identifiers.withLock({ $0[path] }) { return known }
        let late: @Sendable (String?) -> Void = { identifier in
            guard let identifier, identifiers.withLock({ $0.updateValue(identifier, forKey: path) }) == nil else { return }
            DispatchQueue.main.async { NotificationCenter.default.post(name: didIdentifyNotification, object: nil) }
        }
        let answer = SystemCallThreads.bundleReads.runWaiting("identifier \(path)", group: path, late: late) { read(bundle) }
        guard let answer = answer ?? nil else { return nil }
        identifiers.withLock { $0[path] = answer }
        return answer
    }
}
