import AppKit

/// A group of rows in a pane of Settings: a rounded plate that holds the rows, one under
/// the other with a separator between them, a header and a description above it and a
/// footer below it.
final class SettingsGroupView: NSView {
    static let cornerRadius: CGFloat = 12
    /// What the plate is filled with.
    static let plateFill = NSColor.quaternarySystemFill
    /// What the line between two rows is filled with.
    static let separatorFill = NSColor.tertiarySystemFill

    let group: SettingsPage.Group
    /// Called after a row stored a text.
    var onCommit: () -> Void = {}
    private(set) var rowViews: [SettingsRowView] = []
    private(set) var apps: SettingsAppList?
    /// The description over the plate and the footer under it, where the group has them.
    private(set) var descriptionLabel: NSTextField?
    private(set) var footerLabel: NSTextField?
    let plate = SettingsFillView(fill: SettingsGroupView.plateFill, cornerRadius: SettingsGroupView.cornerRadius)
    private let rows = NSStackView()

    /// - Parameter pageTitle: The title of the group's pane, which names a list of apps in a group without a title.
    init(group: SettingsPage.Group, pageTitle: String) {
        self.group = group
        super.init(frame: .zero)
        setAccessibilityRole(.group)
        setAccessibilityLabel(group.title)
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 0
        var constraints: [NSLayoutConstraint] = []
        var last: NSView?
        func add(_ view: NSView, inset: CGFloat, gap: CGFloat) {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            constraints += [
                view.topAnchor.constraint(equalTo: last?.bottomAnchor ?? topAnchor, constant: last == nil ? 0 : gap),
                view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
                view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            ]
            last = view
        }
        if let title = group.title {
            let header = NSTextField(wrappingLabelWithString: title)
            header.font = .preferredFont(forTextStyle: .headline)
            header.isSelectable = false
            add(header, inset: SettingsRowView.inset, gap: 0)
        }
        if let description = group.description {
            let label = Self.makeNote(description)
            descriptionLabel = label
            add(label, inset: SettingsRowView.inset, gap: 2)
        }
        add(plate, inset: 0, gap: 8)
        if let footer = group.footer {
            let label = Self.makeNote(footer)
            footerLabel = label
            add(label, inset: SettingsRowView.inset, gap: 8)
        }
        if let last { constraints.append(bottomAnchor.constraint(equalTo: last.bottomAnchor)) }

        let content: NSView
        switch group.content {
        case .rows(let declared):
            content = rows
            show(declared)
        case .loaded:
            content = rows
            // Nothing is known of its rows until they are read.
            isHidden = true
        case .apps(let list, let above):
            let apps = SettingsAppList(list: list, title: list.title ?? group.title ?? pageTitle)
            self.apps = apps
            if above.isEmpty {
                content = apps.view
            } else {
                // The rows the list belongs to, then a line, then the list, in one plate.
                show(above)
                let stack = NSStackView(views: [rows, Self.makeSeparator(), apps.view])
                stack.orientation = .vertical
                stack.alignment = .leading
                stack.spacing = 0
                NSLayoutConstraint.activate(stack.arrangedSubviews.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })
                content = stack
            }
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        plate.addSubview(content)
        constraints += [
            content.topAnchor.constraint(equalTo: plate.topAnchor), content.bottomAnchor.constraint(equalTo: plate.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: plate.leadingAnchor), content.trailingAnchor.constraint(equalTo: plate.trailingAnchor),
        ]
        NSLayoutConstraint.activate(constraints)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Reads again what the rows show, and the rows themselves where they come from data.
    func refresh() {
        rowViews.forEach { $0.refresh() }
        apps?.refresh()
    }

    /// Reads the rows of a group whose rows come from data.
    func load() async {
        switch group.content {
        case .rows, .apps:
            break
        case .loaded(let read, let empty):
            var loaded = await read()
            if loaded.isEmpty, let empty { loaded = [SettingsPage.Row(group.id + ".empty", empty)] }
            show(loaded)
            isHidden = loaded.isEmpty
        }
    }

    private func show(_ declared: [SettingsPage.Row]) {
        rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        rowViews = declared.map(SettingsRowView.init)
        for (index, view) in rowViews.enumerated() {
            if index > 0 { rows.addArrangedSubview(Self.makeSeparator()) }
            view.onCommit = { [weak self] in self?.onCommit() }
            rows.addArrangedSubview(view)
        }
        NSLayoutConstraint.activate(rows.arrangedSubviews.map { $0.widthAnchor.constraint(equalTo: rows.widthAnchor) })
    }

    /// What is said of a group over or under its plate, in the secondary colour.
    private static func makeNote(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = .secondaryLabelColor
        label.isSelectable = false
        return label
    }

    /// The line between two rows, kept away from the plate's edges as a row's content is: one
    /// point of the fill a grouped form of the system draws between its rows.
    static func makeSeparator() -> NSView {
        let line = SettingsFillView(fill: separatorFill)
        line.translatesAutoresizingMaskIntoConstraints = false
        let holder = NSView()
        holder.addSubview(line)
        NSLayoutConstraint.activate([
            holder.heightAnchor.constraint(equalToConstant: 1), line.heightAnchor.constraint(equalToConstant: 1),
            line.topAnchor.constraint(equalTo: holder.topAnchor),
            line.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: SettingsRowView.inset),
            line.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -SettingsRowView.inset),
        ])
        return holder
    }
}
