import AppKit

/// Icons and representative colors of apps, looked up by bundle identifier.
///
/// An installed app is shown with its icon as the system shows it, in the icon style the
/// user chose. The color that stands for it is taken from its icon's default look, light
/// and in full color, so it does not change with the icon style or the appearance; that
/// color and the default icon are saved in the library. An app that is no longer installed
/// is shown with the look saved for it, so its recordings stay recognizable.
final class AppCatalog {
    static let shared = AppCatalog()

    /// How an app is shown: its icon and the color that stands for it on the timeline.
    private struct Look {
        let icon: NSImage
        /// The icon's default look, kept for saving; `nil` for a look loaded from the library.
        let defaultIcon: CGImage?
        let components: (red: Double, green: Double, blue: Double)
        let color: NSColor

        init(icon: NSImage, defaultIcon: CGImage? = nil, components: (red: Double, green: Double, blue: Double)) {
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

    /// Looks already worked out, kept for the life of the process.
    private var looks: [String: Look] = [:]
    /// Looks saved in the library, for the apps not yet looked up.
    private var saved: [String: ApplicationAppearance] = [:]
    private var library: Library?
    /// Installed apps looked up since their look was last handed to the library.
    private var unsaved: [String] = []
    private var isSaving = false

    /// Loads the saved looks from the library, where new ones are saved from then on.
    func restore(from library: Library) async {
        saved = (try? await library.applicationAppearances()) ?? [:]
        self.library = library
        // Anything looked up before this may have missed its saved look.
        looks = [:]
        // Every recorded app is looked up once now, so each has a saved look even if it is
        // deleted before the timeline ever shows it. One app at a time, between other work.
        Task {
            for application in (try? await library.applications()) ?? [] {
                _ = look(for: application.bundleID)
                await Task.yield()
            }
        }
    }

    func icon(for bundleID: String) -> NSImage { look(for: bundleID).icon }

    /// The name of an installed app as the system shows it; `nil` for an app this Mac does
    /// not have, such as one on the user's other devices.
    func name(for bundleID: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID), let bundle = Bundle(url: url) else { return nil }
        let name = bundle.localizedInfoDictionary?["CFBundleDisplayName"] ?? bundle.object(forInfoDictionaryKey: "CFBundleDisplayName")
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName")
        return name as? String ?? url.deletingPathExtension().lastPathComponent
    }

    /// The color that stands for the app on the timeline: the average of the pixels of its
    /// icon's default look, weighted toward the saturated ones.
    func color(for bundleID: String) -> NSColor { look(for: bundleID).color }

    private func look(for bundleID: String) -> Look {
        if let look = looks[bundleID] { return look }
        let look: Look
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            let defaultIcon = DefaultAppIcon.image(ofApplicationAt: url, side: Self.savedIconSide) ?? Self.cgImage(of: icon)
            look = Look(
                icon: icon, defaultIcon: defaultIcon,
                components: defaultIcon.flatMap(Self.representativeColor(of:)) ?? Self.neutralComponents
            )
            // The library keeps this look for later and decides whether it is new; the
            // copy loaded from it has done its part.
            saved[bundleID] = nil
            unsaved.append(bundleID)
            saveUnsavedLooks()
        } else if let appearance = saved[bundleID], let icon = NSImage(data: appearance.icon) {
            icon.size = NSSize(width: 32, height: 32)
            look = Look(icon: icon, components: (appearance.red, appearance.green, appearance.blue))
        } else {
            look = Look(icon: NSWorkspace.shared.icon(for: .applicationBundle), components: Self.neutralComponents)
        }
        looks[bundleID] = look
        return look
    }

    /// Hands the looks of the apps in `unsaved` to the library, one at a time and apart
    /// from the lookup that found them: lookups happen while drawing, and encoding an icon
    /// has no place there.
    private func saveUnsavedLooks() {
        guard let library, !isSaving else { return }
        isSaving = true
        Task {
            while let bundleID = unsaved.popLast() {
                guard let image = looks[bundleID]?.defaultIcon, let look = looks[bundleID],
                      let icon = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { continue }
                let appearance = ApplicationAppearance(
                    icon: icon, red: look.components.red, green: look.components.green, blue: look.components.blue
                )
                try? await library.save(appearance, forApplication: bundleID)
            }
            isSaving = false
        }
    }

    /// A square sRGB bitmap of `side` pixels.
    private static func bitmap(side: Int) -> CGContext? {
        CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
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
