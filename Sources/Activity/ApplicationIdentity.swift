import Foundation

/// The app that keeps a library's log, as a stretch in which it did not run records it: its
/// bundle identifier, and its name as its bundle gives it, untranslated. A library may be read
/// by a build other than the one that wrote it, so the stretch names the app it is about, not
/// the one reading it.
nonisolated struct ApplicationIdentity: Sendable, Equatable {
    let bundleID: String
    let name: String

    /// This app.
    static var current: ApplicationIdentity {
        let info = Bundle.main.infoDictionary
        return ApplicationIdentity(
            bundleID: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName,
            name: (info?["CFBundleDisplayName"] ?? info?["CFBundleName"]) as? String ?? ProcessInfo.processInfo.processName
        )
    }
}
