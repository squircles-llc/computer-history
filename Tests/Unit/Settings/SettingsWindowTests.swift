import AppKit
import Synchronization
import Testing
@testable import App

/// The Settings window: what it declares, what its search finds, the panes it makes, and
/// where Back and Forward lead.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct SettingsWindowTests {
    /// The apps the window knows: those a test gives `makeServices`.
    private let apps = AppCatalog()

    private func makeServices(applications: [AppCatalog.Application] = [.init(bundleID: "com.example.notes", name: "Notes"), .init(bundleID: "com.example.cafe", name: "Café")]) async throws -> AppServices {
        let folder = TemporaryFolder.current.appending(path: "Settings-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: folder.appending(path: "Library")))
        var system = SystemSources.test()
        system.applications.installedApplications = { applications }
        await apps.restore(from: library, sources: system.applications)
        return await AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "SettingsWindowTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: system
        )
    }

    @Test func everyRowHasItsOwnIdentifierAndCanBeFound() async throws {
        let catalog = SettingsCatalog(services: try await makeServices(), apps: apps)
        #expect(catalog.pages.map(\.id) == SettingsPage.ID.allCases)
        let entries = catalog.entries + (await catalog.loadedEntries())
        let destinations = entries.map(\.destination)
        // Each row is one place, and each app that is not excluded is the command that excludes it.
        #expect(Set(destinations).count == destinations.count)
        let index = SettingsSearchIndex(entries: entries, locale: catalog.strings.locale)
        for entry in entries {
            #expect(index.results(for: entry.title, limit: .max).contains { $0.destination == entry.destination }, "\(entry.title)")
        }
        // Every row declared is an entry, and every group has its own identifier.
        for page in catalog.pages {
            #expect(Set(page.groups.map(\.id)).count == page.groups.count)
            for group in page.groups {
                guard case .rows(let rows) = group.content else { continue }
                for row in rows where row.isSearchable { #expect(destinations.contains(SettingsDestination(page.id, row: row.id))) }
            }
        }
    }

    @Test func rowsFromDataAreFoundOnceTheyAreRead() async throws {
        let controller = SettingsWindowController(services: try await makeServices(), apps: apps)
        defer { controller.close() }
        await controller.indexed()
        let index = controller.sidebar.index
        // An app that is not excluded leads to the list it can be added to.
        #expect(index.results(for: "cafe").map(\.destination) == [SettingsDestination(.general, row: "general.excludedApps.add:com.example.cafe")])
        #expect(index.results(for: "microphone").first?.destination == SettingsDestination(.audio, row: "audio.permissions.\(Permission.microphone.rawValue)"))
        #expect(index.results(for: "shortcut").first?.destination == SettingsDestination(.shortcuts))
    }

    @Test func searchFollowsAdviceWhenNotificationAccessChanges() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Settings-\(UUID().uuidString)")))
        var system = SystemSources.test()
        let decisions = TestPermissions()
        system.permissions.state = { decisions[$0] }
        let services = await AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "SettingsWindowTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: system
        )
        let controller = SettingsWindowController(services: services, apps: apps)
        defer { controller.close() }
        func findsAdvice() -> Bool {
            controller.sidebar.index.results(for: "desktop").contains { $0.destination == SettingsCatalog.destination(of: .notifications) }
        }
        await controller.indexed()
        #expect(!findsAdvice())
        decisions[.notifications] = .limited
        await services.permissions.check().value
        await controller.indexed()
        #expect(findsAdvice())
        decisions[.notifications] = .allowed
        await services.permissions.check().value
        await controller.indexed()
        #expect(!findsAdvice())
    }

    @Test func aPaneIsMadeWhenItIsFirstOpened() async throws {
        let controller = SettingsWindowController(services: try await makeServices(), apps: apps)
        defer { controller.close() }
        #expect(controller.madePages == [.general])
        #expect(controller.window?.title == "General")
        controller.open(SettingsDestination(.audio))
        #expect(controller.madePages == [.general, .audio])
        #expect(controller.window?.title == "Audio")
        #expect(controller.sidebar.currentPage == .audio)
    }

    @Test func backAndForwardLeadThroughThePlacesOpened() async throws {
        let controller = SettingsWindowController(services: try await makeServices(), apps: apps)
        defer { controller.close() }
        let back = NSMenuItem(title: "Back", action: #selector(SettingsWindowController.goBack(_:)), keyEquivalent: "[")
        let forward = NSMenuItem(title: "Forward", action: #selector(SettingsWindowController.goForward(_:)), keyEquivalent: "]")
        #expect(!controller.validateUserInterfaceItem(back) && !controller.validateUserInterfaceItem(forward))
        controller.open(SettingsDestination(.general, row: "general.storage.retention"), title: "Retention Period")
        // The command that adds an app opens its sheet once: Back and Forward lead to its list.
        controller.open(SettingsDestination(.general, row: "general.excludedApps.add:com.example.notes"))
        controller.open(SettingsDestination(.shortcuts))
        #expect(controller.validateUserInterfaceItem(back) && !controller.validateUserInterfaceItem(forward))
        controller.goBack(nil)
        #expect(controller.destination == SettingsDestination(.general, row: "general.excludedApps"))
        controller.goBack(nil)
        #expect(controller.destination == SettingsDestination(.general, row: "general.storage.retention"))
        #expect(controller.window?.title == "General")
        controller.goBack(nil)
        #expect(controller.destination == SettingsDestination(.general))
        #expect(!controller.validateUserInterfaceItem(back) && controller.validateUserInterfaceItem(forward))
        controller.goForward(nil)
        controller.goForward(nil)
        controller.goForward(nil)
        #expect(controller.destination == SettingsDestination(.shortcuts))
        // The menu's commands reach the window's controller through the responder chain.
        #expect(controller.window?.nextResponder === controller || controller.window?.windowController === controller)
    }

    @Test func aboutShowsTheVersionAndOpensTheAcknowledgments() async throws {
        let controller = SettingsWindowController(services: try await makeServices(), apps: apps)
        defer { controller.close() }
        controller.open(SettingsDestination(.about))
        let about = try #require(controller.detailController as? SettingsPageViewController)
        let header = try #require(about.view.descendants(ofType: SettingsAboutView.self).first)
        let version = try #require(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        let build = try #require(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        let copyright = try #require(Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String)
        #expect(copyright.contains("Squircles LLC"))
        #expect(header.lines == [LocalizedText.appName, "Version \(version) (\(build))", copyright])

        let row = try #require(about.rowView("about.acknowledgments"))
        try #require(row.accessibilityPerformPress())
        #expect(controller.destination == SettingsDestination(.about, subpage: .acknowledgments))
        #expect(controller.window?.title == "Acknowledgments")
        let list = try #require(controller.detailController as? SettingsPageViewController)
        let package = try #require(list.rowViews.first { $0.row.title == "tantivy" })
        try #require(package.accessibilityPerformPress())
        #expect(controller.window?.title == "tantivy")
        #expect(controller.sidebar.currentPage == .about)
        controller.goBack(nil)
        #expect(controller.window?.title == "Acknowledgments")
        controller.goBack(nil)
        #expect(controller.window?.title == "About")
        controller.goForward(nil)
        #expect(controller.destination == SettingsDestination(.about, subpage: .acknowledgments))
    }

    @Test func searchLeadsToAnIncludedPackageAndFindSearchesItsLicence() async throws {
        let controller = SettingsWindowController(services: try await makeServices(), apps: apps)
        defer { controller.close() }
        await controller.indexed()
        let catalog = try #require(controller.catalog.acknowledgments)
        let parent = try #require(catalog.taken.first { $0.name == "tantivy" })
        let package = try #require(catalog.included(in: parent).first { $0.name == "unicode-ident" })
        let result = try #require(controller.sidebar.index.results(for: package.name).first)
        #expect(result.place == ["About", parent.name])
        #expect(result.destination == SettingsDestination(.about, row: "about.component.\(package.id)", subpage: .component(parent.id)))
        controller.open(result.destination)
        let included = try #require(controller.detailController as? SettingsPageViewController)
        let row = try #require(included.rowView("about.component.\(package.id)"))
        try #require(row.accessibilityPerformPress())
        #expect(controller.destination == SettingsDestination(.about, subpage: .component(package.id)))
        let window = try #require(controller.window)
        let licenses = catalog.licenses(of: package)
        try #require(licenses.count == 2)
        for license in licenses {
            let component = try #require(controller.detailController as? SettingsPageViewController)
            let link = try #require(component.rowView("about.component.\(package.id).license.\(license.id)"))
            #expect(link.row.title == license.name)
            try #require(link.accessibilityPerformPress())
            #expect(controller.destination == SettingsDestination(.about, subpage: .license(component: package.id, license: license.id)))
            #expect(window.title == license.name)
            let text = try #require((controller.detailController as? AcknowledgmentsLicenseViewController)?.textView)
            #expect(text.isSelectable && !text.isEditable)
            let scroll = try #require(text.enclosingScrollView)
            #expect(!scroll.isFindBarVisible)
            controller.focusSearch(nil)
            #expect(scroll.isFindBarVisible)
            controller.goBack(nil)
            #expect(window.title == package.name)
            controller.focusSearch(nil)
            let editor = try #require(controller.sidebar.searchField.currentEditor())
            #expect(window.firstResponder === editor)
        }
    }

    /// Search follows a change of what it finds: an app put on a list is found as its row,
    /// no longer as the command that adds it.
    @Test func searchFollowsTheRowsThatComeFromData() async throws {
        let services = try await makeServices()
        let controller = SettingsWindowController(services: services, apps: apps)
        defer { controller.close() }
        await controller.indexed()
        let add = SettingsDestination(.general, row: "general.excludedApps.add:com.example.notes")
        #expect(controller.sidebar.index.results(for: "notes").map(\.destination) == [add])
        services.preferences.excludedBundleIDs = ["com.example.notes"]
        await controller.indexed()
        #expect(controller.sidebar.index.results(for: "notes").map(\.destination) == [SettingsDestination(.general, row: "general.excludedApps.com.example.notes")])
    }

    @Test func theWordsTypedListWhatTheyFindAndReturnOpensIt() async throws {
        let controller = SettingsWindowController(services: try await makeServices(), apps: apps)
        defer { controller.close() }
        await controller.indexed()
        // Return opens the result's pane from another one.
        controller.open(SettingsDestination(.shortcuts))
        let sidebar = controller.sidebar
        sidebar.loadViewIfNeeded()
        #expect(sidebar.results == nil)
        type("retntion", into: sidebar)
        #expect(sidebar.results?.map(\.title) == ["Retention Period"])
        let editor = NSTextView()
        #expect(sidebar.control(sidebar.searchField, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(controller.destination == SettingsDestination(.general, row: "general.storage.retention") && controller.window?.title == "General")

        type("zzz", into: sidebar)
        #expect(sidebar.results?.isEmpty == true)
        // The list then says so in its one row, which is not a place to open.
        #expect(sidebar.tableView.numberOfRows == 1 && !sidebar.tableView(sidebar.tableView, shouldSelectRow: 0))
        type("", into: sidebar)
        #expect(sidebar.results == nil)
    }

    private func type(_ words: String, into sidebar: SettingsSidebarViewController) {
        sidebar.searchField.stringValue = words
        sidebar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: sidebar.searchField))
    }

    /// The results of the search in the sidebar at its width, each row's frame and the
    /// frames of its title and place in the list's coordinates.
    private func resultFrames(for words: String, in controller: SettingsWindowController) throws -> [(row: NSRect, title: NSRect, place: NSRect?, needed: CGFloat, text: String)] {
        let sidebar = controller.sidebar
        type(words, into: sidebar)
        let table = sidebar.tableView
        try #require(controller.window).layoutIfNeeded()
        #expect(abs(table.frame.width - SettingsWindowController.sidebarWidth) < 40)
        return try (0..<table.numberOfRows).map { row in
            let cell = try #require(table.view(atColumn: 0, row: row, makeIfNecessary: true) as? SettingsSidebarCellView)
            cell.layoutSubtreeIfNeeded()
            let title = try #require(cell.textField)
            let place = cell.placeField
            // The height the whole title takes at the width it has.
            let needed = try #require(title.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: title.bounds.width, height: 10_000)).height
            #expect(cell.bounds.insetBy(dx: -0.5, dy: -0.5).contains(title.convert(title.bounds, to: cell)), "\(title.stringValue)")
            return (table.rect(ofRow: row), title.convert(title.bounds, to: table), place.isHidden ? nil : place.convert(place.bounds, to: table), needed, title.stringValue)
        }
    }

    @Test(arguments: [false, true]) func aResultShowsItsWholeTitleAndOneLineOfPlaceAndNoRowCoversAnother(isRightToLeft: Bool) async throws {
        let long = "An Application Whose Name Goes On And On Far Past The Width Of Any Sidebar"
        let services = try await makeServices(applications: [.init(bundleID: "com.example.long", name: long), .init(bundleID: "com.example.notes", name: "Notes")])
        let strings: SettingsStrings = isRightToLeft ? .rightToLeft : .accented
        let controller = SettingsWindowController(services: services, strings: strings, apps: apps)
        defer { controller.close() }
        if isRightToLeft { controller.window?.contentView?.userInterfaceLayoutDirection = .rightToLeft }
        await controller.indexed()
        controller.sidebar.loadViewIfNeeded()
        // The longest title of the catalog, in words twice as long as the app's own, at the sidebar's one width.
        let longest = try #require(controller.catalog.entries.map(\.title).max { $0.count < $1.count })
        var wrapped = 0
        // The name of a pane finds the pane and every row in it; the long name, its app.
        for words in [strings("Permissions"), strings("General"), strings("Storage"), longest, "application", "e"] {
            let frames = try resultFrames(for: words, in: controller)
            #expect(!frames.isEmpty, "\(words)")
            for (index, frame) in frames.enumerated() {
                #expect(frame.needed <= frame.title.height + 0.5, "\(frame.text) is cut")
                if frame.title.height > 24 { wrapped += 1 }
                #expect(frame.row.insetBy(dx: -0.5, dy: -0.5).contains(frame.title))
                if let place = frame.place {
                    #expect(frame.row.insetBy(dx: -0.5, dy: -0.5).contains(place))
                    #expect(!place.insetBy(dx: 0, dy: 0.5).intersects(frame.title), "\(words) \(index)")
                }
                if index > 0 { #expect(frame.row.minY >= frames[index - 1].row.maxY - 0.5, "\(words) \(index)") }
            }
            if words == longest { #expect(frames.first?.text == longest) }
        }
        // Some titles did need a second line, so the check above saw them.
        #expect(wrapped > 0)
    }

    @Test func noResultTitleIsASentenceACommandOrAPath() async throws {
        let catalog = SettingsCatalog(services: try await makeServices(), apps: apps)
        for entry in catalog.entries + (await catalog.loadedEntries()) {
            #expect(!entry.title.hasSuffix(".") && !entry.title.contains("/"), "\(entry.title)")
            #expect(entry.title.split(separator: " ").count <= 5, "\(entry.title)")
        }
        let index = SettingsSearchIndex(entries: catalog.entries, locale: catalog.strings.locale)
        // A row whose label is a sentence or a value is found by its search title and by the label's words.
        #expect(index.results(for: "mcp server").first?.title == "MCP Server Command")
        #expect(index.results(for: "paused for an hour").first?.title == "Pause Reminder")
        #expect(index.results(for: "control option scroll").first?.title == "Open with Scroll")
        // What only informs is not a result; its pane is found by its words.
        #expect(index.results(for: "never leave this Mac").isEmpty)
        #expect(index.results(for: "cloud").isEmpty)
        #expect(index.results(for: AgentServer.command()).isEmpty)
    }

    @Test(arguments: [false, true]) func everyRowIsFoundByItsOwnWordsInAnotherLanguage(isRightToLeft: Bool) async throws {
        let strings: SettingsStrings = isRightToLeft ? .rightToLeft : .accented
        let catalog = SettingsCatalog(services: try await makeServices(), strings: strings, apps: apps)
        let entries = catalog.entries + (await catalog.loadedEntries())
        let index = SettingsSearchIndex(entries: entries, locale: strings.locale)
        for entry in entries {
            let results = index.results(for: entry.title, limit: .max)
            #expect(results.contains { $0.destination == entry.destination }, "\(entry.title)")
            // What a match marks is whole characters of the title shown.
            for result in results { for range in result.matches { #expect(!result.title[range].isEmpty) } }
            for keyword in entry.keywords.prefix(2) where !keyword.isEmpty {
                #expect(index.results(for: keyword, limit: .max).contains { $0.destination == entry.destination }, "\(keyword)")
            }
        }
        // The same words in English find nothing: nothing of the search is English underneath.
        #expect(index.results(for: "Retention Period").isEmpty)
        #expect(strings("No Results for “\("zzz")”") != "No Results for “zzz”")
    }

    @Test func everyWordOfSettingsIsInTheStringCatalog() async throws {
        let keys = Mutex<Set<String>>([])
        let strings = SettingsStrings(locale: Locale(identifier: "en")) { resource in
            keys.withLock { _ = $0.insert(resource.key) }
            return String(localized: resource)
        }
        let controller = SettingsWindowController(services: try await makeServices(), strings: strings, apps: apps)
        defer { controller.close() }
        await controller.indexed()
        controller.sidebar.loadViewIfNeeded()
        type("zzz", into: controller.sidebar)
        // The catalog as translators get it, beside the sources.
        let file = RepositoryFolder.url.appending(path: "Resources/Localizable.xcstrings")
        let catalog = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let table = try #require(catalog["strings"] as? [String: [String: Any]])
        let used = keys.withLock { $0 }
        #expect(used.count > 60)
        for key in used { #expect(table[key] != nil, "\(key)") }
        // Each row's search words tell the translator what they are.
        let words = table.filter { ($0.value["comment"] as? String)?.hasPrefix("Search words") == true }
        #expect(words.count >= 25 && words.keys.allSatisfy(used.contains))
    }

    /// The search field's edges are those of the list's selection, at any width of the
    /// sidebar and in both directions: both come from the system's insets for a sidebar.
    @Test(arguments: [200, 232, 320] as [CGFloat], [NSUserInterfaceLayoutDirection.leftToRight, .rightToLeft])
    func theSearchFieldIsAsWideAsTheSelection(width: CGFloat, direction: NSUserInterfaceLayoutDirection) async throws {
        let catalog = SettingsCatalog(services: try await makeServices(), apps: apps)
        let sidebar = SettingsSidebarViewController(
            pages: catalog.pages, headings: catalog.headings, strings: catalog.strings, index: SettingsSearchIndex(entries: catalog.entries, locale: catalog.strings.locale), currentPage: .general
        )
        let split = NSSplitViewController()
        let item = NSSplitViewItem(sidebarWithViewController: sidebar)
        item.canCollapse = false
        item.minimumThickness = width
        item.maximumThickness = width
        item.addTopAlignedAccessoryViewController(sidebar.makeSearchAccessory())
        split.addSplitViewItem(item)
        split.addSplitViewItem(NSSplitViewItem(viewController: NSViewController()))
        split.splitViewItems[1].viewController.view = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        let window = ViewTestWindow(layoutOf: split)
        defer { window.close() }
        window.contentView?.userInterfaceLayoutDirection = direction
        window.setContentSize(NSSize(width: width + 400, height: 500))
        window.contentView?.layoutSubtreeIfNeeded()

        let field = sidebar.searchField
        #expect(field.controlSize == .large)
        let fieldFrame = field.convert(field.bounds, to: nil)
        // The selection as it is drawn: the first and last column of the selected row that hold colour.
        let rowView = try #require(sidebar.tableView.rowView(atRow: sidebar.tableView.selectedRow, makeIfNecessary: true))
        let bitmap = try #require(rowView.bitmapImageRepForCachingDisplay(in: rowView.bounds))
        rowView.cacheDisplay(in: rowView.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / rowView.bounds.width
        let coloured = (0..<bitmap.pixelsWide).filter { (bitmap.colorAt(x: $0, y: bitmap.pixelsHigh / 2)?.alphaComponent ?? 0) > 0.05 }
        let first = try #require(coloured.first), last = try #require(coloured.last)
        let selection = rowView.convert(NSRect(x: CGFloat(first) / scale, y: 0, width: CGFloat(last + 1 - first) / scale, height: rowView.bounds.height), to: nil)
        #expect(selection.width < rowView.bounds.width - 8)
        #expect(abs(fieldFrame.minX - selection.minX) <= 0.5 && abs(fieldFrame.maxX - selection.maxX) <= 0.5, "\(fieldFrame) \(selection)")
    }

    @Test(arguments: [NSUserInterfaceLayoutDirection.leftToRight, .rightToLeft])
    func aResultsPlaceIsItsPartsWithAChevronBetween(direction: NSUserInterfaceLayoutDirection) throws {
        let font = NSFont.preferredFont(forTextStyle: .subheadline)
        let line = SettingsSidebarCellView.placeLine(["Audio", "Permissions"], font: font, layoutDirection: direction, textColor: .secondaryLabelColor, chevronColor: .tertiaryLabelColor)
        // The parts in reading order, the pane first, with one picture between them and a thin space on each side of it.
        let attachment = "\u{FFFC}"
        #expect(line.string == "Audio\u{2009}\(attachment)\u{2009}Permissions")
        let at = (line.string as NSString).range(of: attachment).location
        let chevron = try #require(line.attribute(.attachment, at: at, effectiveRange: nil) as? NSTextAttachment)
        let image = try #require(chevron.image)
        // No higher than the text, and centred on the height of the small letters.
        #expect(image.size.height <= font.ascender - font.descender)
        #expect(abs(chevron.bounds.midY - font.xHeight / 2) < 0.01)
        let paragraph = try #require(line.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(paragraph.baseWritingDirection == (direction == .rightToLeft ? .rightToLeft : .leftToRight))
        #expect(paragraph.lineBreakMode == .byTruncatingTail)
        // The chevron points onward: to the right where reading goes right, to the left where it goes left.
        let other = SettingsSidebarCellView.placeLine(["a", "b"], font: font, layoutDirection: direction == .rightToLeft ? .leftToRight : .rightToLeft, textColor: .black, chevronColor: .black)
        let otherImage = try #require((other.attribute(.attachment, at: 2, effectiveRange: nil) as? NSTextAttachment)?.image)
        #expect(image.tiffRepresentation != otherImage.tiffRepresentation)
        // A place of one part has no chevron.
        #expect(SettingsSidebarCellView.placeLine(["General"], font: font, layoutDirection: direction, textColor: .black, chevronColor: .black).string == "General")

        let cell = SettingsSidebarCellView(identifier: NSUserInterfaceItemIdentifier("result"))
        cell.userInterfaceLayoutDirection = direction
        cell.show(title: NSAttributedString(string: "Notes"), place: ["Audio", "Permissions"], locale: Locale(identifier: "en"), symbolName: "display")
        #expect(cell.placeField.accessibilityLabel() == "Audio, Permissions")
        #expect(cell.placeField.attributedStringValue.string == line.string)
        cell.show(title: NSAttributedString(string: "Screen"), place: [], locale: Locale(identifier: "en"), symbolName: "display")
        #expect(cell.placeField.isHidden)
    }

    /// AppKit draws a row's content white on the emphasized selection whatever the accent; the
    /// sidebar's rows take the colour AppKit's controls take on it instead.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func aSelectedRowsContentTakesTheColourOfContentOnTheAccent(appearance name: NSAppearance.Name) throws {
        let appearance = try #require(NSAppearance(named: name))
        let cell = SettingsSidebarCellView(identifier: NSUserInterfaceItemIdentifier("result"))
        cell.appearance = appearance
        cell.show(title: NSAttributedString(string: "Notes"), place: ["Screen", "Exclude Apps"], locale: Locale(identifier: "en"), symbolName: "display")
        #expect(cell.textField?.textColor == .labelColor)
        #expect(cell.imageView?.image?.isTemplate == true)

        cell.backgroundStyle = .emphasized
        let content = AccentContent.color(in: appearance)
        #expect(cell.textField?.textColor == content)
        // A template symbol is drawn white on the selection whatever its tint; a symbol in its own colour is not.
        #expect(cell.imageView?.image?.isTemplate == false)
        let place = cell.placeField.attributedStringValue
        #expect((place.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) == content.withAlphaComponent(0.8))

        cell.backgroundStyle = .normal
        #expect(cell.textField?.textColor == .labelColor)
        #expect(cell.imageView?.image?.isTemplate == true)
    }

    /// The selected row's symbol differs from the template only in colour: each pixel's coverage, which
    /// holds the opacity of each layer, is the template's.
    @Test(arguments: ["gearshape", "eye.slash", "display", "waveform", "externaldrive", "magnifyingglass", "laptopcomputer.and.iphone", "hand.raised", "keyboard"])
    func aSelectedSymbolKeepsItsLayers(name: String) throws {
        let template = try #require(NSImage(systemSymbolName: name, accessibilityDescription: nil))
        let tinted = SettingsSidebarCellView.symbol(template, in: .black)
        #expect(!tinted.isTemplate)
        #expect(tinted.alignmentRect == template.alignmentRect)
        func coverage(_ image: NSImage) throws -> [UInt8] {
            let bitmap = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(template.size.width * 2), pixelsHigh: Int(template.size.height * 2), bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            bitmap.size = template.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            image.draw(in: NSRect(origin: .zero, size: template.size))
            NSGraphicsContext.restoreGraphicsState()
            let data = try #require(bitmap.bitmapData)
            return stride(from: 3, to: bitmap.bytesPerRow * bitmap.pixelsHigh, by: 4).map { data[$0] }
        }
        let layers = try coverage(template)
        #expect(Set(layers).count > 2, "the symbol is drawn")
        #expect(try coverage(tinted) == layers)
    }

    @Test func closingATestWindowDetachesItsSettingsPane() async throws {
        let (pane, window) = settingsPane(.shortcuts, services: try await makeServices())
        #expect(window.contentViewController === pane)
        #expect(pane.view.window === window)
        window.close()
        #expect(window.contentViewController == nil)
        #expect(pane.view.window == nil)
    }

    @Test func aSwitchWritesItsPreferenceAndFollowsIt() async throws {
        let services = try await makeServices()
        let shortcuts = settingsPane(.shortcuts, services: services)
        defer { shortcuts.window.close() }
        let scroll = try #require(shortcuts.pane.rowView("shortcuts.scroll")?.toggle)
        let before = services.preferences.opensWithScrollGesture
        scroll.performClick(nil)
        #expect(services.preferences.opensWithScrollGesture == !before)
        services.preferences.opensWithScrollGesture = before
        #expect((scroll.state == .on) == before)
    }
}
