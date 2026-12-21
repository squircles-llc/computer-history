import AppKit
import Testing
@testable import App

/// A result of the search panel: the name of its app, and its thumbnail's states.
@MainActor struct SearchResultItemTests {
    private func picture(_ frame: FrameReference) -> CGImage? { TestImages.screenImage() }

    private func result(bundleID: String, appName: String, windowTitle: String? = nil, id: Int64 = 1) -> SearchResult {
        let frame = FrameReference(
            id: id, date: Date(timeIntervalSinceReferenceDate: 800_000_000), chunkRelativePath: "1.mov", chunkIndex: 0,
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
        let item = SearchResultItem()
        item.configure(with: result(bundleID: "com.example.unknown", appName: ""), person: nil, image: picture)
        #expect(try name(of: item) == AppCatalog.shared.name(for: "com.example.unknown"))
        #expect(try !name(of: item).isEmpty)
        item.configure(with: result(bundleID: "", appName: "Recorded Name"), person: nil, image: picture)
        #expect(try name(of: item) == "Recorded Name")
        item.configure(with: result(bundleID: "", appName: ""), person: nil, image: picture)
        #expect(try name(of: item) == "Unknown App")
        await item.thumbnailSettled()
        #expect(item.thumbnailState == .shown)
    }

    /// A thumbnail whose picture cannot be read says so in its tile; it does not stay a tile
    /// that waits.
    @Test(.timeLimit(.minutes(1))) func aThumbnailThatCannotBeReadSaysSo() async {
        let item = SearchResultItem()
        item.configure(with: result(bundleID: "com.example.unknown", appName: "Example"), person: nil) { _ in
            throw CocoaError(.fileNoSuchFile)
        }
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
            var moment = SearchMoment(place: .frame(frame), date: frame.date)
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
    @Test func aResultSaysWhyItWasFound() async {
        let item = SearchResultItem()
        var found = result(bundleID: "com.example", appName: "Example")
        found.reasons = [.similarWording, .speech]
        item.configure(with: found, person: nil, image: picture)
        #expect(item.view.descendants(ofType: NSTextField.self).contains { $0.stringValue == "Similar Wording · Speech" })
        #expect(SearchResultReason.content(of: found.reasons) == PictureLabel.Content(symbolName: "text.magnifyingglass", text: "Similar Wording · Speech"))
        #expect(SearchResultReason.content(of: []) == nil)
        await item.thumbnailSettled()
    }

    /// A message or call that this Mac did not record has no picture: its tile shows what it is
    /// and says that it was not recorded here; a recorded moment's tile says nothing of it.
    @Test func aMessageWithoutAPictureSaysItWasNotRecordedHere() async throws {
        let item = SearchResultItem()
        let value = InteractionValue(type: "INSendMessageIntent", bundleID: "com.apple.MobileSMS", direction: "received", entities: [
            InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: "+15550001", name: "Sam Rivera", handleType: "phone"),
        ])
        let message = InteractionRecord(row: .event(1), deviceID: 2, date: Date(timeIntervalSinceReferenceDate: 800_000_000), endDate: nil, value: value)
        func note() -> NSTextField? {
            item.view.descendants(ofType: NSTextField.self).first { $0.stringValue == "Not recorded on this Mac" }
        }
        item.configure(with: SearchResult(interaction: message, frame: nil), person: nil, image: picture)
        #expect(note().map { !$0.isHiddenOrHasHiddenAncestor } == true)
        item.configure(with: result(bundleID: "com.example", appName: "Example"), person: nil, image: picture)
        #expect(note().map(\.isHiddenOrHasHiddenAncestor) == true)
        // Reuse while the frame is still loading must leave the next message intact.
        item.prepareForReuse()
        #expect(item.result == nil && item.thumbnailState == nil)
        item.configure(with: SearchResult(interaction: message, frame: nil), person: nil, image: picture)
        await item.thumbnailSettled()
        #expect(item.thumbnailState == nil && note()?.isHiddenOrHasHiddenAncestor == false)
        #expect(try name(of: item) == "Message from Sam Rivera")
    }

    /// The whole placeholder stays two points below center as the caption wraps
    /// or the grid reuses a message tile for a call.
    @Test func thePlaceholderKeepsTheSymbolAndCaptionTogether() throws {
        let item = SearchResultItem()
        let tile = try #require(item.view as? SearchResultTile)
        for (type, app) in [
            ("INSendMessageIntent", "com.apple.MobileSMS"), ("INSendMessageIntent", "com.example"),
            ("INStartCallIntent", "com.apple.FaceTime"), ("INStartAudioCallIntent", "com.apple.FaceTime"),
        ] {
            let value = InteractionValue(type: type, bundleID: app, direction: "received", entities: [])
            let record = InteractionRecord(row: .event(1), deviceID: 2, date: Date(timeIntervalSinceReferenceDate: 800_000_000), endDate: nil, value: value)
            item.configure(with: SearchResult(interaction: record, frame: nil), person: nil, image: picture)
            let symbol = try #require(tile.descendants(ofType: NSImageView.self).first { $0 !== tile.iconView && $0 !== tile.thumbnailView })
            let note = try #require(tile.descendants(ofType: NSTextField.self).first { $0.stringValue == tile.unrecordedNote })
            #expect(symbol.image != nil && !symbol.isHiddenOrHasHiddenAncestor)
            let caption = note.stringValue
            defer { note.stringValue = caption }
            var lineHeight: CGFloat = 0
            for lines in 1...3 {
                note.stringValue = Array(repeating: caption, count: lines).joined(separator: " ")
                tile.layoutSubtreeIfNeeded()
                let icon = symbol.convert(symbol.bounds, to: tile)
                let text = note.convert(note.bounds, to: tile)
                let picture = tile.thumbnailView.frame
                if lines == 1 { lineHeight = text.height }
                #expect(abs(text.height - CGFloat(lines) * lineHeight) <= 1)
                #expect(picture.size == SearchThumbnail.pointSize)
                #expect(picture.contains(icon.union(text)))
                #expect(icon.minY >= text.maxY)
                #expect(abs(icon.midX - picture.midX) <= 0.5)
                #expect(abs(text.midX - picture.midX) <= 0.5)
                let distanceBelowCenter = picture.midY - icon.union(text).midY
                #expect(abs(distanceBelowCenter - 2) <= 0.5)
            }
        }
    }

    /// A message in a group names the group as well as the sender, so that a group message
    /// found through one member is not taken for a message from that member alone.
    @Test func aGroupMessageNamesItsGroup() async throws {
        let item = SearchResultItem()
        func message(_ direction: String, group: String?) -> SearchResult {
            var entities = [InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: "+15550001", name: "Sam Rivera", handleType: "phone")]
            if let group { entities.append(InteractionValue.Entity(role: "speakableGroupName", type: "MessageGroup", name: group)) }
            let value = InteractionValue(type: "INSendMessageIntent", bundleID: "com.apple.MobileSMS", direction: direction, entities: entities)
            return SearchResult(interaction: InteractionRecord(row: .event(1), deviceID: 2, date: Date(timeIntervalSinceReferenceDate: 800_000_000), endDate: nil, value: value), frame: nil)
        }
        item.configure(with: message("received", group: "Climbing Club"), person: nil, image: picture)
        #expect(try name(of: item) == "Message from Sam Rivera in Climbing Club")
        item.configure(with: message("sent", group: "Climbing Club"), person: nil, image: picture)
        #expect(try name(of: item) == "Message to Climbing Club")
        item.configure(with: message("received", group: nil), person: nil, image: picture)
        #expect(try name(of: item) == "Message from Sam Rivera")
        await item.thumbnailSettled()
    }

    /// Where more than one result is of the same app, its name would not tell them apart, so
    /// the name line gives the window's title; the icon still shows the app.
    @Test func resultsOfOneAppAreNamedByTheirWindows() async throws {
        let results = [
            result(bundleID: "com.example.notes", appName: "Notes", windowTitle: "Groceries", id: 1),
            result(bundleID: "com.example.notes", appName: "Notes", windowTitle: "", id: 2),
            result(bundleID: "com.example.mail", appName: "Mail", windowTitle: "Inbox", id: 3),
        ]
        #expect(SearchPanelView.sharedApps(in: results) == ["com.example.notes"])
        let item = SearchResultItem()
        item.configure(with: results[0], person: nil, namesWindow: true, image: picture)
        #expect(try name(of: item) == "Groceries")
        item.configure(with: results[0], person: nil, image: picture)
        #expect(try name(of: item) == AppCatalog.shared.name(for: "com.example.notes"))
        // Without a title the app's name stays.
        item.configure(with: results[1], person: nil, namesWindow: true, image: picture)
        #expect(try name(of: item) == AppCatalog.shared.name(for: "com.example.notes"))
        await item.thumbnailSettled()
    }

    /// The pointer over a result tints its picture, a press tints it more, and the selection is
    /// two lines, the accent's and one of the content's background inside it, so that it shows
    /// on bright and dark pictures alike.
    @Test func aResultShowsHoverPressAndATwoToneSelection() async throws {
        let item = SearchResultItem()
        item.configure(with: result(bundleID: "com.example", appName: "Example"), person: nil, image: picture)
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
    @Test func aResultOnAnotherDisplaySaysSo() async {
        let item = SearchResultItem()
        var found = result(bundleID: "com.example", appName: "Example")
        found.reasons = [.speech]
        item.configure(with: found, person: nil, displayName: "Studio Display", image: picture)
        let labels = item.view.descendants(ofType: NSTextField.self)
        #expect(labels.contains { $0.stringValue == "Speech · On Studio Display" })
        item.displayName = nil
        #expect(labels.contains { $0.stringValue == "Speech" })
        #expect(SearchPanelView.name(ofDisplay: 7, among: [(7, "Studio Display")]) == "Studio Display")
        #expect(SearchPanelView.name(ofDisplay: 8, among: [(7, "Studio Display")]) == "Display 8")
        await item.thumbnailSettled()
    }
}
