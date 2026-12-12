import AppKit
import SwiftUI
import Testing
@testable import App

/// The one layout of a row of Settings where the row shows a state or takes a text, and the
/// plate and the line between rows measured against a grouped form of the system.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct SettingsRowViewTests {
    /// The state of each row stands in one line at the row's own trailing edge, as System
    /// Settings draws it: the value, then the buttons, hugging the edge; no column is shared
    /// across rows, and the title and the note take the rest of the width.
    @Test func eachStateHugsItsRowsTrailingEdgeAndNeverWraps() async throws {
        var system = SystemSources.test()
        let states: [Permission: PermissionState] = [.accessibility: .refused, .microphone: .notDecided, .fullDiskAccess: .refused, .notifications: .limited]
        system.permissions.state = { states[$0] ?? .allowed }
        let directory = TemporaryFolder.current.appending(path: "SettingsRowViewTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "SettingsRowViewTests-\(UUID().uuidString)")))
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        // Each permission's row, on the page of what needs it.
        var rows: [SettingsRowView] = []
        var windows: [NSWindow] = []
        defer { windows.forEach { $0.close() } }
        for permission in Permission.allCases {
            let place = SettingsCatalog.destination(of: permission)
            let (pane, window) = settingsPane(place.page, services: services)
            windows.append(window)
            pane.viewWillAppear()
            pane.view.layoutSubtreeIfNeeded()
            rows.append(try #require(pane.rowView(place.row ?? "")))
        }
        #expect(rows.map(\.valueText) == ["Allowed", "Not Allowed", "Not Asked", "Allowed", "Not Allowed", "Allowed", "Allowed"])
        // A button only where it does something: what is not allowed is allowed with it.
        #expect(rows.map { $0.actionButtons.filter { !$0.isHidden }.map(\.title) } == [[], ["Allow…"], ["Allow…"], [], ["Allow…"], [], ["Options…"]])
        let line = NSFont.systemFont(ofSize: NSFont.systemFontSize).boundingRectForFont.height
        for row in rows {
            let controls = try #require(row.controls)
            let stack = controls.frame
            // One line, at the middle of the title's line.
            #expect(row.valueFrame.height <= line && abs(row.valueFrame.midY - (row.bounds.maxY - SettingsRowView.minimumHeight / 2)) <= 1.5, "\(row.row.id)")
            // The stack ends at the row's content edge and is as wide as what it shows, so
            // its last part, a button or the value, stands at that edge.
            #expect(abs(stack.maxX - (row.bounds.maxX - SettingsRowView.inset)) <= 0.5, "\(row.row.id)")
            #expect(abs(stack.width - controls.fittingSize.width) <= 0.5, "\(row.row.id)")
            let last = try #require(controls.arrangedSubviews.last { !$0.isHidden })
            #expect(abs(row.convert(last.alignmentRect(forFrame: last.frame), from: controls).maxX - stack.maxX) <= 0.5, "\(row.row.id)")
            // Nothing between the text and the stack: the text ends where the stack's own
            // margin begins, or before it only where it is shorter than the room.
            #expect(row.titleFrame.maxX <= stack.minX - 8 + 0.5 && row.noteFrame.maxX <= stack.minX - 8 + 0.5, "\(row.row.id)")
        }
        // A note that wraps uses the room up to its own row's stack.
        let longest = try #require(rows.max { $0.noteFrame.height < $1.noteFrame.height })
        let longestStack = try #require(longest.controls).frame
        #expect(longest.noteFrame.maxX > longestStack.minX - 8 - 60)
        // Every note is one or two lines.
        let noteLine = NSLayoutManager().defaultLineHeight(for: .preferredFont(forTextStyle: .subheadline))
        for row in rows { #expect(row.noteFrame.height <= 2 * noteLine + 1, "\(row.row.id)") }

    }

    @Test func aSecondSaveCanRestoreTheFirstNameWhileTheFirstSaveWaits() async throws {
        let first = TestSuspension(), last = TestSuspension()
        defer { first.release(); last.release() }
        var writes: [String] = []
        let row = SettingsRowView(row: SettingsPage.Row("devices.1", "iPhone", control: .textField(value: "Home", placeholder: "Name") { name in
            writes.append(name)
            if name == "Work" { await first.suspendOnce() } else { await last.suspendOnce() }
            return nil
        }))
        let field = try #require(row.field)
        let end = Notification(name: NSControl.textDidEndEditingNotification, object: field)
        field.stringValue = "Work"
        row.controlTextDidEndEditing(end)
        let a = try #require(row.saving)
        try await first.waitForArrival(during: a)
        field.stringValue = "Home"
        row.controlTextDidEndEditing(end)
        let b = try #require(row.saving)
        first.release()
        try await last.waitForArrival(during: b)
        #expect(row.saving == b && writes == ["Work", "Home"])
        last.release()
        await b.value
        #expect(row.saving == nil)
    }

    /// A text the user gives stands at the trailing edge as a value does, without a box, as
    /// wide as its text, and is edited in place.
    @Test func aTextTheUserGivesLooksLikeAValueUntilItIsEdited() async throws {
        actor Stored { var text: String?; func set(_ new: String) { text = new } }
        let stored = Stored()
        let declared = SettingsPage.Row("devices.1", "iPhone", note: "Build 24C65", control: .textField(value: "Laptop", placeholder: "Name") { await stored.set($0); return nil })
        let row = SettingsRowView(row: declared)
        let holder = Self.hold(row)
        let field = try #require(row.field)
        #expect(!field.isBordered && !field.isBezeled && !field.drawsBackground && field.isEditable && field.alignment == .right && field.focusRingType == .exterior)
        #expect(field.textColor == .controlTextColor && field.font == .systemFont(ofSize: NSFont.systemFontSize))
        // The field's frame in the row.
        var frame: NSRect { row.convert(field.alignmentRect(forFrame: field.frame), from: field.superview) }
        let width = frame.width
        let text = ("Laptop" as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]).width
        #expect(width >= text && width <= text + 8)
        #expect(abs(frame.maxX - (row.bounds.maxX - SettingsRowView.inset)) <= 0.5)
        #expect(abs(frame.midY - (row.bounds.maxY - SettingsRowView.minimumHeight / 2)) <= 1.5)

        // The field follows its text, up to half the row.
        field.stringValue = "The laptop on the desk in the study"
        row.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        holder.layoutSubtreeIfNeeded()
        #expect(frame.width > width + 100 && abs(frame.maxX - (row.bounds.maxX - SettingsRowView.inset)) <= 0.5)
        field.stringValue = String(repeating: "A long name ", count: 12)
        row.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        holder.layoutSubtreeIfNeeded()
        #expect(frame.width <= 250.5 && row.titleFrame.maxX <= frame.minX)

        // Escape puts the stored text back; ending the editing stores what was typed.
        #expect(row.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(field.stringValue == "Laptop")
        #expect(!row.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        field.stringValue = " Desk "
        row.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        while await stored.text != "Desk" { await Task.yield() }

        // Without a name the field shows its placeholder, and is as wide as it.
        let empty = SettingsRowView(row: SettingsPage.Row("devices.2", "iPhone", control: .textField(value: "", placeholder: "Name") { _ in nil }))
        _ = Self.hold(empty)
        let emptyField = try #require(empty.field)
        #expect(emptyField.stringValue.isEmpty && emptyField.placeholderString == "Name" && emptyField.frame.width >= 40 && emptyField.frame.width < 60)
    }

    /// Every state keeps the system form's gap between its status and its first button, and
    /// between buttons; only a symbol and the value it qualifies stand closer.
    @Test func everyStateKeepsTheFormsGapBeforeItsButtons() throws {
        let action = SettingsPage.Action(title: "Resume") { _ in }, cancel = SettingsPage.Action(title: "Cancel") { _ in }
        let reason = SettingsPage.Reason(label: "Download Paused", text: "Waiting for the network.")
        let states: [(String, SettingsPage.State, [CGFloat])] = [
            ("size", SettingsPage.State(value: "2.1 GB", actions: [action]), [SettingsRowView.controlGap]),
            ("ring", SettingsPage.State(progress: .circle(0.4), actions: [cancel]), [SettingsRowView.controlGap]),
            ("paused", SettingsPage.State(progress: .paused(0.4), reason: reason, actions: [action, cancel]), [SettingsRowView.controlGap, SettingsRowView.controlGap]),
            ("failed", SettingsPage.State(symbol: ("exclamationmark.triangle.fill", nil), reason: reason, actions: [action]), [SettingsRowView.controlGap]),
            ("symbolValue", SettingsPage.State(symbol: ("exclamationmark.triangle.fill", nil), value: "Not Allowed", actions: [action]), [SettingsRowView.symbolGap, SettingsRowView.controlGap]),
            ("spinner", SettingsPage.State(progress: .spinning(label: "Preparing"), actions: [SettingsPage.Action(title: "Delete…", isEnabled: false) { _ in }]), [SettingsRowView.controlGap]),
        ]
        for (name, state, gaps) in states {
            let row = SettingsRowView(row: SettingsPage.Row("search.\(name)", "Model", control: .state { state }))
            let holder = Self.hold(row)
            row.refresh()
            holder.layoutSubtreeIfNeeded()
            let controls = try #require(row.controls)
            // By what each control draws (its alignment rectangle): a label's frame has room around its text.
            let shown = controls.arrangedSubviews.filter { !$0.isHidden }.map { $0.alignmentRect(forFrame: $0.frame) }.sorted { $0.minX < $1.minX }
            let measured = zip(shown, shown.dropFirst()).map { $1.minX - $0.maxX }
            #expect(measured.count == gaps.count && zip(measured, gaps).allSatisfy { abs($0 - $1) <= 0.5 }, "\(name): \(measured)")
        }
    }

    /// Lays a row out 500 points wide, as a group holds it.
    private static func hold(_ row: SettingsRowView) -> NSView {
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 200))
        row.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: holder.leadingAnchor), row.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            row.topAnchor.constraint(equalTo: holder.topAnchor),
        ])
        holder.layoutSubtreeIfNeeded()
        return holder
    }

    private struct FormOfTwoRows: View {
        var body: some View {
            Form {
                LabeledContent("First", value: "One")
                LabeledContent("Second", value: "Two")
            }
            .formStyle(.grouped)
            .frame(width: 500, height: 140)
        }
    }

    /// The plate of a group and the line between two rows are those of a grouped form of
    /// the system, drawn here: the plate's fill and corners, the line's thickness, fill and
    /// distance from the plate's edges, in the light and in the dark.
    @Test(.timeLimit(.minutes(1)), arguments: [NSAppearance.Name.aqua, .darkAqua]) func thePlateAndTheLineBetweenRowsAreAGroupedFormsOwn(appearanceName: NSAppearance.Name) async throws {
        let appearance = try #require(NSAppearance(named: appearanceName))
        let host = NSHostingView(rootView: FormOfTwoRows())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 140), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = appearance
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let scale = 2
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 500 * scale, pixelsHigh: 140 * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = host.bounds.size
        func pixel(_ x: Int, _ y: Int) -> Int {
            var parts = [Int](repeating: 0, count: 4)
            bitmap.getPixel(&parts, atX: x, y: y)
            return parts[0]
        }
        // Down the middle: the background, the plate, the line, the plate, the background.
        let middle = 250 * scale
        var runs: [(start: Int, value: Int)] = []
        // The form draws its plate once SwiftUI has updated it, after a turn of the run loop.
        while runs.count != 5 {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            runs = []
            for y in 0..<bitmap.pixelsHigh where runs.last?.value != pixel(middle, y) { runs.append((y, pixel(middle, y))) }
            if runs.count != 5 { await Task.yield() }
        }
        try #require(runs.count == 5, "\(runs)")
        let (background, plate, line) = (runs[0].value, runs[1].value, runs[2].value)
        #expect(runs[3].value == plate && runs[4].value == background)
        let lineRow = runs[2].start
        let plateStart = try #require((0..<bitmap.pixelsWide).first { pixel($0, lineRow - 2) != background })
        let lineStart = try #require((0..<bitmap.pixelsWide).first { pixel($0, lineRow) == line })
        let lineEnd = try #require((0..<bitmap.pixelsWide).last { pixel($0, lineRow) == line })
        let plateEnd = try #require((0..<bitmap.pixelsWide).last { pixel($0, lineRow - 2) != background })

        // The line: one point thick, as far from the plate's edges as a row's content.
        #expect(runs[3].start - runs[2].start == scale)
        #expect(lineStart - plateStart == Int(SettingsRowView.inset) * scale && plateEnd - lineEnd == Int(SettingsRowView.inset) * scale)
        // The fills: this app's colours over the form's background give the form's pixels, to
        // within the rounding of one colour.
        func over(_ colour: NSColor, _ below: Double) -> Double {
            var result = below
            appearance.performAsCurrentDrawingAppearance {
                let fill = colour.usingColorSpace(.deviceRGB) ?? colour
                result = Double(fill.redComponent) * 255 * Double(fill.alphaComponent) + below * (1 - Double(fill.alphaComponent))
            }
            return result
        }
        let ownPlate = over(SettingsGroupView.plateFill, Double(background))
        #expect(abs(ownPlate - Double(plate)) <= 1.5, "plate \(ownPlate) and the form's \(plate)")
        let ownLine = over(SettingsGroupView.separatorFill, Double(plate))
        #expect(abs(ownLine - Double(line)) <= 1.5, "line \(ownLine) and the form's \(line)")
        // AppKit's separator is not the form's line.
        let separator = over(.separatorColor, Double(plate))
        #expect(abs(separator - Double(line)) > 3, "separator \(separator) and the form's \(line)")
        // The corner: the plate begins where a corner of this app's radius does, on the rows of pixels under its top.
        let top = runs[1].start
        for (down, inset) in [(4, 5.0), (8, 2.8), (16, 0.6), (24, 0)] {
            let first = try #require((0..<bitmap.pixelsWide).first { pixel($0, top + down) != background })
            #expect(abs(Double(first - plateStart) / Double(scale) - inset) <= 0.75, "\(down) px down: \(Double(first - plateStart) / Double(scale))")
        }
        #expect(SettingsGroupView.cornerRadius == 12)
    }
}
