import AppKit
import Testing
@testable import App

/// The illustrations use the real formatters and controls without offering another way
/// to change a setting, read a contact or answer a notification.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct SettingsPreviewTests {
    @Test func theExamplesBelongToTheirPlatesAndTakeNoInput() async throws {
        let directory = TemporaryFolder.current.appending(path: "SettingsPreviewTests")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "SettingsPreviewTests-\(UUID().uuidString)")))
        var system = SystemSources.test()
        system.motion.reducesMotion = { true }
        let privacy = NSImage(size: NSSize(width: 64, height: 64))
        system.settings.privacyIcon = { privacy }
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let apps = AppCatalog()
        var seen: Set<String> = []
        for id in SettingsPage.ID.allCases where id != .about {
            let (pane, window) = settingsPane(id, services: services, apps: apps)
            defer { window.close() }
            await pane.loaded()
            pane.view.layoutSubtreeIfNeeded()
            if id == .general {
                let local = try #require(pane.rowView("general.local"))
                let icon = try #require(local.subviews.compactMap { $0 as? NSImageView }.first)
                #expect(icon.image === privacy && icon.frame.width == icon.frame.height)
                #expect(abs(icon.frame.midY - local.titleFrame.midY) <= 1)
            }
            for group in pane.groupViews {
                guard let preview = group.preview else { continue }
                seen.insert(group.group.id)
                #expect(preview.superview === group.plate)
                #expect(preview.frame.height > 40)
                #expect(preview.frame.width == group.plate.bounds.width)
                #expect(preview.hitTest(NSPoint(x: preview.frame.midX, y: preview.frame.midY)) == nil)
                let first = try #require(group.rowViews.first)
                let row = first.convert(first.bounds, to: group.plate)
                #expect(abs(preview.frame.minY - row.maxY) <= 0.5)
                if id == .shortcuts {
                    let gesture = try #require(preview.subviews.first as? ScrollGesturePreview)
                    #expect(gesture.step == .still)
                    #expect(first.toggle?.accessibilityLabel() == "Open with Scroll")
                }
                if group.group.id == "search.people" {
                    let label = try #require(preview.accessibilityLabel())
                    #expect(label.contains("Message from Mira Chen") && label.contains("Call from Mira Chen"))
                    let tiles = preview.descendants(ofType: SearchResultTile.self)
                    #expect(tiles.count == 2)
                    for tile in tiles {
                        #expect(tile.frame.size == SearchResultItem.size)
                        #expect(tile.iconView.image != nil && tile.nameLabel.stringValue.contains("Mira Chen"))
                        #expect(tile.thumbnailView.subviews.contains { $0 is PreviewLandscape })
                    }
                }
                if group.group.id == "audio.suggestion" {
                    let text = AudioOffer.banner(for: "Safari")
                    let label = try #require(preview.accessibilityLabel())
                    #expect(label.contains(text.title) && label.contains(text.body))
                }
            }
        }
        #expect(seen == [
            "search.people", "shortcuts.scroll", "screen.about", "appsAndWindows.about", "audio.about", "audio.suggestion",
            "keyboardAndClicks.about", "clipboard.about", "nowPlaying.about", "otherDevices.about",
        ])
    }

    @Test func theMomentHasBothSidesOfTheConversationAndActionsAroundIt() {
        let example = PreviewMoment(strings: .app, apps: AppCatalog())
        let info = example.details
        #expect(info.header.host == "juniper.example")
        #expect(info.quotes.map(\.symbolName) == ["speaker.wave.2", "mic"])
        #expect(info.actions.map(\.symbolName) == ["keyboard", "cursorarrow.click", "doc.on.clipboard"])
        #expect(info.actions.map(\.isAfter) == [false, true, true])
        #expect(info.stateLines.map(\.symbolName) == ["music.note"])
        #expect(info.reported.map(\.label) == ["iPhone"])
        #expect(info.reported.first?.detail?.contains(MomentDescription.reportedSource) == true)
    }

    /// Each stroke moves the recording into the past only while the keys are held.
    /// Between them the fingers reposition out of sight. The reset is also out of sight.
    @Test func theGestureAndThePictureMoveTogether() {
        typealias Step = ScrollGesturePreview.Step
        let beginning = Step.at(0)
        #expect(beginning.overlay == 0 && beginning.secondsBack == 0)
        for time in [0.85, 2.35] {
            let stroke = Step.at(time)
            #expect(stroke.held == 1 && stroke.contact == 1 && stroke.overlay == 1)
            #expect(stroke.blur > 0 && stroke.secondsBack > Step.at(time - 0.1).secondsBack)
        }
        let lifted = Step.at(1.7)
        #expect(lifted.contact == 0 && lifted.secondsBack == 15 && lifted.overlay == 1)
        let resting = Step.at(3.5)
        #expect(resting.held == 0 && resting.contact == 0 && resting.overlay == 1)
        #expect(resting.secondsBack == Step.still.secondsBack && Step.still.blur == 0)
        #expect(Step.at(Step.duration - 0.1).overlay == 0)
        #expect(Step.at(Step.duration) == beginning)
    }
}
