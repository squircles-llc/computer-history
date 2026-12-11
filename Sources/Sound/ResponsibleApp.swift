import Foundation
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
        return App(processID: responsibleID, bundleID: executablePath(of: responsibleID).flatMap(appBundleID(ofExecutable:)))
    }

    /// The bundle identifier of the app whose main executable is at `path`: a file in the
    /// `Contents/MacOS` folder of a bundle whose name ends in `.app`. A program outside such
    /// a bundle (a daemon, a command-line tool, an XPC service) is no app.
    static func appBundleID(ofExecutable path: String) -> String? {
        let executable = URL(filePath: path)
        let macOS = executable.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let bundle = contents.deletingLastPathComponent()
        guard macOS.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents", bundle.pathExtension == "app" else { return nil }
        return Bundle(url: bundle)?.bundleIdentifier
    }

    private static func executablePath(of processID: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(processID, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
