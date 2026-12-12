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
final class AppCatalog {
    static let shared = AppCatalog()

    /// Posted when the look of apps changed after it was first given; `userInfo` holds the
    /// bundle identifiers in lower case under `bundleIDsKey`.
    nonisolated static let didChangeNotification = Notification.Name("AppCatalogDidChange")
    nonisolated static let bundleIDsKey = "bundleIDs"

    /// An app as the system shows it, installed or on another device.
    struct SystemApplication {
        let name: String
        let icon: NSImage
        /// The icon's default look (`DefaultAppIcon`), when it can be had.
        let defaultIcon: CGImage?
    }

    /// Where the catalog learns about apps.
    struct Sources {
        /// An app installed on this Mac.
        var installed: (String) -> SystemApplication?
        /// An app the system registers on this Mac for one of the user's other devices.
        var otherDevices: (String) -> SystemApplication?
        /// Apple's lookup, keeping what it says in the library; `nil` to ask no one.
        var store: (Library) -> AppStoreLookup?

        /// Nothing is known of any app but what the library holds.
        static let none = Sources(installed: { _ in nil }, otherDevices: { _ in nil }, store: { _ in nil })

        static var real: Sources {
            Sources(
                installed: { bundleID in
                    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
                    return systemApplication(at: url, name: installedName(of: url))
                },
                otherDevices: { bundleID in
                    OtherDeviceApplications.application(bundleID: bundleID).map { systemApplication(at: $0.url, name: $0.name) }
                },
                store: { AppStoreLookup(library: $0, service: .real) }
            )
        }

        private static func systemApplication(at url: URL, name: String) -> SystemApplication {
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            return SystemApplication(name: name, icon: icon, defaultIcon: DefaultAppIcon.image(ofApplicationAt: url, side: savedIconSide))
        }

        /// The name of an installed app as the system shows it.
        private static func installedName(of url: URL) -> String {
            let bundle = Bundle(url: url)
            let name = bundle?.localizedInfoDictionary?["CFBundleDisplayName"] ?? bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName")
                ?? bundle?.object(forInfoDictionaryKey: "CFBundleName")
            return name as? String ?? url.deletingPathExtension().lastPathComponent
        }
    }

    /// How an app is shown: its name, its icon and the color that stands for it on the timeline.
    private struct Look {
        let name: String
        let icon: NSImage
        /// The icon's default look, kept for saving; `nil` for a look not taken from the system.
        let defaultIcon: CGImage?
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
    private static let savedIconSide = 128

    /// The size icons not from the system are given, in points, as the system gives its own.
    private static let iconSize = NSSize(width: 32, height: 32)

    private var sources = Sources.none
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

    /// Loads what the library holds of apps and takes the sources to look apps up in from now on.
    func restore(from library: Library, sources: Sources) async {
        self.sources = sources
        saved = Dictionary(((try? await library.applicationAppearances()) ?? [:]).map { ($0.key.lowercased(), $0.value) }) { first, _ in first }
        store = (try? await library.storeApplications()) ?? [:]
        recordedNames = Dictionary(((try? await library.applications()) ?? []).map { ($0.bundleID.lowercased(), $0.name) }) { first, _ in first }
        let identifiers = (try? await library.applicationIdentifiers()) ?? []
        recordedIdentifiers = Dictionary(identifiers.map { ($0.lowercased(), $0) }) { first, _ in first }
        self.library = library
        storeLookup = sources.store(library)
        // Anything looked up before this may have missed what the library holds.
        looks = [:]
        // Every recorded app is looked up once now, so each has a saved look even if it is
        // deleted before the interface ever shows it, and Apple's lookup is asked about the
        // rest at once. One app at a time, between other work.
        restoring = Task {
            for bundleID in identifiers {
                _ = look(for: bundleID)
                await Task.yield()
            }
            restoring = nil
            askStore()
        }
    }

    /// Returns once the work begun apart from the lookups has ended, and the work it began:
    /// the look up after a restore, asking Apple's lookup and saving looks.
    func settled() async {
        while let task = restoring ?? asking ?? saving { await task.value }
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
        var look: Look
        if let application = sources.installed(bundleID) ?? sources.otherDevices(bundleID) {
            let defaultIcon = application.defaultIcon ?? Self.cgImage(of: application.icon)
            look = Look(
                name: application.name, icon: application.icon, defaultIcon: defaultIcon,
                components: defaultIcon.flatMap(Self.representativeColor(of:)) ?? Self.neutralComponents
            )
            // The library keeps this look for later and decides whether it is new; the
            // copy loaded from it has done its part.
            saved[key] = nil
            unsaved.append(key)
            saveUnsavedLooks()
        } else if let appearance = saved[key], let icon = NSImage(data: appearance.icon) {
            icon.size = Self.iconSize
            look = Look(
                name: appearance.name ?? recordedNames[key] ?? store[key]?.listing?.name ?? bundleID, icon: icon,
                components: (appearance.red, appearance.green, appearance.blue)
            )
        } else {
            let listing = store[key]?.listing
            let artwork = listing?.artwork.flatMap { Self.iconImage(fromArtwork: $0, side: Self.savedIconSide) }
            let icon = artwork.map { NSImage(cgImage: $0, size: Self.iconSize) } ?? NSWorkspace.shared.icon(for: .applicationBundle)
            look = Look(
                name: recordedNames[key] ?? listing?.name ?? bundleID, icon: icon,
                components: artwork.flatMap(Self.representativeColor(of:)) ?? Self.neutralComponents
            )
            if let record = store[key], record.storefront == storeLookup?.storefront, record.expiryDate >= Date() {
                look.askStoreAfter = record.expiryDate
            } else {
                ask(about: key)
            }
        }
        looks[key] = look
        return look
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
            while !toAsk.isEmpty {
                let bundleIDs = Array(toAsk)
                toAsk.removeAll()
                let records = await storeLookup.ask(about: bundleIDs, known: store)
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
            while let key = unsaved.popLast() {
                guard let bundleID = recordedIdentifiers[key], let look = looks[key], let image = look.defaultIcon,
                      let icon = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { continue }
                let appearance = ApplicationAppearance(
                    name: look.name, icon: icon, red: look.components.red, green: look.components.green, blue: look.components.blue
                )
                try? await library.save(appearance, forApplication: bundleID)
            }
            saving = nil
        }
    }

    /// A square sRGB bitmap of `side` pixels.
    private static func bitmap(side: Int) -> CGContext? {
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
