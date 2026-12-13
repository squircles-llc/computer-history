import AppKit

/// A picture in a group's plate. The example has one description, even when the views
/// that draw it would ordinarily be editable, selectable or clickable.
final class SettingsPreview: NSView {
    init(_ content: NSView, description: String? = nil) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        setAccessibilityElement(description != nil)
        if let description {
            setAccessibilityRole(.image)
            setAccessibilityLabel(String(localized: "Example: \(description)", comment: "What VoiceOver reads for an illustration in Settings. The placeholder describes the example shown, such as a search for a fictional person."))
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        setAccessibilityChildren([])
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The same desktop behind the examples as behind the timeline. The card grows with
    /// its contents in each language. Text in the glass takes its contrast from the material.
    static func card(
        _ content: NSView, on landscape: PreviewLandscape.Sky, description: String, width: CGFloat = 360,
        padding: CGFloat = 16, margin: CGFloat = 22
    ) -> SettingsPreview {
        let picture = PreviewLandscape(sky: landscape, sun: .besideCard(width: width))
        // Get Info normally offers selectable text. Its excerpts must also stay out
        // of the key-view loop when Full Keyboard Access is on.
        func makeReadOnly(_ view: NSView) {
            view.toolTip = nil
            if let field = view as? NSTextField {
                field.isSelectable = false
            } else {
                view.subviews.forEach(makeReadOnly)
            }
        }
        makeReadOnly(content)
        let glass = NSGlassEffectView()
        glass.cornerRadius = 20
        let inset = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        inset.addSubview(content)
        glass.contentView = inset
        glass.translatesAutoresizingMaskIntoConstraints = false
        picture.addSubview(glass)
        NSLayoutConstraint.activate([
            glass.centerXAnchor.constraint(equalTo: picture.centerXAnchor),
            glass.widthAnchor.constraint(equalToConstant: width),
            glass.topAnchor.constraint(equalTo: picture.topAnchor, constant: margin),
            glass.bottomAnchor.constraint(equalTo: picture.bottomAnchor, constant: -margin),
            content.leadingAnchor.constraint(equalTo: inset.leadingAnchor, constant: padding),
            content.trailingAnchor.constraint(equalTo: inset.trailingAnchor, constant: -padding),
            content.topAnchor.constraint(equalTo: inset.topAnchor, constant: padding),
            content.bottomAnchor.constraint(equalTo: inset.bottomAnchor, constant: -padding),
        ])
        return SettingsPreview(picture, description: description)
    }
}
