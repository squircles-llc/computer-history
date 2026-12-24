import AppKit
import Synchronization
import Testing
@testable import App

/// The panel's changes are made at once and end on a later turn of the main actor
/// (`Motion.test`), and its pauses are on a clock the test moves, so that nothing here waits
/// on the displays or on real time.
@Suite(.temporaryFolder) @MainActor struct SearchPanelLayoutTests {
    /// The clock of the panel's pause for typing.
    private let clock = TestClock()

    /// The grid requests pictures for visible results even when the test measures only
    /// the panel’s layout. Give every frame it can show a decodable image.
    private func insertThumbnails(_ count: Int, startingAt start: Date, in library: Library) async throws {
        let path = "1.mov"
        let side = 128
        let writer = try await ChunkWriter(url: library.location.chunkURL(relativePath: path), width: side, height: side)
        let frame = TestImages.pixelBuffer(width: side, height: side) { _ in }
        for _ in 0..<count { _ = try await writer.append(frame) }
        let bytes = try await writer.finish()
        try await library.insert(ChunkRecord(id: 1, relativePath: path, displayID: 1, width: side, height: side, startDate: start))
        try await library.sealChunk(id: 1, frameCount: count, byteCount: bytes)
    }

    /// A search panel inside a window that is never shown. Auto Layout only resolves
    /// fully for views that are in a window.
    private func makePanel(offersTokens: Bool = true) async throws -> (SearchPanelView, NSWindow) {
        let (panel, window, _) = try await makePanelAndServices(offersTokens: offersTokens)
        return (panel, window)
    }

    private func makePanelAndServices(offersTokens: Bool = true) async throws -> (SearchPanelView, NSWindow, AppServices) {
        let directory = TemporaryFolder.current.appending(path: "LibraryTests-\(UUID().uuidString)")
        return try await makePanel(library: Library(location: LibraryLocation(directory: directory)), pictureEncoder: nil, offersTokens: offersTokens)
    }

    /// Takes the window's views out, then closes it. AppKit keeps a closed window that held
    /// a button for minutes, and with it whatever its views hold, the library among them.
    private func close(_ window: NSWindow) {
        window.contentView = NSView()
        window.close()
    }

    private func makePanel(library: Library, pictureEncoder: PictureQueryEncoder?) async throws -> (SearchPanelView, NSWindow) {
        let (panel, window, _) = try await makePanel(library: library, pictureEncoder: pictureEncoder, offersTokens: true)
        return (panel, window)
    }

    private func makePanel(
        library: Library, pictureEncoder: PictureQueryEncoder?, offersTokens: Bool, people: PeopleDirectory? = nil, spelling: SearchSpelling = .none
    ) async throws -> (SearchPanelView, NSWindow, AppServices) {
        var system = SystemSources.test(clock: clock)
        system.spelling = spelling
        let services = await AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "SearchPanelLayoutTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: system
        )
        let panel = SearchPanelView(
            library: library, spelling: services.spelling, people: people ?? services.people, imageProvider: services.imageProvider,
            semanticIndex: services.semanticIndex, pictureSearch: PictureSearch(library: library, encoder: pictureEncoder),
            reranker: services.reranker, searchModel: services.searchModel, recentIndexing: services.recentIndexing,
            offersTokens: offersTokens, motion: services.motion, clock: services.clock
        )
        let window = FieldEditorTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(panel)
        panel.anchor = CGPoint(x: 600, y: 600)
        window.contentView?.layoutSubtreeIfNeeded()
        return (panel, window, services)
    }

    private func mouseEvent(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    private func keyEvent(_ key: Int, keyCode: UInt16, in window: NSWindow) throws -> NSEvent {
        let characters = String(Character(try #require(UnicodeScalar(key))))
        return try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
        ))
    }

    /// A drag past the edge of the room moves the panel only as far as it can stand, and that
    /// is where it is saved: the next drag moves it from where it is seen, at once.
    @Test func aDragPastTheEdgeSavesWhereThePanelStands() async throws {
        let (panel, window) = try await makePanel()
        defer { close(window) }
        var saved: CGPoint?
        panel.onAnchorChange = { saved = $0 }
        panel.mouseDown(with: try mouseEvent(.leftMouseDown, x: 600, y: 590, in: window))
        panel.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 1600, y: 590, in: window))
        let stood = panel.frame
        // The room is the window less 20 points on each side.
        #expect(stood.maxX == 1180)
        panel.mouseUp(with: try mouseEvent(.leftMouseUp, x: 1600, y: 590, in: window))
        #expect(saved == CGPoint(x: stood.midX, y: stood.maxY))

        panel.mouseDown(with: try mouseEvent(.leftMouseDown, x: 1000, y: 590, in: window))
        panel.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 950, y: 590, in: window))
        #expect(panel.frame.midX == stood.midX - 50)
        panel.mouseUp(with: try mouseEvent(.leftMouseUp, x: 950, y: 590, in: window))
    }

    /// The filters stand inside the compact panel's padding whatever the model button says:
    /// the panel is wider where they need it.
    @Test func theFiltersFitInTheCompactPanel() async throws {
        let (panel, window, services) = try await makePanelAndServices()
        defer { close(window) }
        let apps = try #require(panel.descendants(ofType: NSButton.self).first { $0.title == "Apps" })
        let filters = try #require(apps.superview)
        for state: ModelStore.State in [.notDownloaded, .downloading(0.45), .waiting(0.45, .constrainedNetwork), .installing, .installed] {
            services.searchModel.show(state)
            window.contentView?.layoutSubtreeIfNeeded()
            let row = filters.convert(filters.bounds, to: panel)
            let needed = filters.fittingSize.width
            #expect(row.width >= needed - 0.5, "\(state): the filters are \(row.width) wide and need \(needed)")
            #expect(row.minX == SearchPanelView.padding && row.maxX <= panel.bounds.width - SearchPanelView.padding + 0.5, "\(state): \(row) in \(panel.bounds)")
        }
    }

    /// Without the field's tokens nothing that makes a token is offered: the Apps filter,
    /// whose apps are tokens, and the suggestions.
    @Test func withoutTokensNothingThatMakesATokenIsOffered() async throws {
        let (panel, window) = try await makePanel(offersTokens: false)
        defer { close(window) }
        let apps = try #require(panel.descendants(ofType: NSButton.self).first { $0.title == "Apps" })
        #expect(apps.isHidden)
        let field = try #require(panel.descendants(ofType: NSTextField.self).first { $0.isEditable })
        #expect(field.suggestionsDelegate == nil)
    }

    /// The people offered as tokens while the contacts may be read, none while they may not,
    /// and the field follows a change of the permission without being opened again.
    @Test func peopleAreOfferedOnlyWhileTheContactsMayBeRead() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibraryTests-\(UUID().uuidString)")))
        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        let value = InteractionValue(type: "INSendMessageIntent", bundleID: "com.apple.MobileSMS", direction: "received", entities: [
            InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: "+15550001", name: "Sam Rivera", handleType: "phone"),
        ])
        try await library.insert(EventRecord(
            kind: SpanRecord.interactionKind, deviceID: device, date: Date(timeIntervalSinceReferenceDate: 800_000_000), identifier: UUID().uuidString,
            value: StateReading.encoded(value), source: "test"
        ))
        let allowed = Mutex(false)
        let people = PeopleDirectory(library: library, contacts: .empty, mayReadContacts: { allowed.withLock { $0 } })
        let (panel, window, _) = try await makePanel(library: library, pictureEncoder: nil, offersTokens: true, people: people)
        defer { close(window) }
        let field = try #require(panel.descendants(ofType: NSTextField.self).first { $0.isEditable })
        func offered() -> [SearchPanelView.Item] {
            var people: [SearchPanelView.Item] = []
            panel.textField(field, provideUpdatedSuggestions: { response in
                people = response.itemSections.flatMap(\.items).filter { $0.representedValue.token.kind == .person }
            })
            return people
        }
        panel.showAtRest()
        panel.focusQuery()
        TextFieldTokens.setText("Sam", in: field)
        await panel.settled()
        #expect(offered().isEmpty)

        allowed.withLock { $0 = true }
        NotificationCenter.default.post(name: .permissionsDidChange, object: nil)
        await panel.settled()
        let person = try #require(offered().first)
        #expect(person.title == "Sam Rivera")
        panel.textField(field, didSelect: person)
        #expect(panel.tokens.contains { $0.kind == .person })

        var title: String?
        panel.onTitleChange = { title = $0 }
        allowed.withLock { $0 = false }
        NotificationCenter.default.post(name: .permissionsDidChange, object: nil)
        #expect(!panel.tokens.contains { $0.kind == .person })
        // The search button, which says the search while the panel is put away, is told.
        #expect(title == "")
        // At once, before the catalog is read again: nothing offered, and a suggestion offered
        // before makes no token and leaves the words typed.
        TextFieldTokens.setText("Sam", in: field)
        #expect(offered().isEmpty)
        panel.textField(field, didSelect: person)
        #expect(!panel.tokens.contains { $0.kind == .person })
        #expect(TextFieldTokens.text(in: field) == "Sam")
        await panel.settled()
        #expect(offered().isEmpty)
    }

    /// With filters, No Results names them and offers Clear Filters, which takes them away and
    /// keeps the words; without filters it names the words and what to try.
    @Test func noResultsNamesTheFiltersAndClearsThem() async throws {
        let (panel, window, _) = try await makePanelWithBudgets()
        defer { close(window) }
        let field = try #require(panel.descendants(ofType: NSTextField.self).first { $0.isEditable })
        let marked = try #require(panel.descendants(ofType: NSButton.self).first { $0.title == "Marked" })
        func label(_ prefix: String) -> NSTextField? {
            panel.descendants(ofType: NSTextField.self).first { $0.stringValue.hasPrefix(prefix) && !$0.isHiddenOrHasHiddenAncestor }
        }
        func clearFilters() -> NSButton? {
            panel.descendants(ofType: NSButton.self).first { $0.title == "Clear Filters" && !$0.isHiddenOrHasHiddenAncestor }
        }
        panel.showAtRest()
        await type("budget", in: field, of: panel)
        marked.performClick(nil)
        await panel.settled()
        #expect(label("No Results")?.stringValue == "No Results")
        #expect(label("Filtered by")?.stringValue == "Filtered by Marked")
        let button = try #require(clearFilters())
        button.performClick(nil)
        await panel.settled()
        #expect(marked.state == .off)
        #expect(TextFieldTokens.text(in: field) == "budget")
        #expect(label("No Results") == nil)

        await type("zebra", in: field, of: panel)
        await panel.settled()
        #expect(label("No Results")?.stringValue == "No Results for “zebra”")
        #expect(label("Check the spelling") != nil)
        #expect(clearFilters() == nil)
    }

    /// The clear button at the field's end shows while there are words, tokens or Marked, and
    /// takes them all away; the field keeps the keyboard.
    @Test func theClearButtonTakesAwayTheWordsTheTokensAndMarked() async throws {
        let (panel, window) = try await makePanel()
        defer { close(window) }
        let field = try #require(panel.descendants(ofType: NSTextField.self).first { $0.isEditable })
        let marked = try #require(panel.descendants(ofType: NSButton.self).first { $0.title == "Marked" })
        let clear = try #require(panel.descendants(ofType: NSButton.self).first { $0.image?.accessibilityDescription == "Clear" })
        panel.showAtRest()
        #expect(clear.isHidden)
        marked.performClick(nil)
        #expect(!clear.isHidden)
        // A day's token, chosen from the suggestions.
        await type("today", in: field, of: panel)
        var day: SearchPanelView.Item?
        panel.textField(field, provideUpdatedSuggestions: { response in day = response.itemSections.flatMap(\.items).first { $0.representedValue.token.kind == .period } })
        panel.textField(field, didSelect: try #require(day))
        #expect(panel.tokens.count == 1)
        await type(" budget", in: field, of: panel)
        #expect(!clear.isHidden)
        clear.performClick(nil)
        #expect(TextFieldTokens.text(in: field).isEmpty && panel.tokens.isEmpty && marked.state == .off)
        #expect(clear.isHidden)
        #expect(field.currentEditor() != nil)
        await panel.settled()
    }

    /// The indexing line's Details… link opens Settings at Search, where indexing's progress is
    /// shown in detail.
    @Test func theIndexingLineLinksToSearchSettings() async throws {
        let (panel, window) = try await makePanel()
        defer { close(window) }
        var opened: SettingsDestination?
        panel.onOpenSettings = { opened = $0 }
        let link = try #require(panel.descendants(ofType: NSButton.self).first { $0.title == "Details…" })
        #expect(!link.isBordered)
        link.performClick(nil)
        #expect(opened == SettingsDestination(.search))
    }

    /// The search model's state is a note at the end of the filters' row, drawn as text and not
    /// as a filter's capsule, after Apps and Marked.
    @Test func theModelsStateStandsApartFromTheFilters() async throws {
        let (panel, window) = try await makePanel()
        defer { close(window) }
        let buttons = panel.descendants(ofType: NSButton.self)
        let note = try #require(buttons.first { $0.title == "Search Model Not Downloaded" })
        let marked = try #require(buttons.first { $0.title == "Marked" })
        #expect(!note.isHidden && !note.isBordered && marked.isBordered)
        let row = try #require(note.superview as? NSStackView)
        #expect(row.views(in: .trailing).contains(note) && !row.views(in: .leading).contains(note))
        #expect(row.views(in: .leading).contains(marked))
    }

    #if DEBUG
    /// The UI walkthrough starts with one result whose picture can be read from its own library.
    @Test func theMarkedWalkthroughResultHasAPicture() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Walkthrough")))
        try await Stage.addMarkedFrame(to: library)
        let (panel, window) = try await makePanel(library: library, pictureEncoder: nil)
        defer { close(window) }
        panel.showAtRest()
        let marked = try #require(panel.descendants(ofType: NSButton.self).first { $0.title == "Marked" })
        marked.performClick(nil)
        await panel.settled()
        window.contentView?.layoutSubtreeIfNeeded()
        let grid = try #require(panel.descendants(ofType: SearchResultsGrid.self).first)
        grid.layoutSubtreeIfNeeded()
        #expect(grid.accessibilityIdentifier() == "search.results")
        #expect(grid.numberOfItems(inSection: 0) == 1)
        let path = IndexPath(item: 0, section: 0)
        #expect(grid.indexPathForItem(at: NSPoint(x: 110, y: 80)) == path)
        let item = try #require(grid.item(at: path) as? SearchResultItem)
        await item.thumbnailSettled()
        #expect(item.thumbnailState == .shown)
    }
    #endif

    /// A click opens the result it began and ended on; a press dragged off the result opens
    /// nothing, also when the result is already selected.
    @Test func aClickOpensTheResultItBeganAndEndedOn() async throws {
        let (panel, window, library) = try await makePanelWithBudgets()
        defer { close(window) }
        let grid = try #require(panel.descendants(ofType: SearchResultsGrid.self).first)
        let field = try #require(panel.descendants(ofType: NSTextField.self).first { $0.isEditable })
        panel.showAtRest()
        // The panel grows with a query, and the grid makes the items it shows.
        await type("budget", in: field, of: panel)
        await panel.settled()
        window.contentView?.layoutSubtreeIfNeeded()
        grid.layoutSubtreeIfNeeded()
        var opened: [IndexPath] = []
        grid.onOpen = { opened.append($0) }
        let path = IndexPath(item: 0, section: 0)
        let frame = try #require(grid.layoutAttributesForItem(at: path)?.frame)
        let first = try #require(grid.item(at: path) as? SearchResultItem)
        let inside = NSPoint(x: frame.midX, y: frame.midY)
        let outside = NSPoint(x: frame.maxX + 10, y: frame.midY)
        // AppKit does not run gesture recognition in a window that was never shown.
        let press = try #require(grid.gestureRecognizers.compactMap { $0 as? NSPressGestureRecognizer }.first { $0.delegate === grid })
        #expect(press.minimumPressDuration == 0)
        #expect(!press.delaysPrimaryMouseButtonEvents)

        grid.selectionIndexPaths = [path]
        grid.updatePress(.began, at: inside)
        #expect(first.isPressed)
        #expect(opened.isEmpty)
        grid.updatePress(.ended, at: inside)
        #expect(!first.isPressed)
        #expect(opened == [path])

        grid.updatePress(.began, at: inside)
        grid.updatePress(.ended, at: outside)
        #expect(!first.isPressed)
        // A new press on empty space must forget an interrupted one.
        #expect(grid.indexPathForItem(at: outside) == nil)
        grid.updatePress(.began, at: inside)
        grid.updatePress(.began, at: outside)
        #expect(!first.isPressed)
        grid.updatePress(.ended, at: inside)
        grid.updatePress(.began, at: inside)
        grid.updatePress(.cancelled, at: inside)
        #expect(!first.isPressed)
        #expect(opened == [path])

        grid.updatePress(.began, at: inside)
        panel.willClose()
        #expect(!first.isPressed)
        grid.updatePress(.ended, at: inside)
        #expect(opened == [path])

        grid.updatePress(.began, at: inside)
        grid.updatePress(.changed, at: outside)
        #expect(!first.isPressed)
        grid.updatePress(.changed, at: inside)
        #expect(first.isPressed)
        grid.updatePress(.ended, at: inside)
        #expect(!first.isPressed)
        #expect(opened == [path, path])

        // A new query puts a different result under the pointer before the release.
        let other = SearchQuery(text: "budget 3")
        let fewer = try await library.search(other)
        let original = try #require(first.result?.id)
        grid.updatePress(.began, at: inside)
        panel.show(fewer, of: other, closeCount: nil)
        window.contentView?.layoutSubtreeIfNeeded()
        grid.layoutSubtreeIfNeeded()
        let replacement = try #require(grid.item(at: path) as? SearchResultItem)
        #expect(replacement.result?.id != original)
        grid.updatePress(.ended, at: inside)
        #expect(!replacement.isPressed)
        #expect(opened == [path, path])
    }

    /// A new order of the results shown waits while the pointer is over them, so that no
    /// result moves under it, and is shown when the pointer leaves; a new query is shown at once.
    @Test func aNewOrderWaitsWhileThePointerIsOverTheResults() async throws {
        let (panel, window, library) = try await makePanelWithBudgets()
        defer { close(window) }
        let grid = try #require(panel.descendants(ofType: SearchResultsGrid.self).first)
        panel.showAtRest()
        let query = SearchQuery(text: "budget")
        let found = try await library.search(query)
        panel.show(found, of: query, closeCount: nil)
        await panel.settled()
        let first = found.map(\.id)
        grid.pointerDidEnter()
        panel.show(Array(found.reversed()), of: query, closeCount: nil)
        await panel.settled()
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(panel.resultIDs == first)
        grid.pointerDidExit()
        await panel.settled()
        #expect(panel.resultIDs == first.reversed())

        grid.pointerDidEnter()
        let other = SearchQuery(text: "budget 3")
        let fewer = try await library.search(other)
        panel.show(fewer, of: other, closeCount: nil)
        #expect(panel.resultIDs == fewer.map(\.id))
        grid.pointerDidExit()
    }

    /// A result whose recording was deleted goes at once, also while the pointer is over the results.
    @Test(.timeLimit(.minutes(1))) func aDeletedResultGoesUnderThePointer() async throws {
        let (panel, window, library) = try await makePanelWithBudgets()
        defer { close(window) }
        let grid = try #require(panel.descendants(ofType: SearchResultsGrid.self).first)
        let field = try #require(panel.descendants(ofType: NSTextField.self).first { $0.isEditable })
        panel.showAtRest()
        await type("budget", in: field, of: panel)
        await panel.settled()
        let before = panel.resultIDs
        try #require(before.count == 7)
        grid.pointerDidEnter()
        // The records of the third picture alone.
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000 + 1800)
        let request = try #require(try await library.requestDeletion(from: date.addingTimeInterval(-60), to: date.addingTimeInterval(60)))
        let deletions = try await library.runDeletions()
        #expect(deletions[request]?.deleted.frames == 1)
        panel.recordingsWereDeleted()
        await panel.settled()
        while panel.resultIDs.count == 7 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(panel.resultIDs.count == 6 && Set(panel.resultIDs).isSubset(of: before))
        grid.pointerDidExit()
    }

    /// The grid and each result made follow the pointer as soon as they are in the window,
    /// before the pointer first moves: a pointer already resting over a result shows it.
    @Test func theGridAndItsResultsFollowThePointerFromTheStart() async throws {
        let (panel, window, library) = try await makePanelWithBudgets()
        defer { close(window) }
        let grid = try #require(panel.descendants(ofType: SearchResultsGrid.self).first)
        _ = library
        let field = try #require(panel.descendants(ofType: NSTextField.self).first { $0.isEditable })
        panel.showAtRest()
        // The panel grows with a query, and the grid makes the items it shows.
        await type("budget", in: field, of: panel)
        await panel.settled()
        window.contentView?.layoutSubtreeIfNeeded()
        grid.layoutSubtreeIfNeeded()
        #expect(grid.trackingAreas.contains { $0.owner === grid })
        let items = grid.visibleItems()
        #expect(!items.isEmpty)
        #expect(items.allSatisfy { item in item.view.trackingAreas.contains { $0.owner === item.view } })
    }

    /// Selecting a result only selects it. Down Arrow in the field gives the keyboard to the
    /// results with the first selected, the arrow keys move the selection, Return opens the
    /// result selected, and Up Arrow from the first row gives the keyboard back to the field.
    @Test func theKeyboardMovesThroughTheResultsAndReturnOpensOne() async throws {
        let (panel, window, library) = try await makePanelWithBudgets()
        defer { close(window) }
        let grid = try #require(panel.descendants(ofType: NSCollectionView.self).first)
        let field = try #require(panel.descendants(ofType: NSTextField.self).first { $0.isEditable })
        var opened: [SearchResult.ID] = []
        panel.onSelectResult = { opened.append($0.id) }
        panel.showAtRest()
        let found = try await library.search(SearchQuery(text: "budget"))
        panel.show(found, of: SearchQuery(text: "budget"), closeCount: nil)
        await panel.settled()
        window.contentView?.layoutSubtreeIfNeeded()
        grid.layoutSubtreeIfNeeded()

        // A selection the grid makes, as an arrow key or a click makes it, opens nothing.
        grid.selectionIndexPaths = [IndexPath(item: 2, section: 0)]
        grid.delegate?.collectionView?(grid, didSelectItemsAt: [IndexPath(item: 2, section: 0)])
        #expect(opened.isEmpty)
        grid.selectionIndexPaths = []

        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        #expect(panel.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
        #expect(window.firstResponder === grid)
        #expect(grid.selectionIndexPaths == [IndexPath(item: 0, section: 0)])
        // The next result is beside the first or under it, by how many fit in a row.
        grid.keyDown(with: try keyEvent(NSDownArrowFunctionKey, keyCode: 125, in: window))
        let moved = try #require(grid.selectionIndexPaths.first)
        #expect(grid.selectionIndexPaths.count == 1 && moved.section == 0 && moved.item > 0)
        #expect(opened.isEmpty)
        grid.keyDown(with: try keyEvent(0x0D, keyCode: 36, in: window))
        #expect(opened == [found[moved.item].id])
        // Back in the first row, Up Arrow gives the keyboard back to the field.
        grid.selectionIndexPaths = [IndexPath(item: 0, section: 0)]
        grid.keyDown(with: try keyEvent(NSUpArrowFunctionKey, keyCode: 126, in: window))
        #expect(field.currentEditor() != nil && window.firstResponder === field.currentEditor())
        #expect(grid.selectionIndexPaths.isEmpty)
    }

    @Test func returnOpensAResultWithNoPicture() async throws {
        let (panel, window, _) = try await makePanelWithBudgets()
        defer { close(window) }
        let grid = try #require(panel.descendants(ofType: NSCollectionView.self).first)
        var opened: [SearchResult.ID] = []
        panel.onSelectResult = { opened.append($0.id) }
        panel.showAtRest()
        let moment = SearchMoment(place: .span(7, bundleID: "com.example.notes"), date: Date(timeIntervalSinceReferenceDate: 800_000_000))
        panel.show([SearchResult(moment: moment, matches: [])], of: SearchQuery(text: "budget"), closeCount: nil)
        await panel.settled()
        window.contentView?.layoutSubtreeIfNeeded()
        grid.layoutSubtreeIfNeeded()
        grid.selectionIndexPaths = [IndexPath(item: 0, section: 0)]
        grid.keyDown(with: try keyEvent(0x0D, keyCode: 36, in: window))
        #expect(opened == [.span(7)])
    }

    /// Types `text` in the field as the user would, then lets the pause for typing pass.
    private func type(_ text: String, in field: NSTextField, of panel: SearchPanelView) async {
        field.stringValue = text
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        await clock.advance(by: .milliseconds(200))
    }

    /// Dragged near its home position (centered, top edge at 78% of the height), the panel
    /// sits on the guide lines, which are shown for as long as the drag lasts.
    @Test func aDraggedPanelSnapsToItsGuideLines() async throws {
        let (panel, window) = try await makePanel()
        defer { close(window) }
        func event(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        // The guide view of the drag in progress; one that is fading out no longer counts.
        func guides() -> SearchPanelGuideView? {
            window.contentView?.subviews.compactMap { $0 as? SearchPanelGuideView }.first { $0.alphaValue > 0 }
        }
        var saved: CGPoint?
        panel.onAnchorChange = { saved = $0 }
        // The anchor starts at (600, 600); home is (600, 624) in this 1200 × 800 window.
        panel.mouseDown(with: try event(.leftMouseDown, x: 600, y: 590))
        #expect(guides() == nil)
        panel.mouseDragged(with: try event(.leftMouseDragged, x: 500, y: 500))
        #expect(panel.anchor == CGPoint(x: 500, y: 510))
        // The lines continue the home frame's sides (the compact width, centered) and its top edge.
        let width = panel.frame.width
        #expect(width >= 340)
        #expect(guides()?.homeFrame.minX == 600 - width / 2 && guides()?.homeFrame.maxX == 600 + width / 2 && guides()?.homeFrame.maxY == 624)
        #expect(guides()?.snappedAxes == [])
        // Within 10 points of the center line: centered. The height is still free.
        panel.mouseDragged(with: try event(.leftMouseDragged, x: 593, y: 500))
        #expect(panel.anchor == CGPoint(x: 600, y: 510))
        #expect(guides()?.snappedAxes == [.horizontal])
        // Near both lines: home.
        panel.mouseDragged(with: try event(.leftMouseDragged, x: 606, y: 620))
        #expect(panel.anchor == CGPoint(x: 600, y: 624))
        #expect(guides()?.snappedAxes == [.horizontal, .vertical])
        panel.mouseUp(with: try event(.leftMouseUp, x: 606, y: 620))
        #expect(guides() == nil)
        #expect(saved == CGPoint(x: 600, y: 624))
    }

    /// Reopening the overlay while the panel is still shrinking into the search button must
    /// show the panel whole, and the abandoned transition must not hide it afterwards.
    @Test(.timeLimit(.minutes(1))) func showingAtRestAbandonsATransitionInProgress() async throws {
        let (panel, window) = try await makePanel()
        defer { close(window) }
        let restingSize = panel.frame.size
        #expect(restingSize.width >= 340 && restingSize.height > 80)

        panel.collapse(to: NSRect(x: 16, y: 80, width: 90, height: 24)) {}
        panel.showAtRest()
        #expect(panel.frame.size == restingSize)
        #expect(!panel.isHidden)

        // The abandoned collapse's animation ends; that must change nothing.
        await panel.settled()
        #expect(panel.frame.size == restingSize)
        #expect(!panel.isHidden)
    }

    /// Every frame the panel takes, in order.
    @MainActor private final class Frames {
        var taken: [NSRect] = []
        private var observer: (any NSObjectProtocol)?
        init(of panel: SearchPanelView) {
            panel.postsFrameChangedNotifications = true
            observer = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: panel, queue: nil) { [weak self] note in
                // Posted on the main thread, where the panel's frame changes.
                let view = note.object as? NSView
                MainActor.assumeIsolated {
                    guard let panel = view else { return }
                    self?.taken.append(panel.frame)
                }
            }
        }
        isolated deinit { observer.map(NotificationCenter.default.removeObserver) }
    }

    /// The panel grows out of the search button's frame and comes to rest at its own, with
    /// its glass at its size, however transitions interrupt one another. (Off screen the
    /// frame still steps to its end over the animation's duration; how the display draws
    /// the steps is in the UI tests.)
    @Test(.timeLimit(.minutes(1))) func panelGrowsFromTheButtonAndItsGlassStaysInStep() async throws {
        let (panel, window) = try await makePanel()
        defer { close(window) }
        let resting = panel.frame
        let button = NSRect(x: 16, y: 80, width: 90, height: 24)
        let glass = try #require(panel.subviews.first)
        let frames = Frames(of: panel)

        var collapsed = false
        panel.collapse(to: button) { collapsed = true }
        await panel.settled()
        #expect(collapsed && panel.isHidden)
        frames.taken = []
        panel.expand(from: button)
        await panel.settled()
        #expect(!panel.isTransitioning)
        // It starts at the button, not at the panel's last resting place, and ends at rest.
        #expect(frames.taken.contains(button))
        #expect(frames.taken.firstIndex(of: button) ?? .max < frames.taken.lastIndex(of: resting) ?? -1)
        #expect(panel.frame == resting && glass.frame.size == resting.size)
        #expect(!panel.isHidden)

        // Expanding again while the panel is still shrinking.
        collapsed = false
        panel.collapse(to: button) { collapsed = true }
        panel.expand(from: button)
        await panel.settled()
        #expect(collapsed && !panel.isTransitioning)
        #expect(panel.frame == resting && glass.frame.size == resting.size)
        #expect(!panel.isHidden)
    }

    /// A change of filter resizes the panel about its top edge and its centre, with its
    /// glass at its size. (The steps between, as the display draws them, are in the UI tests.)
    @Test(.timeLimit(.minutes(1))) func thePanelAndItsGlassResizeAsOne() async throws {
        let (panel, window) = try await makePanel()
        defer { close(window) }
        let compact = panel.frame
        let glass = try #require(panel.subviews.first)
        let marked = try #require(panel.descendants(ofType: NSButton.self).first { $0.title == "Marked" })
        // Marked alone is a query, so the panel grows to show results; off again, it shrinks.
        marked.performClick(nil)
        // The panel resizes once the search has answered, over a short animation.
        await panel.settled()
        #expect(panel.frame.height == 500)
        #expect(panel.frame.maxY == compact.maxY && panel.frame.midX == compact.midX)
        #expect(glass.frame.size == panel.frame.size)
        marked.performClick(nil)
        await panel.settled()
        #expect(panel.frame == compact)
        #expect(glass.frame.size == compact.size)
    }

    /// The glyphs of the search field's row stand on one line: the optical centre of the
    /// magnifying glass, of the indicator and of the collapse symbol is at the height of the
    /// field's middle, and the collapse symbol stays where it is when the indicator shows.
    /// Measured on rendered pixels, since a symbol's frame includes padding.
    @Test func theGlyphsOfTheFieldRowStandOnOneLine() async throws {
        let (panel, window) = try await makePanel()
        defer { close(window) }
        panel.layoutSubtreeIfNeeded()

        let field = try #require(panel.descendants(ofType: NSTextField.self).first { $0.isEditable })
        let indicator = try #require(panel.descendants(ofType: NSProgressIndicator.self).first { $0.style == .spinning })
        let button = try #require(panel.descendants(ofType: NSButton.self).first { $0.image?.accessibilityDescription == "Collapse" })
        let row = try #require(button.superview)
        let icon = try #require(row.subviews.compactMap { $0 as? NSImageView }.first)
        let line = field.convert(field.bounds, to: panel).midY
        func measure(_ view: NSView) throws -> (centre: CGPoint, box: CGRect) {
            let frame = view.convert(view.bounds, to: panel)
            let ink = try #require(try Self.ink(of: view), "the view drew something")
            return (CGPoint(x: frame.minX + ink.centre.x, y: frame.minY + ink.centre.y), ink.box.offsetBy(dx: frame.minX, dy: frame.minY))
        }
        let glass = try measure(icon), collapse = try measure(button)
        #expect(abs(glass.centre.y - line) < 0.25, "the magnifying glass is at \(glass.centre.y); the field's middle is \(line)")
        #expect(abs(collapse.centre.y - line) < 0.25, "the collapse symbol is at \(collapse.centre.y); the field's middle is \(line)")
        // The indicator's figure is round: its centre is its frame's.
        #expect(abs(indicator.convert(indicator.bounds, to: panel).midY - line) < 0.25)
        #expect(abs(glass.box.height - collapse.box.height) < 2, "the glass is \(glass.box.height) tall and the collapse symbol \(collapse.box.height)")
        #expect(abs(indicator.bounds.height - collapse.box.height) < 2)
        let left = glass.box.minX, right = panel.bounds.maxX - collapse.box.maxX
        #expect(abs(left - right) < 1, "the glass is \(left) from the left; the collapse symbol is \(right) from the right")

        // With the indicator spinning, each stays where it is.
        indicator.startAnimation(nil)
        panel.layoutSubtreeIfNeeded()
        #expect(try measure(button).centre == collapse.centre)
        #expect(try measure(icon).centre == glass.centre)
    }

    /// The field's placeholder and the text typed start at its leading edge: its alignment is
    /// the natural one, which AppKit resolves by the app's language, to the right in a language
    /// written from right to left. A field made by `init(frame:)` is aligned left in every
    /// language.
    @Test func theFieldsTextStartsAtItsLeadingEdge() async throws {
        let (panel, window) = try await makePanel()
        defer { close(window) }
        panel.layoutSubtreeIfNeeded()
        let field = try #require(panel.descendants(ofType: NSTextField.self).first { $0.isEditable })
        #expect(field.alignment == .natural)
        for text in ["", "Screen"] {
            field.stringValue = text
            let ink = try #require(try Self.ink(of: field), "the field drew its placeholder or its text").box
            #expect(ink.minX < 12, "“\(text)” starts \(ink.minX) from the leading edge")
        }
    }

    /// The opacity-weighted centre of what a view draws and the box around it, in points
    /// from the view's bottom left, on a render at 8×; nil when it draws nothing.
    private static func ink(of view: NSView) throws -> (centre: CGPoint, box: CGRect)? {
        let scale = 8
        let size = view.bounds.size
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int((size.width * CGFloat(scale)).rounded(.up)), pixelsHigh: Int((size.height * CGFloat(scale)).rounded(.up)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 32
        ))
        bitmap.size = size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.bitmapData)
        var total = 0.0, sumX = 0.0, sumY = 0.0
        var minX = Int.max, maxX = -1, minRow = Int.max, maxRow = -1
        for row in 0..<bitmap.pixelsHigh {
            for column in 0..<bitmap.pixelsWide {
                let alpha = Double(data[row * bitmap.bytesPerRow + column * 4 + 3])
                guard alpha > 0 else { continue }
                total += alpha
                sumX += alpha * (Double(column) + 0.5)
                // Rows of the bitmap run from the top.
                sumY += alpha * (Double(bitmap.pixelsHigh - row) - 0.5)
                if alpha > 76 {
                    minX = min(minX, column); maxX = max(maxX, column)
                    minRow = min(minRow, row); maxRow = max(maxRow, row)
                }
            }
        }
        guard total > 0, maxX >= 0 else { return nil }
        let points = 1 / CGFloat(scale)
        return (
            CGPoint(x: sumX / total * points, y: sumY / total * points),
            CGRect(
                x: CGFloat(minX) * points, y: CGFloat(bitmap.pixelsHigh - maxRow - 1) * points,
                width: CGFloat(maxX - minX + 1) * points, height: CGFloat(maxRow - minRow + 1) * points
            )
        )
    }

    /// The filter buttons keep the same distance from the panel's left edge as from its
    /// bottom edge while the panel is compact.
    @Test func filterButtonsHaveEqualLeftAndBottomPadding() async throws {
        let (panel, window) = try await makePanel()
        defer { close(window) }
        panel.layoutSubtreeIfNeeded()

        let buttons = panel.descendants(ofType: NSButton.self).filter { ["Apps", "Marked"].contains($0.title) }
        #expect(buttons.count == 2)
        for button in buttons {
            // Alignment rectangles are the buttons' visible bounds, without bezel shadow.
            let rect = button.convert(button.alignmentRect(forFrame: button.bounds), to: panel)
            #expect(abs(rect.minY - 16) < 0.5, "bottom padding of \(button.title) is \(rect.minY)")
        }
        let apps = try #require(buttons.first { $0.title == "Apps" })
        let appsRect = apps.convert(apps.alignmentRect(forFrame: apps.bounds), to: panel)
        #expect(abs(appsRect.minX - appsRect.minY) < 0.5, "left \(appsRect.minX) and bottom \(appsRect.minY) padding differ")
    }

    /// While the index of words lacks passages, a line along the panel's bottom edge says
    /// so and the results end above it. An image goes to the preview folder when one is
    /// given (`TEST_RUNNER_PREVIEW_DIRECTORY`).
    @Test(.timeLimit(.minutes(1))) func theIndexingLineStandsBelowTheResults() async throws {
        let (panel, window) = try await makePanel()
        defer { close(window) }
        func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
        let field = try #require(descendants(of: panel).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        await type("budget", in: field, of: panel)
        await panel.settled()
        let scrollView = try #require(descendants(of: panel).compactMap { $0 as? NSScrollView }.first)
        let bar = try #require(descendants(of: panel).compactMap { $0 as? NSProgressIndicator }.first { $0.style == .bar })
        #expect(bar.isHiddenOrHasHiddenAncestor)

        panel.showAtRest()
        #expect(panel.frame.width == 900)
        panel.showIndexing((0.4, .recentPictures))
        await panel.settled()
        #expect(!bar.isHiddenOrHasHiddenAncestor)
        #expect(bar.doubleValue == 0.4)
        // The note says which wait it is: the last minutes' pictures alone, or indexing in general.
        let note = try #require(descendants(of: panel).compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("Some search results") })
        #expect(note.stringValue == "Some search results from the last few minutes may not be available yet.")
        panel.showIndexing((0.5, .indexing))
        #expect(note.stringValue.hasSuffix("is indexing."))
        panel.showIndexing((0.4, .recentPictures))
        await panel.settled()
        let barFrame = bar.convert(bar.bounds, to: panel)
        let resultsFrame = scrollView.convert(scrollView.bounds, to: panel)
        #expect(panel.bounds.contains(barFrame))
        // The bar ends as far from the right edge as the words start from the left.
        let filter = try #require(descendants(of: panel).compactMap { $0 as? NSButton }.first { $0.title == "Apps" })
        #expect(abs((panel.bounds.maxX - barFrame.maxX) - filter.convert(filter.bounds, to: panel).minX) < 0.5)
        #expect(!resultsFrame.intersects(barFrame))

        if let directory = ProcessInfo.processInfo.environment["PREVIEW_DIRECTORY"] {
            for (name, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let appearance = try #require(NSAppearance(named: appearanceName))
                window.appearance = appearance
                window.displayIfNeeded()
                let bitmap = try #require(panel.bitmapImageRepForCachingDisplay(in: panel.bounds))
                appearance.performAsCurrentDrawingAppearance { panel.cacheDisplay(in: panel.bounds, to: bitmap) }
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: directory).appending(path: "search-indexing-\(name).png"))
            }
        }

        panel.showIndexing(nil)
        await panel.settled()
        #expect(bar.isHiddenOrHasHiddenAncestor)
        let restored = scrollView.convert(scrollView.bounds, to: panel)
        #expect(restored.minY == panel.bounds.minY || restored.maxY == panel.bounds.maxY)
    }

    /// Results never end at an invisible line. Each edge of the results is the panel's own
    /// edge, or has a line along it with a row of the panel beyond: the field and the
    /// filters above, and the indexing row below while it shows. Images of the scrolled
    /// results with the row go to the preview folder when one is given.
    @Test(.timeLimit(.minutes(1))) func theResultsEndAtALineOrAtThePanelsEdge() async throws {
        let directory = TemporaryFolder.current.appending(path: "LibraryTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try await insertThumbnails(24, startingAt: start, in: library)
        for id in Int64(1)...24 {
            let date = start.addingTimeInterval(Double(id) * 600)
            try await library.insert(frontWindow(
                id: id, bundleID: "app\(id)", appName: "App \(id)", windowTitle: nil, url: nil, displayID: 1, startDate: date, endDate: date
            ))
            try await library.insert(FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: Int(id - 1), windowSpanID: id))
            let content = FrameContent(lines: [FrameContent.Line(text: "budget \(id)", box: CGRect(x: 0.1, y: 0.1, width: 0.03 * Double(id), height: 0.02))])
            try await library.setReading(content.partitioned(byFrontWindow: CGRect(x: 0, y: 0, width: 1, height: 1)).reading, forFrame: id)
        }
        let (panel, window) = try await makePanel(library: library, pictureEncoder: nil)
        defer { close(window) }
        func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
        func frame(of view: NSView) -> NSRect { view.convert(view.bounds, to: panel) }
        let field = try #require(descendants(of: panel).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        let scrollView = try #require(descendants(of: panel).compactMap { $0 as? NSScrollView }.first)
        let bar = try #require(descendants(of: panel).compactMap { $0 as? NSProgressIndicator }.first { $0.style == .bar })
        let filter = try #require(descendants(of: panel).compactMap { $0 as? NSButton }.first { $0.title == "Apps" })
        /// The lines that show, each as wide as the panel. A separator draws its line in
        /// its alignment rectangle, in the middle of a taller frame.
        func lines() -> [NSRect] {
            descendants(of: panel).compactMap { $0 as? NSBox }
                .filter { $0.boxType == .separator && !$0.isHiddenOrHasHiddenAncestor && $0.alphaValue == 1 }
                .map { $0.convert($0.alignmentRect(forFrame: $0.bounds), to: panel) }
                .filter { $0.minX == panel.bounds.minX && $0.maxX == panel.bounds.maxX }
        }
        /// Whether a line lies along the results' top or bottom edge, inside the results.
        func hasLine(alongTop isTop: Bool) -> Bool {
            let results = frame(of: scrollView)
            return lines().contains { $0.height == 1 && (isTop ? $0.maxY == results.maxY : $0.minY == results.minY) }
        }
        func search(_ text: String) async {
            await type(text, in: field, of: panel)
            await panel.settled()
        }
        /// Lays the window out, as its next display would: the grid sizes itself only then.
        func showIndexing(_ fraction: Double?) async {
            panel.showIndexing(fraction.map { ($0, .indexing) })
            await panel.settled()
            window.contentView?.layoutSubtreeIfNeeded()
        }
        panel.showAtRest()
        await search("budget")
        await showIndexing(nil)
        let collectionView = try #require(scrollView.documentView as? NSCollectionView)
        #expect(collectionView.numberOfItems(inSection: 0) == 24)
        #expect(collectionView.frame.height > scrollView.contentSize.height, "the results scroll")

        // No indexing row: the filters stand above the results, and nothing below.
        #expect(!scrollView.isHidden && frame(of: filter).minY > frame(of: scrollView).maxY)
        #expect(hasLine(alongTop: true), "lines \(lines()), results \(frame(of: scrollView))")
        #expect(frame(of: scrollView).minY == panel.bounds.minY)
        #expect(lines().count == 1)

        // The indexing row shows: it stands below the results, across a line.
        await showIndexing(0.4)
        #expect(!bar.isHiddenOrHasHiddenAncestor && frame(of: bar).maxY < frame(of: scrollView).minY)
        #expect(hasLine(alongTop: true) && hasLine(alongTop: false))
        #expect(lines().count == 2)
        collectionView.scroll(NSPoint(x: 0, y: 70))
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(panel, appearance: appearance, name: "search-results-above-indexing-\(name)")
        }

        // Nothing found: there are no results to end anywhere, and no lines.
        await search("zebra")
        await showIndexing(0.4)
        #expect(scrollView.isHidden && !bar.isHiddenOrHasHiddenAncestor)
        #expect(lines().isEmpty)

        // The row goes: the results end at the panel's edge again, and the line goes with it.
        await search("budget")
        await showIndexing(nil)
        #expect(bar.isHiddenOrHasHiddenAncestor)
        #expect(frame(of: scrollView).minY == panel.bounds.minY)
        #expect(hasLine(alongTop: true) && lines().count == 1)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(panel, appearance: appearance, name: "search-results-\(name)")
        }
    }

    /// The indicator spins from the moment the query changes, through the pause for typing,
    /// until the results are shown; "No results" is not said while it spins. Results of the
    /// same query found again stay in the list, moved to their new places.
    @Test(.timeLimit(.minutes(1))) func theIndicatorSpinsUntilTheResultsAreFinal() async throws {
        let directory = TemporaryFolder.current.appending(path: "LibraryTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try await insertThumbnails(3, startingAt: start, in: library)
        func record(_ id: Int64, _ text: String, width: CGFloat) async throws {
            let date = start.addingTimeInterval(Double(id) * 600)
            try await library.insert(frontWindow(
                id: id, bundleID: "app\(id)", appName: "App \(id)", windowTitle: nil, url: nil, displayID: 1, startDate: date, endDate: date
            ))
            try await library.insert(FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: Int(id - 1), windowSpanID: id))
            let content = FrameContent(lines: [FrameContent.Line(text: text, box: CGRect(x: 0.1, y: 0.1, width: width, height: 0.02))])
            try await library.setReading(content.partitioned(byFrontWindow: CGRect(x: 0, y: 0, width: 1, height: 1)).reading, forFrame: id)
        }
        try await record(1, "budget for the trip and other plans", width: 0.5)
        try await record(2, "budget", width: 0.1)
        let (panel, window) = try await makePanel(library: library, pictureEncoder: nil)
        defer { close(window) }
        func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
        let field = try #require(descendants(of: panel).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        _ = try #require(descendants(of: panel).compactMap { $0 as? NSProgressIndicator }.first { $0.style == .spinning })
        // The title that says nothing was found, whatever it names.
        func empty() -> NSTextField? { descendants(of: panel).compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("No Results") } }
        #expect(!panel.isSearching)

        field.stringValue = "zebra"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        #expect(panel.isSearching && empty()?.isHiddenOrHasHiddenAncestor != false)
        await clock.advance(by: .milliseconds(200))
        await panel.settled()
        #expect(!panel.isSearching && empty()?.isHiddenOrHasHiddenAncestor == false)
        #expect(empty()?.stringValue == "No Results for “zebra”")

        field.stringValue = "budget"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        #expect(panel.isSearching && empty()?.isHiddenOrHasHiddenAncestor != false)
        await clock.advance(by: .milliseconds(200))
        await panel.settled()
        #expect(!panel.isSearching)
        let collectionView = try #require(descendants(of: panel).compactMap { $0 as? NSCollectionView }.first)
        #expect(collectionView.numberOfItems(inSection: 0) == 2)

        // Found again with one more result, which comes first: the list changes in place.
        try await record(3, "budget budget", width: 0.2)
        panel.refresh()
        #expect(panel.isSearching)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(panel, appearance: appearance, name: "search-searching-\(name)")
        }
        await panel.settled()
        #expect(!panel.isSearching && empty()?.isHiddenOrHasHiddenAncestor != false)
        #expect(collectionView.numberOfItems(inSection: 0) == 3)
    }

    /// A library with seven moments that hold "budget", and a panel on it.
    private func makePanelWithBudgets(spelling: SearchSpelling = .none) async throws -> (SearchPanelView, NSWindow, Library) {
        let directory = TemporaryFolder.current.appending(path: "LibraryTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try await insertThumbnails(7, startingAt: start, in: library)
        for id in Int64(1)...7 {
            let date = start.addingTimeInterval(Double(id) * 600)
            try await library.insert(frontWindow(
                id: id, bundleID: "app\(id)", appName: "App \(id)", windowTitle: nil, url: nil, displayID: 1, startDate: date, endDate: date
            ))
            try await library.insert(FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: Int(id - 1), windowSpanID: id))
            let content = FrameContent(lines: [FrameContent.Line(text: "budget \(id)", box: CGRect(x: 0.1, y: 0.1, width: 0.03 * Double(id), height: 0.02))])
            try await library.setReading(content.partitioned(byFrontWindow: CGRect(x: 0, y: 0, width: 1, height: 1)).reading, forFrame: id)
        }
        let (panel, window, _) = try await makePanel(library: library, pictureEncoder: nil, offersTokens: true, spelling: spelling)
        return (panel, window, library)
    }

    @Test(.timeLimit(.minutes(1))) func thePanelKeepsTheTypedWordsAndShowsBothSearchesInOrder() async throws {
        let spelling = SearchSpelling { word in word == "buddgget" ? .init(correction: "budget") : nil }
        let (panel, window, library) = try await makePanelWithBudgets(spelling: spelling)
        defer { close(window) }
        let field = try #require(panel.descendants(ofType: NSTextField.self).first { $0.isEditable })
        for (index, text) in ["budget plan north", "budget plan south", "plan a", "plan b"].enumerated() {
            let line = FrameContent.Line(
                text: text, box: CGRect(x: 0.1, y: 0.1, width: 0.1 * Double(index + 1), height: 0.02), isInFrontWindow: true
            )
            try await library.setReading(FrameContent(lines: [line]).reading, forFrame: Int64(index + 1))
        }
        let typed = "buddgget plan"
        let first = try await library.search(SearchQuery(text: "budget plan")).map(\.id)
        let original = try await library.search(SearchQuery(text: typed)).map(\.id)
        #expect(Set(first) == [.frame(1), .frame(2)])
        #expect(Set(original) == [.frame(1), .frame(2), .frame(3), .frame(4)])
        #expect(original.first != first.first)
        panel.showAtRest()
        await type(typed, in: field, of: panel)
        await panel.settled()
        #expect(TextFieldTokens.text(in: field) == typed)
        #expect(panel.query.text == typed)
        #expect(panel.resultIDs == first + original.filter { !first.contains($0) })
    }

    @Test func aCloseTypedMatchCanFollowAWeakerCorrection() {
        func match(_ id: Int64, probability: Float) -> SearchResult {
            let moment = SearchMoment(place: .span(id, bundleID: nil), date: .now)
            var result = SearchResult(moment: moment, matches: [])
            result.answerProbability = probability
            return result
        }
        let weaker = match(1, probability: 0.2)
        let close = match(2, probability: 0.9)
        let ranked = SearchResults(
            first: (SearchQuery(text: "cat"), [weaker]),
            second: (SearchQuery(text: "cot"), [close, match(1, probability: 0.1)])
        )
        #expect(ranked.ordered.map(\.id) == [weaker.id, close.id])
        #expect(SearchPanelView.closeCount(in: ranked.ordered) == nil)
        #expect(SearchPanelView.closeCount(in: [close, weaker]) == 1)
        #expect(SearchPanelView.closeCount(in: [weaker]) == 0)
    }

    /// A correct word the library lacks can be what the user meant: the first five typed
    /// results follow the first page of corrected ones, and a moment both found shows once.
    @Test func theTypedResultsFollowTheFirstTenCorrectedOnes() {
        func match(_ id: Int64) -> SearchResult { SearchResult(moment: SearchMoment(place: .span(id, bundleID: nil), date: .now), matches: []) }
        let corrected = (1...14).map { match(Int64($0)) }
        let typed = [match(3), match(12), match(20), match(21), match(22), match(23), match(24), match(25)]
        let ranked = SearchResults(first: (SearchQuery(text: "pity"), corrected), second: (SearchQuery(text: "pitaya"), typed))
        let order: [Int64] = Array(1...10) + [12, 20, 21, 22, 23, 11, 13, 14, 24, 25]
        #expect(ranked.ordered.map(\.id) == order.map { match($0).id })
    }

    /// Once the second stage has judged the results, those no model judged to answer the
    /// query stand under a heading; before it there is none. With none judged close the list
    /// starts with the heading; with all judged close there is none. VoiceOver reads it as a
    /// heading, and it is not a result to choose.
    @Test func theResultsNotJudgedCloseStandUnderAHeading() async throws {
        let (panel, window, library) = try await makePanelWithBudgets()
        defer { close(window) }
        let collectionView = try #require(panel.descendants(ofType: NSCollectionView.self).first)
        let header = NSCollectionView.elementKindSectionHeader
        func headingFrame() -> NSRect? {
            collectionView.layoutAttributesForSupplementaryElement(ofKind: header, at: IndexPath(item: 0, section: 1))?.frame
        }
        // The heading as the grid is given it and placed: the results lie outside the compact
        // panel's visible part, so the grid makes no views for them on its own.
        func heading() -> SearchResultsHeading? {
            let view = panel.collectionView(collectionView, viewForSupplementaryElementOfKind: header, at: IndexPath(item: 0, section: 1))
            let attributes = collectionView.layoutAttributesForSupplementaryElement(ofKind: header, at: IndexPath(item: 0, section: 1))
            attributes.map { (view as? SearchResultsHeading)?.apply($0) }
            return view as? SearchResultsHeading
        }
        func itemFrames(inSection section: Int) -> [NSRect] {
            (0..<collectionView.numberOfItems(inSection: section)).compactMap {
                collectionView.layoutAttributesForItem(at: IndexPath(item: $0, section: section))?.frame
            }
        }
        func show(_ results: [SearchResult], closeCount: Int?) {
            panel.show(results, of: SearchQuery(text: "budget"), closeCount: closeCount)
            window.contentView?.layoutSubtreeIfNeeded()
            collectionView.layoutSubtreeIfNeeded()
        }
        panel.showAtRest()
        let found = try await library.search(SearchQuery(text: "budget"))
        #expect(found.count == 7)

        // The first stage's list: one group, no heading.
        show(found, closeCount: nil)
        #expect(collectionView.numberOfItems(inSection: 0) == 7 && collectionView.numberOfItems(inSection: 1) == 0)
        #expect(headingFrame().map { $0.height == 0 } ?? true)

        // The second stage's: three judged close, the rest under the heading.
        let ranked = Array(found.reversed())
        show(ranked, closeCount: 3)
        #expect(collectionView.numberOfItems(inSection: 0) == 3 && collectionView.numberOfItems(inSection: 1) == 4)
        let between = try #require(headingFrame())
        // The collection view is flipped: what is lower on screen has a greater y.
        #expect(between.height == SearchResultsHeading.height(noneClose: false))
        #expect(between.minY >= itemFrames(inSection: 0).map(\.maxY).max()! && between.maxY <= itemFrames(inSection: 1).map(\.minY).min()!)
        let shown = try #require(heading())
        #expect(shown.accessibilityRole() == .headingRole && shown.accessibilityLabel() == "Other Results" && shown.isAccessibilityElement())
        func note(of heading: SearchResultsHeading?) -> NSTextField? {
            heading?.descendants(ofType: NSTextField.self).first { $0.stringValue == "No Close Matches" }
        }
        #expect(note(of: shown)?.isHidden == true)
        #expect(!(try #require(shown.descendants(ofType: NSBox.self).first)).isHidden)
        // The heading is no result: neither a click nor the keyboard can choose it.
        #expect(collectionView.indexPathForItem(at: NSPoint(x: between.midX, y: between.midY)) == nil)

        // None judged close: the list starts with the heading, with no line above it.
        show(ranked, closeCount: 0)
        #expect(collectionView.numberOfItems(inSection: 0) == 0 && collectionView.numberOfItems(inSection: 1) == 7)
        let first = try #require(headingFrame())
        #expect(first.minY == 0 && first.maxY <= itemFrames(inSection: 1).map(\.minY).min()!)
        #expect(try #require(heading()?.descendants(ofType: NSBox.self).first).isHidden)
        // And a note above its title says that no result was judged close.
        #expect(first.height == SearchResultsHeading.height(noneClose: true))
        #expect(note(of: heading())?.isHidden == false && heading()?.accessibilityLabel() == "No Close Matches, Other Results")

        // All judged close: there is nothing to head.
        show(ranked, closeCount: 7)
        #expect(collectionView.numberOfItems(inSection: 1) == 0 && headingFrame().map { $0.height == 0 } ?? true)
    }

    /// The heading comes in with the second stage's order, in the one animation that moves
    /// the results. Images of the panel with it go to the preview folder when one is given.
    @Test(.timeLimit(.minutes(1))) func theHeadingComesInWithTheNewOrder() async throws {
        let (panel, window, library) = try await makePanelWithBudgets()
        defer { close(window) }
        let field = try #require(panel.descendants(ofType: NSTextField.self).first { $0.isEditable })
        let collectionView = try #require(panel.descendants(ofType: NSCollectionView.self).first)
        panel.showAtRest()
        await type("budget", in: field, of: panel)
        await panel.settled()
        let ranked = Array(try await library.search(SearchQuery(text: "budget")).reversed())
        for (closeCount, name) in [(3, "search-results-heading"), (0, "search-results-heading-first")] {
            panel.show(ranked, of: panel.query, closeCount: closeCount)
            await panel.settled()
            window.contentView?.layoutSubtreeIfNeeded()
            let expected = try #require(collectionView.layoutAttributesForSupplementaryElement(
                ofKind: NSCollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: 1)
            )).frame
            func shownHeading() -> SearchResultsHeading? {
                collectionView.descendants(ofType: SearchResultsHeading.self).first { !$0.isHiddenOrHasHiddenAncestor && $0.frame == expected }
            }
            let heading = try #require(shownHeading())
            #expect(heading.alphaValue == 1 && heading.frame.height == SearchResultsHeading.height(noneClose: closeCount == 0))
            #expect(collectionView.numberOfItems(inSection: 0) == closeCount)
            #expect(heading.descendants(ofType: NSBox.self).first?.isHidden == (closeCount == 0))
            // The heading shown, kept from the list before, says whether any result is close.
            #expect(heading.accessibilityLabel() == (closeCount == 0 ? "No Close Matches, Other Results" : "Other Results"))
            for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                try PreviewImage.write(panel, appearance: appearance, name: "\(name)-\(appearanceName)")
            }
        }
    }

    /// How one list of results becomes another: what goes, what comes, and where each of the
    /// rest moves, named even when its place number stays.
    @Test func theChangesBetweenTwoListsNameEveryResultThatStays() {
        let changes = SearchPanelView.changes(from: [1, 2, 3, 4], to: [3, 1, 5, 2])
        #expect(changes.deleted == [3])
        #expect(changes.inserted == [2])
        #expect(changes.moved.map { [$0.from, $0.to] } == [[0, 1], [1, 3], [2, 0]])
        #expect(SearchPanelView.changes(from: [7, 8], to: [7, 8]).moved.map { [$0.from, $0.to] } == [[0, 0], [1, 1]])
    }

    /// A picture that matched is shown whole with some of what is around it and an outline
    /// that stays inside the thumbnail; a picture that is the whole screen has no outline.
    @Test func aMatchedPictureIsShownWholeAndOutlined() {
        let imageSize = CGSize(width: 3840, height: 2160)
        let thumbnail = CGRect(x: 0, y: 0, width: SearchThumbnail.pointSize.width * 2, height: SearchThumbnail.pointSize.height * 2)
        let boxes = [
            CGRect(x: 0.3, y: 0.3, width: 0.2, height: 0.25), CGRect(x: 0, y: 0, width: 0.1, height: 0.6),
            CGRect(x: 0.02, y: 0.05, width: 0.96, height: 0.4), CGRect(x: 0.9, y: 0.9, width: 0.1, height: 0.1),
            CGRect(x: 0.4, y: 0.4, width: 0.01, height: 0.01),
        ]
        for box in boxes {
            let layout = SearchThumbnail.layout(imageSize: imageSize, matches: [], pictureBox: box, scale: 2)
            let pixels = CGRect(x: box.minX * imageSize.width, y: box.minY * imageSize.height, width: box.width * imageSize.width, height: box.height * imageSize.height)
            #expect(CGRect(origin: .zero, size: imageSize).contains(layout.crop), "\(box)")
            // A picture wider than the thumbnail's shape allows is shown at the screen's full height.
            #expect(
                layout.crop.insetBy(dx: -0.5, dy: -0.5).contains(pixels) || layout.crop.height == imageSize.height,
                "the part shown \(layout.crop) holds \(pixels)"
            )
            #expect(layout.drawRect.insetBy(dx: -0.5, dy: -0.5).contains(thumbnail), "\(box)")
            #expect(layout.outlines.count == 1)
            #expect(layout.outlines.allSatisfy { thumbnail.contains($0) }, "\(layout.outlines)")
        }
        let whole = SearchThumbnail.layout(imageSize: imageSize, matches: [], pictureBox: CGRect(x: 0, y: 0, width: 1, height: 1), scale: 2)
        #expect(whole.outlines.isEmpty)
        #expect(whole.crop == CGRect(origin: .zero, size: imageSize))
        // A line that matched decides the part shown; the picture is not looked for then.
        let line = CGRect(x: 0.5, y: 0.5, width: 0.1, height: 0.01)
        let byText = SearchThumbnail.layout(imageSize: imageSize, matches: [line], pictureBox: nil, scale: 2)
        #expect(abs(byText.crop.width - imageSize.width * 0.15) < 0.5)
        #expect(byText.outlines.count == 1 && thumbnail.contains(byText.outlines[0]))
    }

    /// A long matched line is shown whole, with a margin of a line's height on each side,
    /// wherever it stands: the words searched for may be anywhere in it.
    @Test func aLongMatchedLineIsShownWhole() {
        let imageSize = CGSize(width: 2880, height: 1800)
        for line in [CGRect(x: 0.02, y: 0.3, width: 0.6, height: 0.012), CGRect(x: 0.5, y: 0.9, width: 0.45, height: 0.015), CGRect(x: 0, y: 0, width: 1, height: 0.01)] {
            let layout = SearchThumbnail.layout(imageSize: imageSize, matches: [line], pictureBox: nil, scale: 2)
            let margin = line.height * imageSize.height
            let pixels = CGRect(x: line.minX * imageSize.width, y: line.minY * imageSize.height, width: line.width * imageSize.width, height: line.height * imageSize.height)
            let withMargin = pixels.insetBy(dx: -margin, dy: 0).intersection(CGRect(origin: .zero, size: imageSize))
            #expect(layout.crop.insetBy(dx: -0.5, dy: -0.5).contains(withMargin), "\(line): \(layout.crop) holds \(withMargin)")
            #expect(CGRect(origin: .zero, size: imageSize).contains(layout.crop))
        }
    }

    /// The panel with results found by words, a picture the model is sure of among them,
    /// and pictures it is less sure of at the end. It needs the picture models for the
    /// query (`TEST_RUNNER_PICTURE_MODEL_DIRECTORY`); the screens and how well each
    /// picture fits the query are made here. Images go to the preview folder when one is given.
    @Test(.timeLimit(.minutes(60)), .enabled(if: ProcessInfo.processInfo.environment["PICTURE_MODEL_DIRECTORY"] != nil))
    func picturesThatMatchStandAmongTheResults() async throws {
        let directory = TemporaryFolder.current.appending(path: "LibraryTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let model = PictureModel.standard
        let modelDirectory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PICTURE_MODEL_DIRECTORY"] ?? "")
        let encoder = PictureQueryEncoder(model: model, directory: modelDirectory)
        try await library.preparePictures(for: try await model.provenance(in: modelDirectory), ranges: model.vectorRanges)
        let query = "sailboat"
        let queryVector = try await encoder.vector(forQuery: query)

        // Six screens of one chunk: two say the word, four show a picture. The fourth
        // picture fits the query well; the others less and less.
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let pictureBox = CGRect(x: 0.42, y: 0.3, width: 0.3, height: 0.4)
        let screens: [(app: String, name: String, lines: [String], scene: PreviewScene?, cosine: Float?)] = [
            ("com.apple.Notes", "Notes", ["Weekend plan", "Rent a sailboat at the harbor before noon"], nil, nil),
            ("com.apple.Safari", "Safari", ["Sailing lessons", "Learn to handle a small sailboat in two days"], nil, nil),
            ("com.apple.Photos", "Photos", ["Summer 2026"], .sailboat, 0.175),
            ("com.apple.Safari", "Safari", ["Lake cabins to rent"], .lake, 0.140),
            ("com.apple.Preview", "Preview", ["Trip ideas"], .mountains, 0.130),
            ("com.apple.Safari", "Safari", ["Farmers market"], .fruit, 0.120),
        ]
        let path = "preview.mov"
        let writer = try await ChunkWriter(url: library.location.chunkURL(relativePath: path), width: 1920, height: 1080)
        try await library.insert(ChunkRecord(id: 1, relativePath: path, displayID: 1, width: 1920, height: 1080, startDate: start))
        for (offset, screen) in screens.enumerated() {
            let id = Int64(offset + 1)
            let date = start.addingTimeInterval(Double(offset) * 3600)
            _ = try await writer.append(PreviewScene.screen(lines: screen.lines, scene: screen.scene, in: pictureBox))
            try await library.insert(frontWindow(
                id: id, bundleID: screen.app, appName: screen.name, windowTitle: screen.lines[0], url: nil, displayID: 1, startDate: date, endDate: date
            ))
            try await library.insert(FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: offset, windowSpanID: id))
            let lines = screen.lines.enumerated().map { index, text in
                FrameContent.Line(text: text, box: PreviewScene.lineBox(index, text: text))
            }
            try await library.setReading(
                FrameContent(lines: lines).partitioned(byFrontWindow: CGRect(x: 0, y: 0, width: 1, height: 1)).reading, forFrame: id
            )
            if let cosine = screen.cosine {
                let vector = PreviewScene.unitVector(at: cosine, to: queryVector, seed: UInt64(id))
                try await library.setPictures(
                    [FramePicture(hash: Data(repeating: UInt8(id), count: 32), vector: model.vectorRanges.coded(vector), box: pictureBox)], forFrame: id
                )
            }
        }
        _ = try await writer.finish()
        try await library.sealChunk(id: 1, frameCount: screens.count, byteCount: 0)

        let (panel, window) = try await makePanel(library: library, pictureEncoder: encoder)
        defer { close(window) }
        func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
        let field = try #require(descendants(of: panel).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        await type(query, in: field, of: panel)
        panel.showAtRest()
        let collectionView = try #require(descendants(of: panel).compactMap { $0 as? NSCollectionView }.first)
        func thumbnails() -> [NSImageView] {
            descendants(of: collectionView).compactMap { $0 as? NSImageView }.filter { $0.frame.size == SearchThumbnail.pointSize }
        }
        // The query model loads and the thumbnails are decoded in the background, as long as
        // that takes; the test's time limit ends a wait for what never comes.
        await panel.settled()
        while collectionView.numberOfItems(inSection: 0) < screens.count || thumbnails().contains(where: { $0.image == nil }) {
            try await Task.sleep(for: .milliseconds(200))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        #expect(collectionView.numberOfItems(inSection: 0) == screens.count)
        #expect(thumbnails().count == screens.count && thumbnails().allSatisfy { $0.image != nil })

        let results = try await library.search(SearchQuery(text: query), pictures: { try await PictureSearch(library: library, encoder: encoder).matches(for: query, in: $1, limit: $0) })
        // The screens with the word and the picture the model is sure of come first; the
        // other pictures follow, the likeliest first.
        #expect(Set(results.prefix(3).map(\.frame?.id)) == [1, 2, 3])
        #expect(results.suffix(3).map(\.frame?.id) == [4, 5, 6])
        #expect(results.filter { $0.pictureBox != nil }.compactMap(\.frame?.id).sorted() == [3, 4, 5, 6])

        if let preview = ProcessInfo.processInfo.environment["PREVIEW_DIRECTORY"] {
            for (name, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let appearance = try #require(NSAppearance(named: appearanceName))
                window.appearance = appearance
                window.displayIfNeeded()
                let bitmap = try #require(panel.bitmapImageRepForCachingDisplay(in: panel.bounds))
                appearance.performAsCurrentDrawingAppearance { panel.cacheDisplay(in: panel.bounds, to: bitmap) }
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: preview).appending(path: "search-picture-results-\(name).png"))
            }
        }
    }
}

/// Screens made for the preview of picture results: a window with a heading, lines of
/// text and, on some, a drawn picture.
private enum PreviewScene {
    case sailboat, lake, mountains, fruit

    private static let width = 1920, height = 1080
    private static let fontSize: CGFloat = 30

    /// Where line `index` is drawn, as a unit rectangle with a top-left origin.
    static func lineBox(_ index: Int, text: String) -> CGRect {
        let size = NSAttributedString(string: text, attributes: [.font: font(index)]).size()
        return CGRect(
            x: 120 / CGFloat(width), y: (150 + CGFloat(index) * 70) / CGFloat(height),
            width: size.width / CGFloat(width), height: size.height / CGFloat(height)
        )
    }

    private static func font(_ index: Int) -> NSFont {
        index == 0 ? .systemFont(ofSize: fontSize * 1.4, weight: .bold) : .systemFont(ofSize: fontSize)
    }

    static func screen(lines: [String], scene: PreviewScene?, in box: CGRect) -> CVReadOnlyPixelBuffer {
        TestImages.pixelBuffer(width: width, height: height) { context in
            let full = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(CGColor(gray: 0.93, alpha: 1))
            context.fill(CGRect(x: 0, y: full.height - 90, width: full.width, height: 90))
            for (offset, color) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
                context.setFillColor(color.cgColor)
                context.fillEllipse(in: CGRect(x: 36 + CGFloat(offset) * 40, y: full.height - 58, width: 24, height: 24))
            }
            for (index, line) in lines.enumerated() {
                let box = lineBox(index, text: line)
                NSAttributedString(string: line, attributes: [.font: font(index), .foregroundColor: NSColor.black])
                    .draw(at: CGPoint(x: box.minX * full.width, y: full.height - box.maxY * full.height))
            }
            guard let scene else { return }
            let rect = CGRect(
                x: box.minX * full.width, y: full.height - box.maxY * full.height, width: box.width * full.width, height: box.height * full.height
            )
            context.saveGState()
            context.clip(to: rect)
            scene.draw(in: rect, context: context)
            context.restoreGState()
        }
    }

    private func draw(in rect: CGRect, context: CGContext) {
        func gradient(_ colors: [NSColor], from: CGFloat, to: CGFloat) {
            let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors.map(\.cgColor) as CFArray, locations: nil)!
            context.saveGState()
            context.clip(to: CGRect(x: rect.minX, y: rect.minY + rect.height * from, width: rect.width, height: rect.height * (to - from)))
            context.drawLinearGradient(
                gradient, start: CGPoint(x: rect.midX, y: rect.minY + rect.height * to), end: CGPoint(x: rect.midX, y: rect.minY + rect.height * from), options: []
            )
            context.restoreGState()
        }
        func polygon(_ points: [(CGFloat, CGFloat)], _ color: NSColor) {
            context.setFillColor(color.cgColor)
            context.beginPath()
            for (index, point) in points.enumerated() {
                let position = CGPoint(x: rect.minX + rect.width * point.0, y: rect.minY + rect.height * point.1)
                if index == 0 { context.move(to: position) } else { context.addLine(to: position) }
            }
            context.closePath()
            context.fillPath()
        }
        func disc(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ color: NSColor) {
            context.setFillColor(color.cgColor)
            let size = rect.width * radius
            context.fillEllipse(in: CGRect(x: rect.minX + rect.width * x - size, y: rect.minY + rect.height * y - size, width: size * 2, height: size * 2))
        }
        switch self {
        case .sailboat:
            gradient([NSColor(red: 0.45, green: 0.70, blue: 0.95, alpha: 1), NSColor(red: 0.99, green: 0.80, blue: 0.60, alpha: 1)], from: 0.4, to: 1)
            gradient([NSColor(red: 0.20, green: 0.50, blue: 0.70, alpha: 1), NSColor(red: 0.05, green: 0.25, blue: 0.45, alpha: 1)], from: 0, to: 0.4)
            disc(0.78, 0.78, 0.06, NSColor(red: 1, green: 0.95, blue: 0.75, alpha: 1))
            polygon([(0.46, 0.44), (0.46, 0.88), (0.24, 0.44)], .white)
            polygon([(0.49, 0.44), (0.49, 0.80), (0.66, 0.44)], NSColor(white: 0.92, alpha: 1))
            polygon([(0.22, 0.40), (0.70, 0.40), (0.62, 0.30), (0.30, 0.30)], NSColor(red: 0.55, green: 0.20, blue: 0.15, alpha: 1))
        case .lake:
            gradient([NSColor(red: 0.55, green: 0.75, blue: 0.95, alpha: 1), NSColor(red: 0.85, green: 0.92, blue: 0.98, alpha: 1)], from: 0.5, to: 1)
            polygon([(0, 0.5), (0.3, 0.72), (0.55, 0.5)], NSColor(red: 0.25, green: 0.45, blue: 0.30, alpha: 1))
            polygon([(0.4, 0.5), (0.75, 0.68), (1, 0.5)], NSColor(red: 0.20, green: 0.40, blue: 0.28, alpha: 1))
            gradient([NSColor(red: 0.35, green: 0.60, blue: 0.75, alpha: 1), NSColor(red: 0.15, green: 0.35, blue: 0.50, alpha: 1)], from: 0, to: 0.5)
            polygon([(0.60, 0.50), (0.60, 0.62), (0.72, 0.62), (0.72, 0.50)], NSColor(red: 0.50, green: 0.32, blue: 0.20, alpha: 1))
            polygon([(0.58, 0.62), (0.66, 0.70), (0.74, 0.62)], NSColor(red: 0.35, green: 0.18, blue: 0.12, alpha: 1))
        case .mountains:
            gradient([NSColor(red: 0.30, green: 0.45, blue: 0.80, alpha: 1), NSColor(red: 0.80, green: 0.88, blue: 0.98, alpha: 1)], from: 0.3, to: 1)
            polygon([(0, 0.3), (0.28, 0.85), (0.56, 0.3)], NSColor(white: 0.55, alpha: 1))
            polygon([(0.20, 0.69), (0.28, 0.85), (0.36, 0.69)], .white)
            polygon([(0.35, 0.3), (0.68, 0.75), (1, 0.3)], NSColor(white: 0.42, alpha: 1))
            polygon([(0, 0), (0, 0.3), (1, 0.3), (1, 0)], NSColor(red: 0.30, green: 0.55, blue: 0.30, alpha: 1))
        case .fruit:
            polygon([(0, 0), (0, 1), (1, 1), (1, 0)], NSColor(red: 0.96, green: 0.93, blue: 0.86, alpha: 1))
            disc(0.36, 0.55, 0.13, NSColor(red: 0.85, green: 0.15, blue: 0.15, alpha: 1))
            disc(0.62, 0.55, 0.13, NSColor(red: 0.98, green: 0.60, blue: 0.10, alpha: 1))
            disc(0.49, 0.72, 0.12, NSColor(red: 0.55, green: 0.75, blue: 0.20, alpha: 1))
            polygon([(0.14, 0.45), (0.86, 0.45), (0.72, 0.14), (0.28, 0.14)], NSColor(red: 0.45, green: 0.30, blue: 0.20, alpha: 1))
        }
    }

    /// A unit vector whose cosine with `vector` is `cosine`: as much of `vector` as that,
    /// and the rest from a direction at right angles to it.
    static func unitVector(at cosine: Float, to vector: [Float], seed: UInt64) -> [Float] {
        var state = seed &* 0x9E37_79B9_7F4A_7C15 &+ 1
        var other = vector.map { _ -> Float in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(state >> 40) / Float(1 << 24) - 0.5
        }
        let along = zip(other, vector).reduce(0) { $0 + $1.0 * $1.1 }
        for index in other.indices { other[index] -= along * vector[index] }
        let length = other.reduce(0) { $0 + $1 * $1 }.squareRoot()
        let across = (1 - cosine * cosine).squareRoot()
        return zip(vector, other).map { cosine * $0 + across * $1 / length }
    }
}
