import AppKit

/// The alert shown when the library cannot be opened at launch: nothing can be recorded, so
/// the app says that recording has stopped, what is wrong in words the user can act on, and
/// offers the place where it is put right. The app quits after it.
struct LibraryOpenAlert: Equatable {
    /// Where the alert's second button leads.
    enum Remedy: Equatable {
        /// System Settings' Storage pane.
        case storage
        /// The library's folder in the Finder.
        case folder
    }

    let message: String
    let informativeText: String
    let remedy: Remedy?

    /// - Parameters:
    ///   - error: What opening the library threw.
    ///   - folder: The library's folder, which the user is told to select in the Finder.
    init(_ error: any Error, folder: URL) {
        message = String(localized: "\(LocalizedText.appName) has stopped recording because it can’t open its library.", comment: "The title of the alert shown when the app cannot open its recordings at launch; the app quits after it. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")
        switch StorageFailure(error) {
        case .diskFull:
            informativeText = String(localized: "There isn’t enough storage on this Mac. Free up space, then open \(LocalizedText.appName) again.", comment: "Under the alert that the app can’t open its library, when the disk is full. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")
            remedy = .storage
        case .damaged:
            informativeText = String(localized: "The library is damaged. To start a new one, move the library’s folder to another place, then open \(LocalizedText.appName) again. You can also restore the folder from a backup.", comment: "Under the alert that the app can’t open its library, when its database is damaged. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")
            remedy = .folder
        case .notPermitted:
            let missing = String(localized: "\(LocalizedText.appName) doesn’t have permission to use the library’s folder.", comment: "Under the alert that the app can’t open its library, when the app may not read or write its folder. The Finder’s own advice on changing permissions follows it. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")
            informativeText = LocalizedText.sentences([missing] + [Self.finderAdvice(folder: folder)].compactMap { $0 })
            remedy = .folder
        case nil:
            // A cause the app has its own words for (a newer library, another copy that has
            // it open), or the system's description of one it has not.
            let error = error as NSError
            informativeText = error.localizedRecoverySuggestion ?? error.localizedDescription
            remedy = nil
        }
    }

    /// The Finder's own advice for an item the user lacks permission for, naming the folder
    /// as the Finder does; `nil` when the Finder has none in the app's language.
    static func finderAdvice(folder: URL) -> String? {
        guard let advice = SystemString.lookUp(SystemString.finderPermissionAdvice) else {
            SystemString.noteIfMissing(SystemString.finderPermissionAdvice)
            return nil
        }
        return advice.replacingOccurrences(of: "^0", with: FileManager.default.displayName(atPath: folder.path(percentEncoded: false)))
    }

    /// The remedy's button title.
    static func title(of remedy: Remedy) -> String {
        switch remedy {
        case .storage: String(localized: "Open \(SystemSettingsNames.storage ?? SystemSettingsNames.systemSettings)…", comment: "A command that opens a place in System Settings: where a permission is given, or Storage while the disk is full; in the app’s menu, an alert, the timeline or Settings. The placeholder is the name of that place in System Settings.")
        case .folder: SystemString.showInFinder.text
        }
    }

    /// The alert, with Quit first and the remedy, if any, second.
    func make() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = message
        alert.informativeText = informativeText
        alert.addButton(withTitle: String(localized: "Quit", comment: "A button or a command that quits the app."))
        if let remedy { alert.addButton(withTitle: Self.title(of: remedy)) }
        return alert
    }
}
