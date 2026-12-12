import AppKit
import Testing
@testable import App

/// A result of the search panel: the name of its app, and its thumbnail's states.
@Suite(.temporaryFolder) @MainActor struct SearchResultItemTests {
    private func makeServices() async throws -> AppServices {
        let directory = TemporaryFolder.current.appending(path: "LibraryTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        return await AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "SearchResultItemTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: .test()
        )
    }

    private func result(bundleID: String, appName: String, windowTitle: String? = nil, id: Int64 = 1) -> SearchResult {
        let frame = FrameReference(
            id: id, date: Date(timeIntervalSinceReferenceDate: 800_000_000), chunkRelativePath: "missing.mov", chunkIndex: 0,
            bundleID: bundleID, appName: appName, windowTitle: windowTitle, url: nil
        )
        return SearchResult(frame: frame, date: frame.date, matches: [])
    }

    private func name(of item: SearchResultItem) throws -> String {
        let labels = item.view.descendants(ofType: NSTextField.self)
        return try #require(labels.first { $0.font?.pointSize == 13 }).stringValue
    }

    /// A result is named as the interface names an app everywhere, never left blank.
    @Test func aResultIsNamedByItsAppsName() async throws {
        let services = try await makeServices()
        let item = SearchResultItem()
        item.configure(with: result(bundleID: "com.example.unknown", appName: ""), person: nil, imageProvider: services.imageProvider)
        #expect(try name(of: item) == AppCatalog.shared.name(for: "com.example.unknown"))
        #expect(try !name(of: item).isEmpty)
        item.configure(with: result(bundleID: "", appName: "Recorded Name"), person: nil, imageProvider: services.imageProvider)
        #expect(try name(of: item) == "Recorded Name")
        item.configure(with: result(bundleID: "", appName: ""), person: nil, imageProvider: services.imageProvider)
        #expect(try name(of: item) == "Unknown App")
        await item.thumbnailSettled()
    }

    /// A thumbnail whose picture cannot be read says so in its tile; it does not stay a tile
    /// that waits.
    @Test(.timeLimit(.minutes(1))) func aThumbnailThatCannotBeReadSaysSo() async throws {
        let services = try await makeServices()
        let item = SearchResultItem()
        item.configure(with: result(bundleID: "com.example.unknown", appName: "Example"), person: nil, imageProvider: services.imageProvider)
        #expect(item.thumbnailState == .loading)
        await item.thumbnailSettled()
        #expect(item.thumbnailState == .missing)
        #expect(item.view.descendants(ofType: NSImageView.self).contains { $0.image?.accessibilityDescription == "Picture Not Available" })
    }

    /// Why a moment was found is said where its picture does not mark the words: a picture,
    /// wording found by meaning alone, speech, and window text that the screen did not show;
    /// text on screen whose lines are marked needs no reason.
    @Test func eachReasonIsSaidOnlyWhereThePictureDoesNotShowIt() {
        let frame = result(bundleID: "com.example", appName: "Example").frame!
        func moment(_ source: TextReading.Source?, byMeaning: Bool = false, byPicture: Bool = false) -> SearchMoment {
            var moment = SearchMoment(frame: frame, date: frame.date)
            moment.source = source
            moment.isFoundByMeaningAlone = byMeaning
            moment.isFoundByPicture = byPicture
            return moment
        }
        #expect(Library.reasons(for: moment(.recognition), marksLines: true) == [])
        #expect(Library.reasons(for: moment(.accessibility), marksLines: true) == [])
        #expect(Library.reasons(for: moment(.accessibility), marksLines: false) == [.hiddenWindowText])
        #expect(Library.reasons(for: moment(.transcription), marksLines: false) == [.speech])
        #expect(Library.reasons(for: moment(.transcription, byMeaning: true), marksLines: false) == [.similarWording, .speech])
        #expect(Library.reasons(for: moment(.recognition, byMeaning: true), marksLines: true) == [.similarWording])
        #expect(Library.reasons(for: moment(nil, byPicture: true), marksLines: false) == [.picture])
        #expect(Library.reasons(for: moment(.window), marksLines: false) == [])
    }

    /// The result says why it was found after its time, and the label on the picture of the
    /// moment opened says it with the first reason's symbol.
    @Test func aResultSaysWhyItWasFound() async throws {
        let services = try await makeServices()
        let item = SearchResultItem()
        var found = result(bundleID: "com.example", appName: "Example")
        found.reasons = [.similarWording, .speech]
        item.configure(with: found, person: nil, imageProvider: services.imageProvider)
        #expect(item.view.descendants(ofType: NSTextField.self).contains { $0.stringValue == "Similar Wording · Speech" })
        #expect(SearchResultReason.content(of: found.reasons) == PictureLabel.Content(symbolName: "text.magnifyingglass", text: "Similar Wording · Speech"))
        #expect(SearchResultReason.content(of: []) == nil)
        await item.thumbnailSettled()
    }

    /// A message or call that this Mac did not record has no picture: its tile shows what it is
    /// and says that it was not recorded here; a recorded moment's tile says nothing of it.
    @Test func aMessageWithoutAPictureSaysItWasNotRecordedHere() async throws {
        let services = try await makeServices()
        let item = SearchResultItem()
        let value = InteractionValue(type: "INSendMessageIntent", bundleID: "com.apple.MobileSMS", direction: "received", entities: [
            InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: "+15550001", name: "Sam Rivera", handleType: "phone"),
        ])
        let message = InteractionRecord(row: .event(1), deviceID: 2, date: Date(timeIntervalSinceReferenceDate: 800_000_000), endDate: nil, value: value)
        func note() -> NSTextField? {
            item.view.descendants(ofType: NSTextField.self).first { $0.stringValue == "Not recorded on this Mac" }
        }
        item.configure(with: SearchResult(interaction: message, frame: nil), person: nil, imageProvider: services.imageProvider)
        #expect(note().map { !$0.isHidden } == true)
        item.configure(with: result(bundleID: "com.example", appName: "Example"), person: nil, imageProvider: services.imageProvider)
        #expect(note().map(\.isHidden) == true)
        // Reuse while the frame is still loading must leave the next message intact.
        item.prepareForReuse()
        #expect(item.result == nil && item.thumbnailState == nil)
        item.configure(with: SearchResult(interaction: message, frame: nil), person: nil, imageProvider: services.imageProvider)
        await item.thumbnailSettled()
        #expect(item.thumbnailState == nil && note()?.isHidden == false)
        #expect(try name(of: item) == "Message from Sam Rivera")
    }

    /// A message in a group names the group as well as the sender, so that a group message
    /// found through one member is not taken for a message from that member alone.
    @Test func aGroupMessageNamesItsGroup() async throws {
        let services = try await makeServices()
        let item = SearchResultItem()
        func message(_ direction: String, group: String?) -> SearchResult {
            var entities = [InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: "+15550001", name: "Sam Rivera", handleType: "phone")]
            if let group { entities.append(InteractionValue.Entity(role: "speakableGroupName", type: "MessageGroup", name: group)) }
            let value = InteractionValue(type: "INSendMessageIntent", bundleID: "com.apple.MobileSMS", direction: direction, entities: entities)
            return SearchResult(interaction: InteractionRecord(row: .event(1), deviceID: 2, date: Date(timeIntervalSinceReferenceDate: 800_000_000), endDate: nil, value: value), frame: nil)
        }
        item.configure(with: message("received", group: "Climbing Club"), person: nil, imageProvider: services.imageProvider)
        #expect(try name(of: item) == "Message from Sam Rivera in Climbing Club")
        item.configure(with: message("sent", group: "Climbing Club"), person: nil, imageProvider: services.imageProvider)
        #expect(try name(of: item) == "Message to Climbing Club")
        item.configure(with: message("received", group: nil), person: nil, imageProvider: services.imageProvider)
        #expect(try name(of: item) == "Message from Sam Rivera")
        await item.thumbnailSettled()
    }

    /// Where more than one result is of the same app, its name would not tell them apart, so
    /// the name line gives the window's title; the icon still shows the app.
    @Test func resultsOfOneAppAreNamedByTheirWindows() async throws {
        let services = try await makeServices()
        let results = [
            result(bundleID: "com.example.notes", appName: "Notes", windowTitle: "Groceries", id: 1),
            result(bundleID: "com.example.notes", appName: "Notes", windowTitle: "", id: 2),
            result(bundleID: "com.example.mail", appName: "Mail", windowTitle: "Inbox", id: 3),
        ]
        #expect(SearchPanelView.sharedApps(in: results) == ["com.example.notes"])
        let item = SearchResultItem()
        item.configure(with: results[0], person: nil, namesWindow: true, imageProvider: services.imageProvider)
        #expect(try name(of: item) == "Groceries")
        item.configure(with: results[0], person: nil, imageProvider: services.imageProvider)
        #expect(try name(of: item) == AppCatalog.shared.name(for: "com.example.notes"))
        // Without a title the app's name stays.
        item.configure(with: results[1], person: nil, namesWindow: true, imageProvider: services.imageProvider)
        #expect(try name(of: item) == AppCatalog.shared.name(for: "com.example.notes"))
        await item.thumbnailSettled()
    }

    /// The pointer over a result tints its picture, a press tints it more, and the selection is
    /// two lines, the accent's and one of the content's background inside it, so that it shows
    /// on bright and dark pictures alike.
    @Test func aResultShowsHoverPressAndATwoToneSelection() async throws {
        let services = try await makeServices()
        let item = SearchResultItem()
        item.configure(with: result(bundleID: "com.example", appName: "Example"), person: nil, imageProvider: services.imageProvider)
        let thumbnail = try #require(item.view.descendants(ofType: NSImageView.self).first { $0.layer?.cornerRadius == 8 })
        let sublayers = try #require(thumbnail.layer?.sublayers?.filter { $0.zPosition == 1 })
        #expect(sublayers.count == 2)
        func tint() -> CGFloat { sublayers.compactMap { $0.backgroundColor.flatMap { NSColor(cgColor: $0)?.alphaComponent } }.max() ?? 0 }
        #expect(tint() == 0)
        item.isHovered = true
        let hover = tint()
        item.isPressed = true
        #expect(hover > 0 && tint() > hover)
        item.isPressed = false
        item.isHovered = false
        #expect(tint() == 0)
        #expect(sublayers.allSatisfy { $0.borderWidth == 0 })
        item.isSelected = true
        #expect(thumbnail.layer?.borderWidth == 3)
        #expect(sublayers.contains { $0.borderWidth == 1 })
        await item.thumbnailSettled()
    }

    /// A result recorded on another display than the overlay's says which, beside its reasons.
    @Test func aResultOnAnotherDisplaySaysSo() async throws {
        let services = try await makeServices()
        let item = SearchResultItem()
        var found = result(bundleID: "com.example", appName: "Example")
        found.reasons = [.speech]
        item.configure(with: found, person: nil, displayName: "Studio Display", imageProvider: services.imageProvider)
        let labels = item.view.descendants(ofType: NSTextField.self)
        #expect(labels.contains { $0.stringValue == "Speech · On Studio Display" })
        item.displayName = nil
        #expect(labels.contains { $0.stringValue == "Speech" })
        #expect(SearchPanelView.name(ofDisplay: 7, among: [(7, "Studio Display")]) == "Studio Display")
        #expect(SearchPanelView.name(ofDisplay: 8, among: [(7, "Studio Display")]) == "Display 8")
        await item.thumbnailSettled()
    }
}
