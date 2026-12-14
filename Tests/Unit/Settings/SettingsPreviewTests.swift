import AppKit
import Testing
@testable import App

/// The illustrations use the real formatters and controls without offering another way
/// to change a setting, read a contact or answer a notification.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct SettingsPreviewTests {
    private func makeSettings() async throws -> (AppServices, AppCatalog, NSImage) {
        let directory = TemporaryFolder.current.appending(path: "SettingsPreviewTests")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "SettingsPreviewTests-\(UUID().uuidString)")))
        var system = SystemSources.test()
        system.motion.reducesMotion = { true }
        let privacy = NSImage(size: NSSize(width: 64, height: 64))
        system.settings.privacyIcon = { privacy }
        system.applications.installed = { identifier in
            let name = ["com.apple.Music": "Music", "com.apple.Safari": "Safari"][identifier] ?? identifier
            return .init(name: name, icon: NSImage(size: NSSize(width: 32, height: 32)), defaultIcon: nil)
        }
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let apps = AppCatalog()
        await apps.restore(from: library, sources: system.applications)
        return (services, apps, privacy)
    }

    @Test func picturesAndWindowTextHaveSeparateSwitchesAndPermissionLinks() async throws {
        let (services, apps, _) = try await makeSettings()
        let preferences = services.preferences
        let catalog = SettingsCatalog(services: services, apps: apps)
        let index = SettingsSearchIndex(entries: catalog.entries, locale: catalog.strings.locale)
        // Excluded Apps names apps and their windows too; Screen is among what the words find.
        #expect(index.results(for: "apps windows").contains { $0.destination == SettingsDestination(.screen) })
        #expect(index.results(for: "window text").first?.destination == SettingsDestination(.windowText))
        #expect(index.results(for: "record window text").first?.destination == SettingsDestination(.windowText, row: "windowText.records"))
        #expect(index.results(for: "website").contains { $0.destination == SettingsDestination(.windowText) })
        for id in [SettingsPage.ID.screen, .windowText] {
            let (pane, window) = settingsPane(id, services: services, apps: apps)
            defer { window.close() }
            await pane.loaded()
            let screen = id == .screen
            let row = try #require(pane.rowView(screen ? "screen.records" : "windowText.records"))
            #expect(row.noteText == (screen ? "The app and window in front are always recorded while recording is on." : ""))
            let permission = SettingsCatalog.destination(of: screen ? .screenRecording : .accessibility)
            #expect(permission.page == id)
            let permissionRow = try #require(permission.row)
            #expect(pane.rowView(permissionRow) != nil)
            let source: RecordingSwitch = screen ? .screen : .windowText
            let other: RecordingSwitch = screen ? .windowText : .screen
            let wasOn = preferences.records(other)
            let toggle = try #require(row.toggle)
            for state: NSControl.StateValue in [.off, .on] {
                toggle.state = state
                toggle.sendAction(toggle.action, to: toggle.target)
                #expect(preferences.records(source) == (state == .on))
                #expect(preferences.records(other) == wasOn)
            }
        }
    }

    @Test func theExamplesBelongToTheirPlatesAndTakeNoInput() async throws {
        let (services, apps, privacy) = try await makeSettings()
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
                if id == .shortcuts || id == .screen {
                    let label = try #require(preview.accessibilityLabel())
                    #expect(id == .screen ? label.contains("Timeline") : label.contains("Hold Control and Option"))
                    let timeline = try #require(preview.descendants(ofType: PreviewTimeline.self).first)
                    #expect(!timeline.isAnimating)
                    #expect(timeline.position == (id == .shortcuts ? ScrollGesturePreview.Step.still.timeline : .screen(at: nil)))
                    let strip = try #require(timeline.descendants(ofType: TimelineTrackView.self).first)
                    #expect(strip.frame.minY == 0)
                    #expect(timeline.frameShown?.window == .messages)
                    #expect(timeline.bounds.size == PreviewDesktop.size)
                    let time = try #require(timeline.descendants(ofType: TitledButton.self).first)
                    let seconds = timeline.position.secondsBack
                    let scrollX = CGFloat(strip.layout.duration - seconds) * strip.pointsPerSecond
                    #expect(strip.scrollX == scrollX)
                    let formatter = MomentFormatter(now: strip.layout.start.addingTimeInterval(strip.layout.duration))
                    #expect(time.title == formatter.string(for: formatter.now.addingTimeInterval(-seconds), toTheSecond: true))
                    #expect(time.action == nil && time.refusesFirstResponder)
                }
                if id == .shortcuts {
                    let gesture = try #require(preview.subviews.first as? ScrollGesturePreview)
                    #expect(gesture.step == .still)
                    #expect(first.toggle?.accessibilityLabel() == "Open with Scroll")
                }
                if group.group.id == "search.people" { try await checkPeople(in: preview) }
                try checkRows(in: preview, of: id)
                if group.group.id == "audio.about" {
                    let label = try #require(preview.accessibilityLabel())
                    #expect(label.contains("Played by Safari"))
                    #expect(label.contains("Heard by the microphone"))
                }
                if group.group.id == "audio.suggestion" {
                    let text = AudioOffer.banner(for: "Safari")
                    let label = try #require(preview.accessibilityLabel())
                    #expect(label.contains(text.title) && label.contains(text.body))
                }
            }
        }
        #expect(seen == [
            "search.people", "shortcuts.scroll", "screen.about", "windowText.about", "audio.about", "audio.suggestion",
            "keyboardAndClicks.about", "clipboard.about", "nowPlaying.about", "otherDevices.about",
        ])
    }

    private func checkPeople(in preview: SettingsPreview) async throws {
        let label = try #require(preview.accessibilityLabel())
        #expect(label.contains("Message from Mira Chen") && label.contains("Call from Mira Chen"))
        let tiles = preview.descendants(ofType: SearchResultTile.self)
        try #require(tiles.count == 2)
        let message = try #require(tiles.first { $0.result?.interaction?.deviceID == 2 })
        #expect(message.result?.frame == nil && message.thumbnailState == nil)
        #expect(message.nameLabel.stringValue == "Message from Mira Chen")
        #expect(message.thumbnailView.image == nil)
        let note = try #require(message.unrecordedNote)
        #expect(label.contains(note))
        let call = try #require(tiles.first { $0.result?.interaction?.deviceID == 1 })
        await call.thumbnailSettled()
        #expect(call.result?.frame?.bundleID == "com.apple.FaceTime")
        #expect(call.nameLabel.stringValue == "Call from Mira Chen")
        #expect(call.thumbnailState == .shown && call.unrecordedNote == nil)
        #expect(call.thumbnailView.image?.size == SearchThumbnail.pointSize && call.thumbnailView.imageScaling == .scaleAxesIndependently)
        preview.layoutSubtreeIfNeeded()
        #expect(message.thumbnailView.frame == call.thumbnailView.frame)
        for tile in tiles {
            #expect(tile.thumbnailView.frame.size == SearchThumbnail.pointSize)
            #expect(tile.frame.size == SearchResultTile.size)
            #expect(tile.iconView.image != nil && tile.nameLabel.stringValue.contains("Mira Chen"))
            #expect(tile.thumbnailView.descendants(ofType: PreviewLandscape.self).isEmpty)
        }
    }

    private func checkRows(in preview: SettingsPreview, of id: SettingsPage.ID) throws {
        let rows = MomentInfoViewController.rows(in: preview)
        let labels = rows.compactMap { ($0.columns.first as? NSTextField)?.stringValue }
        let fields = preview.descendants(ofType: NSTextField.self).map(\.stringValue)
        switch id {
        case .windowText:
            #expect(labels == ["From Safari", "Selected"])
            #expect(fields.contains("3 lines") && fields.contains(LocalizedText.quoted("Juniper Bay")))
            let show = try #require(preview.descendants(ofType: NSButton.self).first { $0.attributedTitle.string == "Show All" })
            #expect(show.action == nil && show.refusesFirstResponder)
        case .clipboard:
            #expect(rows.map(\.hasTime) == [true, true])
            #expect(labels == ["Copied “Juniper Bay”", "Copied “https://juniper.example”"])
            #expect(!fields.contains("juniper.example"))
        case .nowPlaying:
            let view = try #require(preview.descendants(ofType: PlayView.self).first)
            #expect(fields.contains("Juniper Bay") && fields.contains("Mira Chen") && fields.contains("Music"))
            #expect(view.descendants(ofType: NSTextField.self).allSatisfy { $0.toolTip == nil && !$0.isSelectable })
        case .otherDevices:
            #expect(fields.contains("iPhone") && !fields.contains("Your Devices"))
            #expect(preview.descendants(ofType: NSBox.self).isEmpty)
        default: break
        }
    }

    @Test func theMomentHasBothSidesOfTheConversationAndActionsAroundIt() throws {
        let example = PreviewMoment(strings: .app, apps: AppCatalog())
        #expect(example.formatter.locale == .autoupdatingCurrent)
        let info = example.details
        #expect(info.header.host == "juniper.example")
        #expect(info.quotes.map(\.symbolName) == ["speaker.wave.2", "mic"])
        #expect(info.actions.map(\.symbolName) == ["keyboard", "cursorarrow.click", "doc.on.clipboard", "doc.on.clipboard"])
        #expect(info.actions.map(\.isAfter) == [false, true, true, true])
        #expect(info.texts.map(\.symbolName) == ["macwindow", "selection.pin.in.out"])
        #expect(info.texts.map(\.isInPart) == [true, false])
        #expect(info.plays.compactMap(\.title) == ["Juniper Bay"])
        let cover = try #require(info.plays.first?.artwork)
        #expect(PreviewMoment.artwork(named: cover)?.type == "image/png")
        #expect(PreviewMoment.artwork(named: "missing") == nil)
        #expect(info.reported.map(\.device) == ["iPhone"])
        #expect(info.reported.first?.items.isEmpty == false)
    }

    @Test func aScrollWithBothKeysOpensTheTimelineAndContinuesWithoutThem() {
        typealias Step = ScrollGesturePreview.Step
        let beginning = Step.at(0)
        #expect(beginning.visibility == 0 && beginning.held == 0 && beginning.overlay == 0)
        #expect(abs(Step.at(0.39).visibility - 0.5) < 0.001)
        let hovering = Step.at(0.71)
        #expect(hovering.visibility == 1 && hovering.contact == 0 && hovering.held == 1)
        #expect(abs(Step.at(0.82).contact - 0.5) < 0.001)
        let touching = Step.at(0.92)
        #expect(touching.contact == 1 && touching.position == 0 && touching.overlay == 0)
        let opening = Step.at(1.12)
        #expect(opening.held == 1 && opening.position > 0 && opening.overlay > 0)
        #expect(Step.at(1.22).overlay == 1 && Step.at(1.52).held == 1)
        #expect(abs(Step.at(1.62).held - 0.5) < 0.001)
        for time in [1.72, 2.42, 3.92, 5.42, 6.92] {
            let step = Step.at(time)
            #expect(step.held == 0 && step.contact == 1 && step.overlay == 1)
            #expect(!step.showsDirection)
        }
        let lifted = Step.at(7.16)
        #expect(lifted.contact == 0 && lifted.held == 0 && lifted.overlay == 1)
        #expect(Step.at(8.1) == beginning && Step.at(Step.duration) == beginning)
        #expect(Step.still.showsDirection && Step.still.contact == 1 && Step.still.held == 1)
        #expect(Step.still.trail == 0 && Step.still.timeline == PreviewTimeline.Position(secondsBack: 11))
    }

    @Test func theFingersDriveTheSameRecordingAsScreen() {
        typealias Step = ScrollGesturePreview.Step
        typealias Position = PreviewTimeline.Position
        for time in [2.42, 5.42] {
            let step = Step.at(time)
            let previous = Step.at(time - 0.1)
            #expect(abs(step.timeline.secondsBack - 11) < 0.001)
            #expect(abs(step.trail - (step.position - previous.position)) < 0.001)
            #expect((step.trail > 0) == (time < 3.92))
        }
        #expect(Step.at(0.92).timeline.secondsBack == 0)
        #expect(Step.at(3.92).timeline.secondsBack == 22)
        #expect(Step.at(6.92).timeline.secondsBack == 0)
        for frame in 0...360 {
            let elapsed = Double(frame) / 60
            let gesture = Step.at(0.92 + elapsed).timeline
            let screen = Position.screen(at: elapsed + 3)
            #expect(abs(screen.secondsBack - Position.latest - gesture.secondsBack) < 0.001)
        }
    }

    /// AppKit can leave a control blank outside a window.
    @Test func theDesktopRecordsWindowButtons() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            let controls = PreviewWindowControls(appearance: appearance, rightToLeft: false)
            let active = try #require(controls.buttons.representations.first as? NSBitmapImageRep)
            let inactive = try #require(controls.inactiveButtons.representations.first as? NSBitmapImageRep)
            for center in [9, 32, 55] {
                let x = center * active.pixelsWide / 64
                let on = try #require(active.colorAt(x: x, y: active.pixelsHigh / 2))
                let color = try #require(on.usingColorSpace(.sRGB))
                #expect(color.alphaComponent > 0 && color.saturationComponent > 0.3)
                let off = try #require(inactive.colorAt(x: x, y: inactive.pixelsHigh / 2))
                #expect(off.alphaComponent > 0 && off != on)
            }
            let bitmap = try #require(controls.composer.representations.first as? NSBitmapImageRep)
            #expect((0..<bitmap.pixelsHigh).contains { y in
                (bitmap.colorAt(x: bitmap.pixelsWide / 2, y: y)?.alphaComponent ?? 0) > 0
            })
        }
    }

    @Test func theDesktopDrawsTheLightOfFourWallpapersAndOnlyEveningLightInDarkMode() throws {
        typealias Wallpaper = PreviewLandscape.Wallpaper
        // The first pixel of the reference decoder for each hash, and its average color.
        let expected: [(Wallpaper, [UInt16])] = [(.morning, [184, 201, 237]), (.afternoon, [139, 148, 165]), (.dusk, [60, 69, 118]), (.night, [56, 84, 126])]
        for (wallpaper, corner) in expected {
            let hash = wallpaper.hash
            #expect(hash.columns == 4 && hash.rows == 3 && hash.colors.count == 12)
            let small = try #require(wallpaper.image(size: NSSize(width: 48, height: 30), scale: 1))
            let large = try #require(wallpaper.image(size: NSSize(width: 468, height: 276), scale: 2))
            #expect(small.width == 48 && small.height == 30 && large.width == 936 && large.height == 552 && large.bitsPerComponent == 16)
            #expect(wallpaper.image(size: NSSize(width: 468, height: 276), scale: 2) === large)
            for picture in [small, large] {
                let data = try #require(picture.dataProvider?.data as Data?)
                let first = data.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self).prefix(3)) }
                // The picture has 16 bits a color; the reference has 8.
                #expect(first.map { UInt16((Double($0) / 257).rounded()) } == corner)
            }
        }
        #expect(BlurHash("") == nil && BlurHash("LoDTbZj]t8f5?wj]t8ayxwayadb") == nil && BlurHash("LoDTbZj]t8f5?wj]t8ayxwayad!!") == nil)
        let skies: [PreviewLandscape.Sky] = [.day, .sunset, .twilight, .moonlight]
        #expect(skies.map { $0.wallpaper(dark: false) } == [.morning, .afternoon, .dusk, .night])
        #expect(skies.map { $0.wallpaper(dark: true) } == [.dusk, .dusk, .night, .night])
    }

    @Test func safariHasOneHeightForAllTheGlassInTheToolbar() throws {
        let apps = AppCatalog()
        let desktop = PreviewDesktop(moment: PreviewMoment(strings: .app, apps: apps), apps: apps, strings: .app)
        let tools = desktop.makeTools(for: .safari)
        let buttons = tools.subviews.compactMap { $0 as? NSButton }
        #expect(buttons.count == 4)
        let bar = desktop.titleBar(.safari)
        let lights = desktop.windowButtonsRect(.safari)
        #expect(bar.maxY == tools.bounds.maxY)
        #expect(lights.midY == bar.midY)
        #expect(bar.contains(lights))
        let first = try #require(buttons.first)
        for button in buttons {
            #expect(button.bezelStyle == .glass)
            #expect(button.frame.minY == first.frame.minY && button.frame.maxY == first.frame.maxY)
            #expect(button.frame.midY == lights.midY)
            #expect(bar.contains(button.frame))
        }
    }

    @Test func screenShowsTheRecordedWindowUnderThePlayhead() throws {
        let apps = AppCatalog()
        let moment = PreviewMoment(strings: .app, apps: apps)
        let recording = PreviewDesktop(moment: moment, apps: apps, strings: .app)
        let timeline = PreviewTimeline(apps: apps, motion: .test, recording: recording)
        let strip = try #require(timeline.descendants(ofType: TimelineTrackView.self).first)
        typealias Position = PreviewTimeline.Position
        #expect(Position.screen(at: 0) == Position(secondsBack: 53))
        #expect(Position.screen(at: 3) == Position(secondsBack: 31))
        #expect(Position.screen(at: 6) == Position.screen(at: 0))
        #expect(Position.screen(at: nil) == Position(secondsBack: 42))
        var last = Position.screen(at: 0)
        var windows: [PreviewDesktop.Window] = []
        for frame in 1...360 {
            let next = Position.screen(at: Double(frame) / 60)
            #expect((next.secondsBack < last.secondsBack) == (frame <= 180))
            let offset = strip.layout.duration - next.secondsBack
            let picture = try #require(PreviewDesktop.Frame(at: offset, in: strip.layout))
            #expect(picture.date <= strip.layout.start.addingTimeInterval(offset))
            #expect(strip.layout.start.addingTimeInterval(offset).timeIntervalSince(picture.date) < 2)
            if windows.last != picture.window { windows.append(picture.window) }
            last = next
        }
        #expect(windows == [.music, .messages, .safari, .messages, .music])
    }

    /// Going back through the recording, the desktop's wallpaper goes back through the day.
    @Test func theWallpaperFollowsTheTimeOfDayUnderThePlayhead() {
        typealias Position = PreviewTimeline.Position
        #expect(Position.wallpapers(dark: false) == [.dusk, .afternoon, .morning])
        #expect(Position.wallpapers(dark: true) == [.night, .dusk, .afternoon])
        let latest = Position.light(before: Position.latest), middle = Position.light(before: Position.latest + Position.distance / 2)
        let earliest = Position.light(before: Position.latest + Position.distance)
        #expect(latest.index == 0 && latest.mix == 0)
        #expect(middle.index == 1 && middle.mix == 0)
        #expect(earliest.index == 1 && earliest.mix == 1)
        // Outside the interval the light stays that of its end.
        #expect(Position.light(before: 0) == latest && Position.light(before: 500) == earliest)
        var last = 0.0
        for step in 0...220 {
            let light = Position.light(before: Position.latest + Double(step) / 10)
            let depth = Double(light.index) + light.mix
            #expect(depth >= last && depth - last < 0.02 && (0...1).contains(light.mix))
            last = depth
        }
    }

    @Test func anOffscreenTimelineStaysStill() {
        let apps = AppCatalog()
        let moment = PreviewMoment(strings: .app, apps: apps)
        let recording = PreviewDesktop(moment: moment, apps: apps, strings: .app)
        let timeline = PreviewTimeline(apps: apps, motion: .test, recording: recording)
        #expect(!timeline.isAnimating)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 184), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = timeline
        #expect(!timeline.isAnimating)
        window.contentView = nil
        #expect(!timeline.isAnimating && timeline.position == .screen(at: nil))
    }
}
