import AppKit

/// The head of the About pane, as System Settings, General, About begins: the app's icon, its
/// name, its version with the build, and its copyright line when the app has one.
final class SettingsAboutView: NSView {
    /// The lines under the icon, for tests.
    private(set) var lines: [String] = []

    init(strings: SettingsStrings, bundle: Bundle = .main) {
        super.init(frame: .zero)
        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        let info = bundle.localizedInfoDictionary ?? [:]
        let base = bundle.infoDictionary ?? [:]
        let version = base["CFBundleShortVersionString"] as? String ?? ""
        let build = base["CFBundleVersion"] as? String ?? ""
        let name = NSTextField(labelWithString: LocalizedText.appName)
        name.font = NSFont.preferredFont(forTextStyle: .title1).withWeight(.bold)
        let versionLabel = NSTextField(labelWithString: strings(.init("Version \(version) (\(build))", comment: "In Settings, About, under the app’s name: its version, and in parentheses its build number, as the About window of Apple’s apps gives them.")))
        versionLabel.textColor = .secondaryLabelColor
        versionLabel.isSelectable = true
        var views: [NSView] = [icon, name, versionLabel]
        let copyright = (info["NSHumanReadableCopyright"] ?? base["NSHumanReadableCopyright"]) as? String ?? ""
        if !copyright.isEmpty {
            let label = NSTextField(wrappingLabelWithString: copyright)
            label.font = .preferredFont(forTextStyle: .callout)
            label.textColor = .secondaryLabelColor
            label.alignment = .center
            views.append(label)
        }
        lines = views.compactMap { ($0 as? NSTextField)?.stringValue }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 4
        stack.setCustomSpacing(12, after: icon)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 96), icon.heightAnchor.constraint(equalToConstant: 96),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8), stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private extension NSFont {
    func withWeight(_ weight: NSFont.Weight) -> NSFont {
        NSFont(descriptor: fontDescriptor.addingAttributes([.traits: [NSFontDescriptor.TraitKey.weight: weight]]), size: pointSize) ?? self
    }
}
