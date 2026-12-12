import AppKit
import Testing
@testable import App

/// What a scroll through the list of apps to exclude costs the main thread, with this Mac's
/// apps and icons: for each frame of a scroll by `EXCLUDE_MEASUREMENT_STEP` points, from the
/// moment the list is read, while the icons are still being drawn: the scroll, AppKit's layout, the display and the commit. Prints
/// the median, the 90th percentile, the largest and the frames over one display refresh at
/// 120 Hz and at 60 Hz. It measures and does not judge, so it runs only when asked. Run it in
/// a Release build. A second test scrolls a bare table whose rows hold one control each, to
/// tell what the control costs from what the list costs.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["EXCLUDE_MEASUREMENT_STEP"] != nil), .liveSystem, .temporaryFolder)
struct ExcludeAppsScrollCostTests {
    private static func milliseconds(_ body: () -> Void) -> Double {
        let start = ContinuousClock.now
        body()
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
    }

    @Test func aScrollThroughTheList() async throws {
        let step = Double(ProcessInfo.processInfo.environment["EXCLUDE_MEASUREMENT_STEP"] ?? "") ?? 16
        let folder = TemporaryFolder.current.appending(path: "ExcludeCost-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: folder.appending(path: "Library")))
        let catalog = AppCatalog()
        await catalog.restore(from: library, sources: .real)
        let services = AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "ExcludeCost-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: .test()
        )
        let (pane, window) = settingsPane(.screen, services: services, apps: catalog)
        defer { window.close() }
        await pane.loaded()
        let table = try #require(pane.groupViews.compactMap(\.applications).first).tableView
        let clip = try #require(table.enclosingScrollView?.contentView)
        try await Self.scroll(table, in: window, by: step, named: "EXCLUDE rows \(table.numberOfRows)")
    }

    /// Scrolls a view through its scroll view, one frame each turn of the main run loop, so
    /// that what is drawn meanwhile arrives as it does on screen, and prints what the frames cost.
    private static func scroll(_ document: NSView, in window: NSWindow, by step: Double, named name: String) async throws {
        let scrollView = try #require(document.enclosingScrollView)
        let clip = scrollView.contentView
        var costs: [Double] = []
        var y = 0.0
        while y < document.bounds.height - clip.bounds.height {
            y += step
            costs.append(milliseconds {
                clip.scroll(to: NSPoint(x: 0, y: y))
                scrollView.reflectScrolledClipView(clip)
                window.contentView?.layoutSubtreeIfNeeded()
                window.contentView?.displayIfNeeded()
                CATransaction.flush()
            })
            try await Task.sleep(for: .milliseconds(8))
        }
        let sorted = costs.sorted()
        print(String(
            format: "%@, %d frames of %.0f pt, median %.2f ms, p90 %.2f, max %.2f, over 8.33 ms: %d, over 16.7 ms: %d",
            name, costs.count, step, sorted[sorted.count / 2], sorted[sorted.count * 9 / 10], sorted.last ?? 0,
            costs.filter { $0 > 8.33 }.count, costs.filter { $0 > 16.7 }.count
        ))
    }

    /// What the control of a row costs by itself: the same scroll through a bare table of 134
    /// rows as high as the list's, each a label with nothing, a checkbox or a switch beside it.
    @Test(arguments: BareControl.allCases) func aScrollThroughABareTable(of control: BareControl) async throws {
        let step = Double(ProcessInfo.processInfo.environment["EXCLUDE_MEASUREMENT_STEP"] ?? "") ?? 16
        let source = BareTable(control: control)
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: BareTable.cell))
        table.headerView = nil
        table.rowHeight = SettingsRowView.minimumHeight
        table.style = .plain
        table.dataSource = source
        table.delegate = source
        let scrollView = NSScrollView()
        scrollView.documentView = table
        let controller = NSViewController()
        controller.view = scrollView
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: SettingsWindowController.detailWidth, height: 600))
        window.contentView?.layoutSubtreeIfNeeded()
        try await Self.scroll(table, in: window, by: step, named: "BARE \(control.rawValue)")
    }

    enum BareControl: String, CaseIterable, Sendable {
        case none, checkbox, miniSwitch, regularSwitch
    }

    private final class BareTable: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        static let cell = NSUserInterfaceItemIdentifier("bare")
        private let control: BareControl

        init(control: BareControl) { self.control = control }

        func numberOfRows(in tableView: NSTableView) -> Int { 134 }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let cell = tableView.makeView(withIdentifier: Self.cell, owner: nil) as? NSTableCellView ?? {
                let cell = NSTableCellView()
                cell.identifier = Self.cell
                let label = NSTextField(labelWithString: "")
                let views: [NSView]
                switch control {
                case .none: views = [label]
                case .checkbox: views = [label, NSButton(checkboxWithTitle: "", target: nil, action: nil)]
                case .miniSwitch, .regularSwitch:
                    let toggle = NSSwitch()
                    toggle.controlSize = control == .miniSwitch ? .mini : .regular
                    views = [label, toggle]
                }
                for view in views {
                    view.translatesAutoresizingMaskIntoConstraints = false
                    cell.addSubview(view)
                    view.centerYAnchor.constraint(equalTo: cell.centerYAnchor).isActive = true
                }
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12).isActive = true
                views.last?.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: views.count > 1 ? -12 : -200).isActive = true
                cell.textField = label
                return cell
            }()
            cell.textField?.stringValue = "App \(row)"
            return cell
        }
    }
}
