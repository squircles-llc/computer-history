import Foundation

/// A browser whose private windows the app tells apart: one that declares, in its scripting
/// dictionary, the mode of each of its windows.
///
/// The mode is the browser's own answer, the same in every language and every setup of its
/// toolbar, and it cannot change during a window's life. Browsers built on Chromium declare
/// it: the property `mode` (code `mode`) of the class `window` (code `cwin`), "normal" for a
/// normal window, any other value for an Incognito or Guest window. A browser that does not
/// declare it (Safari, Firefox) has no sign of its private windows that is not words, so it
/// is not covered, and its private windows are recorded like any other window.
///
/// A browser is found by its bundle, not by a list of names: an app that opens web addresses
/// (its `Info.plist` declares the `https` scheme) and whose dictionary declares the mode.
nonisolated struct PrivateBrowser: Sendable, Equatable {
    /// The browser's name, as the user knows it.
    var name: String
    var bundleID: String

    /// The mode of a window that is not private. Every other mode is private.
    static let normalMode = "normal"

    /// The browser installed at `application`; `nil` for an app that is not a browser or
    /// does not declare the mode of its windows.
    static func installed(at application: URL) -> PrivateBrowser? {
        guard let bundle = Bundle(url: application), let bundleID = bundle.bundleIdentifier, opensWebAddresses(bundle),
              let dictionary = scriptingDictionary(of: bundle), declaresWindowMode(dictionary) else { return nil }
        let name = FileManager.default.displayName(atPath: application.path)
        return PrivateBrowser(name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name, bundleID: bundleID)
    }

    /// Whether an app declares that it opens `https` addresses, as every browser does.
    private static func opensWebAddresses(_ bundle: Bundle) -> Bool {
        let types = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        return types.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains { $0.lowercased() == "https" } == true }
    }

    /// The app's scripting dictionary, named by its `Info.plist`.
    private static func scriptingDictionary(of bundle: Bundle) -> XMLDocument? {
        guard let name = bundle.object(forInfoDictionaryKey: "OSAScriptingDefinition") as? String,
              let url = bundle.url(forResource: name, withExtension: nil) else { return nil }
        return try? XMLDocument(contentsOf: url, options: [.nodeLoadExternalEntitiesNever])
    }

    /// Whether a scripting dictionary gives each window the property `mode`, on the class
    /// itself or on an extension of it.
    static func declaresWindowMode(_ dictionary: XMLDocument) -> Bool {
        let paths = [
            "//class[@code='cwin']/property[@code='mode']",
            "//class-extension[@extends='window']/property[@code='mode']",
        ]
        return paths.contains { ((try? dictionary.nodes(forXPath: $0)) ?? []).isEmpty == false }
    }
}
