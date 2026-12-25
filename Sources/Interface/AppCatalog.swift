import AppKit

/// Names, icons and representative colors of apps, looked up by bundle identifier: the one
/// place the interface takes them from.
///
/// An app is shown as the first of these that knows it:
/// 1. installed on this Mac, with its icon as the system shows it, in the icon style the
///    user chose;
/// 2. on the user's other devices, as the system registers those apps on this Mac
///    (`OtherDeviceApplications`);
/// 3. as it was when last seen in either way: its name, icon and color are saved in the
///    library, so its records stay recognizable once it is gone;
/// 4. by the name its windows were recorded under on this Mac, for its name only;
/// 5. as Apple's lookup of the App Store lists it (`AppStoreLookup`), its artwork in the
///    shape of an app icon;
/// 6. by its bundle identifier, with the generic app icon.
///
/// The color that stands for an app is taken from its icon's default look, light and in full
/// color, so it does not change with the icon style or the appearance. Apple's lookup is asked
/// only about apps the first three do not know, away from the interface; when it answers,
/// `didChangeNotification` is posted with the apps whose look changed.
///
/// A list that shows many apps takes their icons drawn (`drawnIcon(for:style:)`,
/// `drawIcons(for:style:first:)`): each a bitmap of the size and scale it is shown at,
/// drawn once away from the main thread and kept, and announced with
/// `didDrawIconNotification`. The system draws an app's icon from its bundle the first time
/// it is drawn at a size, which can take tens of milliseconds an icon, and a row of a list
/// must not wait for that.
final class AppCatalog {
    static let shared = AppCatalog()

    /// For illustrations, resolve only the named local apps. Neither read nor save looks
    /// in the library, and never ask another device or the App Store. An illustration is
    /// built once, so its apps are waited for, each for a moment at most.
    func installedOnly() -> AppCatalog {
        let catalog = AppCatalog(patience: .milliseconds(250), waitsForSystem: true)
        catalog.sources.installed = sources.installed
        return catalog
    }

    /// Posted when the look of apps changed after it was first given; `userInfo` holds the
    /// bundle identifiers in lower case under `bundleIDsKey`.
    nonisolated static let didChangeNotification = Notification.Name("AppCatalogDidChange")
    nonisolated static let bundleIDsKey = "bundleIDs"
    /// Posted when an icon asked for with `drawIcons(for:style:first:)` has been drawn;
    /// `userInfo` holds the bundle identifier as asked under `bundleIDKey` and the
    /// `IconStyle` under `styleKey`.
    nonisolated static let didDrawIconNotification = Notification.Name("AppCatalogDidDrawIcon")
    nonisolated static let bundleIDKey = "bundleID"
    nonisolated static let styleKey = "style"

    /// How an icon is drawn for a place in the interface: its side in points, the scale of
    /// the display it is shown on, and the appearance it is shown in.
    nonisolated struct IconStyle: Hashable, Sendable {
        let points: CGFloat
        let scale: CGFloat
        let appearance: NSAppearance.Name

        init(points: CGFloat, scale: CGFloat, appearance: NSAppearance.Name) {
            self.points = points
            self.scale = scale
            self.appearance = appearance
        }

        /// The style of an icon `points` across in `view`, as the view is shown now.
        @MainActor init(points: CGFloat, in view: NSView) {
            self.init(
                points: points, scale: view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2,
                appearance: view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) ?? .aqua
            )
        }

        /// The side of the bitmap in pixels.
        var pixels: Int { Int((points * scale).rounded()) }
    }

    /// An app in a list of apps: its bundle identifier and its name.
    nonisolated struct Application: Sendable, Equatable {
        let bundleID: String
        let name: String

        init(bundleID: String, name: String) {
            self.bundleID = bundleID
            self.name = ApplicationAppearance.displayName(name) ?? bundleID
        }
    }

    /// An app as the system shows it, installed or on another device. Made on a thread of
    /// its own and handed to the main actor once; its icon is not drawn or changed on the way.
    nonisolated struct SystemApplication: @unchecked Sendable {
        let name: String
        let icon: NSImage
        /// The icon's default look (`DefaultAppIcon`), when it can be had.
        let defaultIcon: CGImage?
    }

    /// Where the catalog learns about apps.
    nonisolated struct Sources: Sendable {
        /// An app installed on this Mac. Called on a thread of its own: it reads the app's
        /// bundle, which can wait without end (`SystemCallThreads`).
        var installed: @Sendable (String) -> SystemApplication?
        /// An app the system registers on this Mac for one of the user's other devices.
        /// Called on a thread of its own, as `installed` is.
        var otherDevices: @Sendable (String) -> SystemApplication?
        /// Apple's lookup, keeping what it says in the library; `nil` to ask no one.
        var store: @MainActor @Sendable (Library) -> AppStoreLookup?
        /// Every app installed on this Mac that a user opens, in any folder and on any
        /// volume, by the name the Finder shows. Called away from the main thread.
        var installedApplications: @Sendable () -> [Application]
        /// The apps running now that show in the Dock.
        var runningApplications: @MainActor @Sendable () -> [Application]
        /// The app in a bundle; `nil` for a bundle without a bundle identifier.
        var applicationAt: @Sendable (URL) -> Application?
        /// The icon of an app installed or on another device, as the system shows it, drawn
        /// in a style; `nil` for an app the system does not know. Called on a thread of its
        /// own, as `installed` is.
        var systemIcon: @Sendable (String, IconStyle) -> CGImage?

        /// Nothing is known of any app but what the library holds.
        static let none = Sources(
            installed: { _ in nil }, otherDevices: { _ in nil }, store: { _ in nil }, installedApplications: { [] }, runningApplications: { [] },
            applicationAt: { _ in nil }, systemIcon: { _, _ in nil }
        )

        static var real: Sources {
            Sources(
                installed: { bundleID in
                    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
                    return systemApplication(at: url, name: installedName(of: url))
                },
                otherDevices: { bundleID in
                    OtherDeviceApplications.application(bundleID: bundleID).map { systemApplication(at: $0.url, name: $0.name) }
                },
                store: { AppStoreLookup(library: $0, service: .real) },
                installedApplications: installedApplications,
                runningApplications: {
                    NSWorkspace.shared.runningApplications.compactMap { running in
                        guard running.activationPolicy == .regular, let bundleID = running.bundleIdentifier else { return nil }
                        return Application(bundleID: bundleID, name: running.localizedName ?? bundleID)
                    }
                },
                applicationAt: application(at:),
                systemIcon: { bundleID, style in
                    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
                        ?? OtherDeviceApplications.application(bundleID: bundleID)?.url else { return nil }
                    return AppCatalog.draw(NSWorkspace.shared.icon(forFile: url.path), in: style)
                }
            )
        }

        /// The application bundles Spotlight knows, as the system's own lists of apps find
        /// them: in every folder and on every indexed volume. Left out are the bundles
        /// inside another bundle and in a Library folder, which are parts of the system or
        /// of another app, and the apps that never show anything (`LSBackgroundOnly`).
        private static func installedApplications() -> [Application] {
            guard let query = MDQueryCreate(kCFAllocatorDefault, "kMDItemContentTypeTree == 'com.apple.application-bundle'" as CFString, nil, nil),
                  MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
            return (0 ..< MDQueryGetResultCount(query)).compactMap { index -> Application? in
                let item = unsafeBitCast(MDQueryGetResultAtIndex(query, index), to: MDItem.self)
                guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String else { return nil }
                let url = URL(fileURLWithPath: path)
                guard !path.contains(".app/"), !url.pathComponents.contains("Library") else { return nil }
                let isBackgroundOnly = Bundle(url: url)?.object(forInfoDictionaryKey: "LSBackgroundOnly")
                guard isBackgroundOnly as? Bool != true, isBackgroundOnly as? String != "1" else { return nil }
                return application(at: url)
            }
        }

        private static func application(at url: URL) -> Application? {
            guard let bundle = Bundle(url: url), let bundleID = bundle.bundleIdentifier else { return nil }
            let shown = FileManager.default.displayName(atPath: url.path)
            return Application(bundleID: bundleID, name: shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown)
        }

        private static func systemApplication(at url: URL, name: String) -> SystemApplication {
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            return SystemApplication(name: name, icon: icon, defaultIcon: DefaultAppIcon.image(ofApplicationAt: url, side: savedIconSide))
        }

        /// The name of an installed app as the system shows it.
        private static func installedName(of url: URL) -> String {
            let bundle = Bundle(url: url)
            return Self.name(
                localized: bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String,
                display: bundle?.infoDictionary?["CFBundleDisplayName"] as? String,
                bundle: ApplicationAppearance.displayName(bundle?.localizedInfoDictionary?["CFBundleName"] as? String)
                    ?? bundle?.infoDictionary?["CFBundleName"] as? String,
                fallback: url.deletingPathExtension().lastPathComponent
            )
        }

        static func name(localized: String?, display: String?, bundle: String?, fallback: String) -> String {
            ApplicationAppearance.displayName(localized) ?? ApplicationAppearance.displayName(display)
                ?? ApplicationAppearance.displayName(bundle) ?? fallback
        }
    }

    /// How an app is shown: its name, its icon and the color that stands for it on the timeline.
    private struct DrawnIconKey: Hashable {
        /// In lower case.
        let bundleID: String
        let style: IconStyle
    }

    private struct Look {
        let name: String
        let icon: NSImage
        /// The icon's default look, kept for saving; `nil` for a look not taken from the system.
        let defaultIcon: CGImage?
        /// For a look not taken from the system: the picture its icon was made from; `nil`
        /// for the generic app icon.
        var picture: CGImage? = nil
        let components: (red: Double, green: Double, blue: Double)
        let color: NSColor
        /// For a look not known to the system or the library: when Apple's lookup is to be
        /// asked about the app again.
        var askStoreAfter: Date? = nil

        init(name: String, icon: NSImage, defaultIcon: CGImage? = nil, components: (red: Double, green: Double, blue: Double)) {
            self.name = name
            self.icon = icon
            self.defaultIcon = defaultIcon
            self.components = components
            color = NSColor(srgbRed: components.red, green: components.green, blue: components.blue, alpha: 1)
        }
    }

    /// The OKLCH lightness every timeline color is set to: light enough to read on dark
    /// glass, dark enough to read on light glass.
    private static let timelineLightness = 0.7

    /// The color for apps whose icon yields none: a gray of the same lightness.
    private static let neutralComponents = OKLCHColor(lightness: timelineLightness, chroma: 0, hue: 0).sRGB

    /// The side of a saved icon in pixels: twice the largest size icons are shown at here.
    private nonisolated static let savedIconSide = 128

    /// The size icons not from the system are given, in points, as the system gives its own.
    private static let iconSize = NSSize(width: 32, height: 32)

    private var sources = Sources.none
    private var deletionObserver: (any NSObjectProtocol)?
    private var reload: Task<Void, Never>?
    private var generation = 0

    isolated deinit {
        if let deletionObserver { NotificationCenter.default.removeObserver(deletionObserver) }
    }
    /// Icons drawn in a style, by bundle identifier in lower case and style, kept for the
    /// life of the process.
    private var drawnIcons: [DrawnIconKey: NSImage] = [:]
    /// Icons drawn from a look that has changed since: each is shown until it is drawn again.
    private var staleIcons: Set<DrawnIconKey> = []
    /// Icons to draw, the most needed first, each with its bundle identifier as asked.
    private var iconsToDraw: [(key: DrawnIconKey, bundleID: String)] = []
    /// The drawing of the icons to draw, while there are any.
    private var drawing: Task<Void, Never>?
    /// Who waits for icons to be drawn (`iconsDrawn(for:style:within:)`), with the icons each waits for.
    private var iconWaiters: [(id: UUID, keys: Set<DrawnIconKey>, continuation: CheckedContinuation<Void, Never>)] = []
    /// What reads apps and their icons from the system waits on the system's services, so it
    /// runs on a thread of its own ("Calls that wait" in `Architecture.md`).
    private static let systemThread = QueueTaskExecutor(label: "Interface.AppCatalog")
    /// What reads an app's bundle (its name, its icon) can wait without end, for a volume
    /// that waits for the user's answer: each such call on a thread of its own, and none on
    /// the main thread, so neither the interface nor the other apps wait for it.
    /// Each catalog has its own, so one catalog's calls never wait behind another's.
    private let bundleCalls: SystemCallThreads
    /// Whether an app asked about for the first time is waited for (`installedOnly()`).
    private let waitsForSystem: Bool
    /// The system's look up of each app not answered yet, by bundle identifier in lower case.
    private var lookingUp: [String: Task<Void, Never>] = [:]
    /// Apps whose look changed since `didChangeNotification` was last posted, in lower case.
    private var changed: Set<String> = []
    /// The posting of `didChangeNotification` for `changed`, while it waits.
    private var announcing: Task<Void, Never>?
    /// Looks already worked out, by bundle identifier in lower case, kept for the life of the process.
    private var looks: [String: Look] = [:]
    /// Looks saved in the library, by bundle identifier in lower case.
    private var saved: [String: ApplicationAppearance] = [:]
    /// The names this Mac recorded apps' windows under, by bundle identifier in lower case.
    private var recordedNames: [String: String] = [:]
    /// Each app the library has records of, by its bundle identifier in lower case, as recorded.
    private var recordedIdentifiers: [String: String] = [:]
    /// What Apple's lookup said, by bundle identifier in lower case.
    private var store: [String: StoreApplicationRecord] = [:]
    private var library: Library?
    private var storeLookup: AppStoreLookup?
    /// Apps looked up from the system since their look was last handed to the library.
    private var unsaved: [String] = []
    /// The saving of the looks in `unsaved`, while it goes on.
    private var saving: Task<Void, Never>?
    /// Apps to ask Apple's lookup about, in lower case.
    private var toAsk: Set<String> = []
    /// The asking of Apple's lookup, while it goes on.
    private var asking: Task<Void, Never>?
    /// The look up of every recorded app after a restore, while it goes on; the apps that
    /// Apple's lookup is to be asked about are asked about together once it ends.
    private var restoring: Task<Void, Never>?

    init(patience: Duration = .seconds(5), waitsForSystem: Bool = false) {
        bundleCalls = SystemCallThreads(label: "Interface.AppCatalog", width: 8, patience: patience)
        self.waitsForSystem = waitsForSystem
    }

    /// Loads what the library holds of apps and takes the sources to look apps up in from now on.
    func restore(from library: Library, sources: Sources) async {
        self.sources = sources
        self.library = library
        if let deletionObserver { NotificationCenter.default.removeObserver(deletionObserver) }
        deletionObserver = NotificationCenter.default.addObserver(forName: .libraryDidDeleteRecordings, object: library, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadRecords() }
        }
        reloadRecords()
        await reload?.value
    }

    private func reloadRecords() {
        guard let library else { return }
        generation += 1
        let generation = generation
        let old = Array(recordedIdentifiers.values)
        for task in [reload, restoring, drawing, saving, asking, announcing] + Array(lookingUp.values) { task?.cancel() }
        lookingUp = [:]
        changed = []
        announcing = nil
        restoring = nil
        drawing = nil
        resumeIconWaiters()
        saving = nil
        asking = nil
        storeLookup = nil
        toAsk = []
        iconsToDraw = []
        unsaved = []
        saved = [:]
        store = [:]
        recordedNames = [:]
        recordedIdentifiers = [:]
        looks = [:]
        drawnIcons = [:]
        staleIcons = []
        reload = Task {
            let appearances = (try? await library.applicationAppearances()) ?? [:]
            let listings = (try? await library.storeApplications()) ?? [:]
            let names = (try? await library.applications()) ?? []
            let identifiers = (try? await library.applicationIdentifiers()) ?? []
            guard self.generation == generation else { return }
            saved = Dictionary(appearances.map { ($0.key.lowercased(), $0.value) }) { first, _ in first }
            store = listings
            recordedNames = Dictionary(names.compactMap { app in
                app.name.map { (app.bundleID.lowercased(), $0) }
            }) { first, _ in first }
            recordedIdentifiers = Dictionary(identifiers.map { ($0.lowercased(), $0) }) { first, _ in first }
            storeLookup = sources.store(library)
            looks = [:]
            drawnIcons = [:]
            reload = nil
            restoreLooks(identifiers)
            if !old.isEmpty {
                NotificationCenter.default.post(name: Self.didChangeNotification, object: self, userInfo: [Self.bundleIDsKey: old])
            }
        }
    }

    private func restoreLooks(_ identifiers: [String]) {
        // Every recorded app is looked up once now, so each has a saved look even if it is
        // deleted before the interface ever shows it, and Apple's lookup is asked about the
        // rest at once. One app at a time, between other work.
        restoring = Task {
            guard !Task.isCancelled else { return }
            for bundleID in identifiers {
                _ = look(for: bundleID)
                await Task.yield()
                guard !Task.isCancelled else { return }
            }
            while let task = lookingUp.values.first {
                await task.value
                guard !Task.isCancelled else { return }
            }
            restoring = nil
            askStore()
        }
    }

    /// Returns once the work begun apart from the lookups has ended, and the work it began:
    /// the look up after a restore, asking Apple's lookup, saving looks and drawing icons.
    func settled() async {
        while let task = reload ?? restoring ?? lookingUp.values.first ?? asking ?? saving ?? drawing ?? announcing { await task.value }
    }

    /// The app's name: never empty, the bundle identifier when nothing else is known.
    func name(for bundleID: String) -> String { look(for: bundleID).name }

    func icon(for bundleID: String) -> NSImage { look(for: bundleID).icon }

    /// The color that stands for the app on the timeline: the average of the pixels of its
    /// icon's default look, weighted toward the saturated ones.
    func color(for bundleID: String) -> NSColor { look(for: bundleID).color }

    private func look(for bundleID: String) -> Look {
        let key = bundleID.lowercased()
        if let look = looks[key] {
            // An answer of Apple's lookup that no longer holds is asked for again while the
            // app is still shown with it.
            if let date = look.askStoreAfter, date < Date() {
                looks[key]?.askStoreAfter = nil
                ask(about: key)
            }
            return look
        }
        // The system is asked apart: reading an app's bundle can wait without end. Until it
        // answers, the app is shown as the library last saw it, or by its name and the
        // generic app icon.
        let look = libraryLook(for: bundleID)
        looks[key] = look
        guard waitsForSystem else {
            lookUpInSystem(bundleID)
            return look
        }
        let installed = sources.installed
        let late: @Sendable (SystemApplication?) -> Void = { [weak self] application in
            guard let application else { return }
            Task { @MainActor in self?.show(application, for: bundleID) }
        }
        if let application = bundleCalls.runWaiting(key, group: key, late: late, { installed(bundleID) }) ?? nil { show(application, for: bundleID) }
        return looks[key] ?? look
    }

    /// The fallback name of an app: as its windows were recorded, as Apple's lookup lists it,
    /// or its bundle identifier.
    private func fallbackName(for bundleID: String) -> String {
        let key = bundleID.lowercased()
        return ApplicationAppearance.displayName(recordedNames[key]) ?? ApplicationAppearance.displayName(store[key]?.listing?.name) ?? bundleID
    }

    /// The app as the library knows it: its saved look, else what Apple's lookup said, else
    /// its name with the generic app icon.
    private func libraryLook(for bundleID: String) -> Look {
        let key = bundleID.lowercased()
        let fallback = fallbackName(for: bundleID)
        if let appearance = saved[key], let icon = NSImage(data: appearance.icon) {
            icon.size = Self.iconSize
            var look = Look(
                name: ApplicationAppearance.displayName(appearance.name) ?? fallback, icon: icon,
                components: (appearance.red, appearance.green, appearance.blue)
            )
            look.picture = (icon.representations.first as? NSBitmapImageRep)?.cgImage
            return look
        }
        let listing = store[key]?.listing
        let artwork = listing?.artwork.flatMap { Self.iconImage(fromArtwork: $0, side: Self.savedIconSide) }
        let icon = artwork.map { NSImage(cgImage: $0, size: Self.iconSize) } ?? NSWorkspace.shared.icon(for: .applicationBundle)
        var look = Look(name: fallback, icon: icon, components: artwork.flatMap(Self.representativeColor(of:)) ?? Self.neutralComponents)
        look.picture = artwork
        return look
    }

    /// Asks the system about the app on a thread of its own, unless it is being asked, and
    /// shows the app as the system does once it answers.
    private func lookUpInSystem(_ bundleID: String) {
        let key = bundleID.lowercased()
        guard lookingUp[key] == nil else { return }
        let installed = sources.installed, otherDevices = sources.otherDevices
        let generation = generation
        let late: @MainActor @Sendable (SystemApplication?) -> Void = { [weak self] application in
            guard let self, self.generation == generation, let application else { return }
            self.show(application, for: bundleID)
        }
        lookingUp[key] = Task {
            let answer = await bundleCalls.run(key, group: key, late: late) { installed(bundleID) ?? otherDevices(bundleID) }
            guard !Task.isCancelled, self.generation == generation else { return }
            lookingUp[key] = nil
            if let application = answer ?? nil {
                show(application, for: bundleID)
            } else if saved[key] == nil {
                // Neither the system nor the library knows the app (or the system has not
                // answered yet): Apple's lookup may.
                if let record = store[key], record.storefront == storeLookup?.storefront, record.expiryDate >= Date() {
                    looks[key]?.askStoreAfter = record.expiryDate
                } else {
                    ask(about: key)
                }
            }
        }
    }

    /// Shows the app as the system does from now on, has the library keep that look, and
    /// has its icons drawn again.
    private func show(_ application: SystemApplication, for bundleID: String) {
        let key = bundleID.lowercased()
        let defaultIcon = application.defaultIcon ?? Self.cgImage(of: application.icon)
        looks[key] = Look(
            name: ApplicationAppearance.displayName(application.name) ?? fallbackName(for: bundleID),
            icon: application.icon, defaultIcon: defaultIcon,
            components: defaultIcon.flatMap(Self.representativeColor(of:)) ?? Self.neutralComponents
        )
        // The library keeps this look for later and decides whether it is new; the copy
        // loaded from it has done its part.
        saved[key] = nil
        unsaved.append(key)
        saveUnsavedLooks()
        // The icons drawn from the old look stay until the new ones replace them.
        let redrawn = drawnIcons.keys.filter { $0.bundleID == key }
        staleIcons.formUnion(redrawn)
        for drawn in redrawn { drawIcons(for: [bundleID], style: drawn.style) }
        announceChange(of: key)
    }

    /// Posts `didChangeNotification` for the apps whose look changed, all together once the
    /// answers that came in the same turn are in.
    private func announceChange(of key: String) {
        changed.insert(key)
        guard announcing == nil else { return }
        announcing = Task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            let keys = Array(changed)
            changed = []
            announcing = nil
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self, userInfo: [Self.bundleIDsKey: keys])
        }
    }

    // MARK: - Lists of apps and drawn icons

    /// Every app that can be on the screen, each once, by name: the apps installed on this
    /// Mac, the apps running now and the apps the library has records of. The installed
    /// apps are read away from the main thread.
    func applications() async -> [Application] {
        let read = sources.installedApplications
        let installed = await Self.onSystemThread { read() }
        let recorded = ((try? await library?.applicationIdentifiers()) ?? []).filter { !$0.isEmpty }
        var known: [String: Application] = [:]
        for application in installed + sources.runningApplications() where known[application.bundleID.lowercased()] == nil {
            known[application.bundleID.lowercased()] = application
        }
        for bundleID in recorded where known[bundleID.lowercased()] == nil {
            known[bundleID.lowercased()] = Application(bundleID: bundleID, name: name(for: bundleID))
        }
        return known.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The app in a bundle the user chose; `nil` for a bundle without a bundle identifier.
    /// Its look is kept from now on, so it has
    /// its name after it is moved or deleted.
    func application(at url: URL) -> Application? {
        guard let application = sources.applicationAt(url), !application.bundleID.isEmpty else { return nil }
        _ = look(for: application.bundleID)
        return application
    }

    /// The app's icon drawn in `style`, if it has been (`drawIcons(for:style:first:)`).
    func drawnIcon(for bundleID: String, style: IconStyle) -> NSImage? {
        drawnIcons[DrawnIconKey(bundleID: bundleID.lowercased(), style: style)]
    }

    /// Has the icons of these apps drawn in `style`, away from the main thread, each once,
    /// and announces each with `didDrawIconNotification`. They are drawn one at a time, the
    /// most needed first: with `first`, before every icon already waiting, in the order
    /// given (for the rows on screen); else after them (for the rows ahead).
    func drawIcons(for bundleIDs: [String], style: IconStyle, first: Bool = false) {
        var given: Set<DrawnIconKey> = []
        let wanted = bundleIDs.compactMap { bundleID -> (key: DrawnIconKey, bundleID: String)? in
            let key = DrawnIconKey(bundleID: bundleID.lowercased(), style: style)
            guard drawnIcons[key] == nil || staleIcons.contains(key), given.insert(key).inserted else { return nil }
            return (key, bundleID)
        }
        if first {
            iconsToDraw.removeAll { given.contains($0.key) }
            iconsToDraw.insert(contentsOf: wanted, at: 0)
        } else {
            let waiting = Set(iconsToDraw.map(\.key))
            iconsToDraw += wanted.filter { !waiting.contains($0.key) }
        }
        guard drawing == nil, !iconsToDraw.isEmpty else { return }
        drawing = Task(priority: .userInitiated) {
            guard !Task.isCancelled else { return }
            while !iconsToDraw.isEmpty {
                let (key, bundleID) = iconsToDraw.removeFirst()
                guard drawnIcons[key] == nil || staleIcons.contains(key) else { continue }
                let image = await drawIcon(of: bundleID, style: key.style)
                guard !Task.isCancelled else { return }
                staleIcons.remove(key)
                drawnIcons[key] = image.map { NSImage(cgImage: $0, size: NSSize(width: key.style.points, height: key.style.points)) }
                    ?? NSImage(size: NSSize(width: key.style.points, height: key.style.points))
                NotificationCenter.default.post(
                    name: Self.didDrawIconNotification, object: self, userInfo: [Self.bundleIDKey: bundleID, Self.styleKey: key.style]
                )
                resumeIconWaiters()
            }
            drawing = nil
            resumeIconWaiters()
        }
    }

    /// Has the icons of these apps drawn in `style` before every other icon waiting, and
    /// returns once they are, once nothing is left to draw, or after `limit`: the system's
    /// icon services can be slow, for example just after the Mac starts up.
    func iconsDrawn(for bundleIDs: [String], style: IconStyle, within limit: Duration) async {
        drawIcons(for: bundleIDs, style: style, first: true)
        let keys = Set(bundleIDs.map { DrawnIconKey(bundleID: $0.lowercased(), style: style) })
        guard drawing != nil, keys.contains(where: { drawnIcons[$0] == nil }) else { return }
        let id = UUID()
        let timer = Task {
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled, let index = iconWaiters.firstIndex(where: { $0.id == id }) else { return }
            iconWaiters.remove(at: index).continuation.resume()
        }
        await withCheckedContinuation { iconWaiters.append((id, keys, $0)) }
        timer.cancel()
    }

    private func resumeIconWaiters() {
        let isDone = { (keys: Set<DrawnIconKey>) in self.drawing == nil || keys.allSatisfy { self.drawnIcons[$0] != nil } }
        let done = iconWaiters.filter { isDone($0.keys) }
        iconWaiters.removeAll { isDone($0.keys) }
        for waiter in done { waiter.continuation.resume() }
    }

    /// The icon as the system shows it; for an app the system does not know, the picture
    /// of its look, or the generic app icon.
    private func drawIcon(of bundleID: String, style: IconStyle) async -> CGImage? {
        let systemIcon = sources.systemIcon
        let key = DrawnIconKey(bundleID: bundleID.lowercased(), style: style)
        let generation = generation
        // An icon that comes after the patience replaces the one drawn without it.
        let late: @MainActor @Sendable (CGImage?) -> Void = { [weak self] image in
            guard let self, self.generation == generation, let image else { return }
            self.drawnIcons[key] = NSImage(cgImage: image, size: NSSize(width: style.points, height: style.points))
            NotificationCenter.default.post(name: Self.didDrawIconNotification, object: self, userInfo: [Self.bundleIDKey: bundleID, Self.styleKey: style])
        }
        let call = "\(key.bundleID) \(style.pixels) \(style.appearance.rawValue)"
        if let image = await bundleCalls.run(call, group: key.bundleID, late: late, { systemIcon(bundleID, style) }) ?? nil { return image }
        let picture = look(for: bundleID).picture
        return await Self.onSystemThread {
            if let picture { return Self.draw(picture, in: style) }
            return Self.draw(NSWorkspace.shared.icon(for: .applicationBundle), in: style)
        }
    }

    private nonisolated static func onSystemThread<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withTaskExecutorPreference(systemThread) { work() }
    }

    /// An image drawn into a square bitmap of the style's pixels, in its appearance.
    nonisolated static func draw(_ image: NSImage, in style: IconStyle) -> CGImage? {
        let side = style.pixels
        guard let context = bitmap(side: side) else { return nil }
        let appearance = NSAppearance(named: style.appearance) ?? NSAppearance(named: .aqua)!
        appearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
            NSGraphicsContext.restoreGraphicsState()
        }
        return context.makeImage()
    }

    nonisolated static func draw(_ image: CGImage, in style: IconStyle) -> CGImage? {
        let side = style.pixels
        guard let context = bitmap(side: side) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return context.makeImage()
    }

    private func ask(about key: String) {
        guard storeLookup != nil else { return }
        toAsk.insert(key)
        askStore()
    }

    /// Asks Apple's lookup about the apps in `toAsk`, all together, apart from the lookup
    /// that wanted them, and has every app it answered about looked up again.
    private func askStore() {
        guard let storeLookup, asking == nil, restoring == nil else { return }
        asking = Task {
            // The apps looked up in the same pass go in the same requests.
            await Task.yield()
            guard !Task.isCancelled else { return }
            while !toAsk.isEmpty {
                let bundleIDs = Array(toAsk)
                toAsk.removeAll()
                let records = await storeLookup.ask(about: bundleIDs, known: store)
                guard !Task.isCancelled else { return }
                guard !records.isEmpty else { continue }
                var changed: [String] = []
                for record in records {
                    if store[record.bundleID]?.listing != record.listing { changed.append(record.bundleID) }
                    store[record.bundleID] = record
                    looks[record.bundleID]?.askStoreAfter = record.expiryDate
                }
                // An app is looked up again only if what is shown of it can have changed.
                let shown = changed.filter { looks[$0] != nil && saved[$0] == nil }
                for key in shown { looks[key] = nil }
                // Icons drawn from the old look are drawn again; their lists hear of each.
                let redrawn = drawnIcons.keys.filter { shown.contains($0.bundleID) }
                staleIcons.formUnion(redrawn)
                for key in redrawn { drawIcons(for: [key.bundleID], style: key.style) }
                if !shown.isEmpty {
                    NotificationCenter.default.post(name: Self.didChangeNotification, object: self, userInfo: [Self.bundleIDsKey: shown])
                }
            }
            asking = nil
        }
    }

    /// Hands the looks of the apps in `unsaved` to the library, one at a time and apart
    /// from the lookup that found them: lookups happen while drawing, and encoding an icon
    /// has no place there.
    private func saveUnsavedLooks() {
        guard let library, saving == nil else { return }
        saving = Task {
            guard !Task.isCancelled else { return }
            while let key = unsaved.popLast() {
                guard let bundleID = recordedIdentifiers[key], let look = looks[key], let image = look.defaultIcon,
                      let icon = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { continue }
                let appearance = ApplicationAppearance(
                    name: look.name, icon: icon, red: look.components.red, green: look.components.green, blue: look.components.blue
                )
                try? await library.save(appearance, forApplication: bundleID)
                guard !Task.isCancelled else { return }
            }
            saving = nil
        }
    }

    /// A square sRGB bitmap of `side` pixels.
    private nonisolated static func bitmap(side: Int) -> CGContext? {
        CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }

    /// Apple's artwork of an app, a square picture, in the shape of a Mac app icon, `side`
    /// pixels square: on the grid of Apple's macOS app icon template, a body of 824 by 824 in
    /// 1,024 with corners of radius 185.4, as iPhone Mirroring shows an iPhone's apps.
    static func iconImage(fromArtwork data: Data, side: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let artwork = CGImageSourceCreateImageAtIndex(source, 0, nil), let context = bitmap(side: side) else { return nil }
        let scale = CGFloat(side) / 1024
        let body = CGRect(x: 100 * scale, y: 100 * scale, width: 824 * scale, height: 824 * scale)
        context.interpolationQuality = .high
        context.addPath(CGPath(roundedRect: body, cornerWidth: 185.4 * scale, cornerHeight: 185.4 * scale, transform: nil))
        context.clip()
        context.draw(artwork, in: body)
        return context.makeImage()
    }

    /// The icon as the system shows it, for when its default look cannot be had.
    private static func cgImage(of icon: NSImage) -> CGImage? {
        guard let context = bitmap(side: savedIconSide) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        icon.draw(in: CGRect(x: 0, y: 0, width: savedIconSide, height: savedIconSide))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    private static func representativeColor(of icon: CGImage) -> (red: Double, green: Double, blue: Double)? {
        let side = 24
        guard let context = bitmap(side: side), let data = context.data else { return nil }
        context.interpolationQuality = .high
        context.draw(icon, in: CGRect(x: 0, y: 0, width: side, height: side))
        let pixels = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        var red = 0.0, green = 0.0, blue = 0.0, total = 0.0
        for index in 0..<(side * side) {
            let alpha = Double(pixels[index * 4 + 3]) / 255
            guard alpha > 0.5 else { continue }
            let r = Double(pixels[index * 4]) / 255 / alpha
            let g = Double(pixels[index * 4 + 1]) / 255 / alpha
            let b = Double(pixels[index * 4 + 2]) / 255 / alpha
            let saturation = max(r, g, b) - min(r, g, b)
            let weight = 0.05 + saturation * saturation
            red += r * weight
            green += g * weight
            blue += b * weight
            total += weight
        }
        guard total > 0 else { return nil }
        // Every app keeps its icon's hue and colorfulness but takes the same perceptual
        // lightness, so no bar looks heavier or fainter than another, whether the icon is
        // pale or saturated.
        var color = OKLCHColor(red: red / total, green: green / total, blue: blue / total)
        color.lightness = timelineLightness
        return color.sRGB
    }
}
