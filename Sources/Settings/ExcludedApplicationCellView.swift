import AppKit

/// The control of a row that excludes its app, and the side of the row it is on. This is
/// the one place that chooses them.
@MainActor
private struct ExclusionControl {
    let view: NSControl
    let isLeading: Bool
    let isOn: () -> Bool
    let setOn: (Bool) -> Void

    static func make() -> ExclusionControl {
        let toggle = NSSwitch()
        toggle.controlSize = .mini
        return ExclusionControl(view: toggle, isLeading: false, isOn: { toggle.state == .on }, setOn: { toggle.state = $0 ? .on : .off })
    }
}

/// A row of the list of apps to exclude: the app's icon, its name and the control that
/// excludes it.
final class ExcludedApplicationCellView: SettingsListCellView {
    static let identifier = NSUserInterfaceItemIdentifier("excludedApplication")

    /// Called with the new state when the user turns the control.
    var onChange: (Bool) -> Void = { _ in }
    private let control = ExclusionControl.make()

    init(iconPoints: CGFloat) {
        super.init(
            identifier: Self.identifier, iconPoints: iconPoints, leading: control.isLeading ? control.view : nil, trailing: control.isLeading ? nil : control.view
        )
        control.view.target = self
        control.view.action = #selector(controlDidChange)
    }

    /// Whether the row shows its app as excluded.
    var isExcluded: Bool {
        get { control.isOn() }
        set { control.setOn(newValue) }
    }

    /// The control that excludes the app.
    var exclusionControl: NSControl { control.view }

    override func show(name: String, matches: [Range<String.Index>] = []) {
        super.show(name: name, matches: matches)
        control.view.setAccessibilityLabel(name)
    }

    @objc private func controlDidChange() { onChange(isExcluded) }
}
