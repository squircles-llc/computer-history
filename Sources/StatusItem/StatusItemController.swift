import AppKit

/// The menu bar item: shows whether recording is running and offers the main commands.
///
/// The menu follows what it shows as that changes, never as it opens, so that opening it
/// waits on nothing, and an open menu changes in place.
final class StatusItemController: NSObject {
    var onOpenTimeline: (() -> Void)?
    var onToggleMarker: (() -> Void)?
    /// Opens Settings, at a place of it when one is given.
    var onOpenSettings: ((SettingsDestination?) -> Void)?

    nonisolated fileprivate static var audioTitle: String { String(localized: "menu.audio", defaultValue: "Audio", comment: "A row of the app’s menu that turns audio recording on and off: the recording of the sound the Mac plays and of what the microphone hears. Named, like the other rows, by what it records.") }
    private let services: AppServices
    private let statusItem: NSStatusItem?
    /// The menu as it is now; tests read it.
    let menu = NSMenu()
    /// The first item: the app's name, its status line and the switch for recording.
    private(set) lazy var header = StatusMenuHeaderView(title: LocalizedText.appName, target: self, action: #selector(toggleRecording))

    /// A source of recording as the menu shows it: Audio, or a source with a switch of its own.
    nonisolated enum Source: Hashable {
        case audio
        case recorded(RecordingSwitch)

        /// The sources, under the header, in the order of Settings' panes: the Recording switch
        /// pauses them all.
        static let all: [Source] = [
            .recorded(.screen), .recorded(.windowText), .audio, .recorded(.typedText), .recorded(.clipboard), .recorded(.nowPlaying), .recorded(.reportedActivity),
        ]

        var title: String {
            switch self {
            case .audio: StatusItemController.audioTitle
            case .recorded(let recorded): recorded.name
            }
        }

        var symbolName: String {
            switch self {
            case .audio: SoundStateSource.symbolName
            case .recorded(let recorded): recorded.symbolName
            }
        }

        var permissions: [Permission] {
            switch self {
            case .audio: [.systemAudio, .microphone]
            case .recorded(.screen): [.screenRecording]
            case .recorded(.windowText), .recorded(.typedText): [.accessibility]
            case .recorded(.reportedActivity): [.fullDiskAccess]
            case .recorded(.clipboard), .recorded(.nowPlaying): []
            }
        }

        /// The pane of Settings that holds the source's switch and the permissions it needs.
        var settingsPage: SettingsPage.ID {
            switch self {
            case .audio: .audio
            case .recorded(.screen): .screen
            case .recorded(.windowText): .windowText
            case .recorded(.typedText): .keyboardAndClicks
            case .recorded(.clipboard): .clipboard
            case .recorded(.nowPlaying): .nowPlaying
            case .recorded(.reportedActivity): .otherDevices
            }
        }
    }

    /// A row for each source, which turns it on and off as its switch in Settings does.
    private(set) lazy var sourceRows: [Source: CircleToggleRowView] = Dictionary(uniqueKeysWithValues: Source.all.map { source in
        let row = CircleToggleRowView(symbolName: source.symbolName, title: source.title, subtitle: "", target: self, action: #selector(toggleSource(_:)))
        row.onAllow = { [weak self] permission in self?.choose(source, permission: permission) }
        return (source, row)
    })

    /// What a source's row shows: whether the source is recorded now, which fills its circle,
    /// and the line under its title. A source that is on but not recorded shows the circle of
    /// one that is off, and says why.
    struct SourceStatus: Equatable {
        var isRecording: Bool
        var text: String
        /// The permissions that keep the source from being recorded while it is on: choosing
        /// the row asks for them, in place of turning it off.
        var missing: [Permission] = []
        /// A permission that keeps a part of the source from being recorded while the rest is
        /// allowed: the row turns the source on and off, and a button in it asks for this.
        var partlyMissing: Permission?
    }

    /// What Audio's row shows: off; or the sources of sound that are recorded now, only those,
    /// and, while Audio is on for one use of the microphone, that it turns itself off, or that
    /// the Mac has no microphone; or, while it is on, that recording is paused, or that nothing
    /// is recorded. With neither permission for sound given, the row needs them and asks; with
    /// one of the two given, it turns Audio on and off as with both, and a button in it asks
    /// for the other.
    static func audioStatus(_ audio: AudioRecording, recording: RecordingState) -> SourceStatus {
        guard audio.isOn else { return SourceStatus(isRecording: false, text: offSubtitle) }
        guard recording.isRecordingEnabled else { return SourceStatus(isRecording: false, text: LocalizedText.recordingPaused) }
        let missing = [(Permission.systemAudio, recording.sound.systemSoundPermission), (.microphone, recording.sound.microphonePermission)]
            .filter { !$0.1.isGranted }.map(\.0)
        guard missing.count < 2 else { return SourceStatus(isRecording: false, text: needsPermissionSubtitle, missing: missing) }
        if recording.sound.isOn, case .notStoring(let reason) = recording.sound.storage { return SourceStatus(isRecording: false, text: notSavedSubtitle(reason)) }
        return SourceStatus(isRecording: recording.recordsSound, text: audioText(audio, recording: recording), partlyMissing: missing.first)
    }

    /// What the row of a source says while what it records cannot be saved.
    private static func notSavedSubtitle(_ reason: StorageFailure?) -> String {
        reason == .diskFull
            ? String(localized: "Not Enough Storage", comment: "Under Screen or Audio in the app's menu: what is recorded cannot be saved because the disk is full.")
            : String(localized: "Can’t Save Recordings", comment: "Under Screen or Audio in the app's menu: what is recorded cannot be saved.")
    }

    private static func audioText(_ audio: AudioRecording, recording: RecordingState) -> String {
        let isThisTimeOnly = audio == .thisTimeOnly
        // No microphone to record: the last look found none. Before the first look it is not
        // known, and one that could not be opened, or is left out for an excluded app, is there.
        let sound = recording.sound
        let hasNoMicrophone = sound.hasMicrophone == false
        return switch (recording.recordsMacSound, recording.recordsMicrophone) {
        case (true, true):
            isThisTimeOnly
                ? String(localized: "Mac and Microphone, This Time Only", comment: "Under Audio in the app's menu, while Audio is on only while an app uses the microphone: what is recorded, the sound the Mac plays and the microphone, and that it turns itself off.")
                : String(localized: "Mac and Microphone", comment: "Under Audio in the app's menu: what is recorded now, the sound the Mac plays and the microphone.")
        case (true, false) where hasNoMicrophone && !isThisTimeOnly:
            String(localized: "menu.audio.macNoMicrophone", defaultValue: "Mac, No Microphone", comment: "Under Audio in the app's menu: what is recorded now, the sound the Mac plays, and that the Mac has no microphone to record.")
        case (true, false) where !isThisTimeOnly && !sound.microphonePermission.isGranted:
            String(localized: "menu.audio.macOnly", defaultValue: "Mac Only", comment: "Under Audio in the app's menu: only the sound the Mac plays is recorded. The button asks for the microphone.")
        case (true, false):
            isThisTimeOnly
                ? String(localized: "menu.audio.macThisTimeOnly", defaultValue: "Mac, This Time Only", comment: "Under Audio in the app's menu, while Audio is on only while an app uses the microphone: what is recorded, the sound the Mac plays but no microphone, and that it turns itself off.")
                : String(localized: "menu.audio.mac", defaultValue: "Mac", comment: "Under Audio in the app's menu: what is recorded now, the sound the Mac plays but no microphone.")
        case (false, true):
            isThisTimeOnly
                ? String(localized: "menu.audio.microphoneThisTimeOnly", defaultValue: "Microphone, This Time Only", comment: "Under Audio in the app's menu, while Audio is on only while an app uses the microphone: what is recorded, the microphone but not the sound the Mac plays, and that it turns itself off.")
                : String(localized: "menu.audio.microphoneOnly", defaultValue: "Microphone Only", comment: "Under Audio in the app's menu: only the microphone is recorded. When the Mac’s sound needs permission, the button asks for it.")
        case (false, false):
            notRecordingSubtitle
        }
    }

    /// What the row of a source with a switch of its own shows: off; while it is on, that
    /// recording is paused, or what keeps it from being recorded, or that it is on and recorded.
    static func status(
        of source: RecordingSwitch, isOn: Bool, recording: RecordingState, isAllowed: (Permission) -> Bool, canReadNowPlaying: Bool
    ) -> SourceStatus {
        guard isOn else { return SourceStatus(isRecording: false, text: offSubtitle) }
        guard recording.isRecordingEnabled else { return SourceStatus(isRecording: false, text: LocalizedText.recordingPaused) }
        let on = SourceStatus(isRecording: true, text: onSubtitle)
        let notRecording = SourceStatus(isRecording: false, text: notRecordingSubtitle)
        func needs(_ permission: Permission) -> SourceStatus {
            SourceStatus(isRecording: false, text: needsPermissionSubtitle, missing: [permission])
        }
        func not(_ text: String) -> SourceStatus { SourceStatus(isRecording: false, text: text) }
        let displaysAsleep = String(localized: "Displays Asleep", comment: "Under Screen or Window Text in the app's menu: nothing on the screen is recorded while the displays sleep.")
        switch source {
        case .screen:
            return switch recording.screen {
            case .capturing: on
            // Capture is starting, or still stopping from before the switches were turned on.
            case .paused, .turnedOff: notRecording
            case .displaysAsleep: not(displaysAsleep)
            case .checkingPermission: not(checkingSubtitle)
            case .needsPermission: needs(.screenRecording)
            case .couldNotStart: not(String(localized: "Can’t Record the Screen", comment: "Under Screen in the app's menu: recording the screen could not start, and is tried again."))
            case .couldNotSave(let reason): not(notSavedSubtitle(reason))
            }
        case .windowText:
            guard isAllowed(.accessibility) else { return needs(.accessibility) }
            guard recording.isLogging else { return notRecording }
            return recording.displaysAreAsleep ? not(displaysAsleep) : on
        case .typedText:
            guard isAllowed(.accessibility) else { return needs(.accessibility) }
            return recording.isLogging ? on : notRecording
        case .clipboard:
            return recording.isLogging ? on : notRecording
        case .nowPlaying:
            guard canReadNowPlaying else {
                return not(String(localized: "menu.source.notAvailable", defaultValue: "Not Available", comment: "Under Now Playing in the app's menu: what plays on the Mac can't be read on this version of macOS."))
            }
            return recording.isLogging ? on : notRecording
        case .reportedActivity:
            return isAllowed(.fullDiskAccess) ? on : needs(.fullDiskAccess)
        }
    }

    private static var checkingSubtitle: String {
        String(localized: "Checking…", comment: "While waiting for a permission or checking the progress of search preparation.")
    }

    private static var needsPermissionSubtitle: String {
        String(localized: "menu.source.needsPermission", defaultValue: "Needs Permission", comment: "Under a source of recording in the app's menu, such as Screen or Audio, while it is on but macOS has not given the app the permission to record it. Choosing the row asks for the permission.")
    }

    private static var onSubtitle: String {
        String(localized: "menu.source.on", defaultValue: "On", comment: "Under a source of recording in the app's menu, such as Screen or Clipboard, while it is on and recorded.")
    }

    private static var offSubtitle: String {
        String(localized: "menu.source.off", defaultValue: "Off", comment: "Under a source of recording in the app's menu, such as Screen or Audio, while it is turned off.")
    }

    private static var notRecordingSubtitle: String {
        String(localized: "menu.source.notRecording", defaultValue: "Not Recording", comment: "Under a source of recording in the app's menu, such as Audio or Clipboard, while it and recording are on but nothing of it is recorded.")
    }

    // The header and the sources are made once and change in place, so that the open menu they
    // are clicked in stays as it is around them.
    private lazy var fixedItems: [NSMenuItem] = makeFixedItems()

    private func makeFixedItems() -> [NSMenuItem] {
        func item(_ view: MenuToggleRowView, _ title: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: view.action, keyEquivalent: "")
            item.target = self
            item.view = view
            return item
        }
        // The header stands apart from the sources it turns, as the Wi‑Fi menu's does.
        return [item(header, LocalizedText.appName), .separator()] + Source.all.map { item(sourceRows[$0]!, $0.title) }
    }

    /// - Parameter statusBar: Where the item goes; tests give none, so that nothing shows.
    init(services: AppServices, statusBar: NSStatusBar? = .system) {
        self.services = services
        // As wide as the icon, which is wider than the menu bar is tall: the badges stand past
        // the base's right edge, and the image is placed so that it looks centred in the item.
        statusItem = statusBar?.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        // Each item says itself whether it can be chosen: a source cannot while recording is off,
        // though it has an action.
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem?.menu = menu
        // What is recorded, and what keeps something from being recorded.
        let announcers: [(Notification.Name, AnyObject)] = [
            (.captureStateDidChange, services.capture), (.soundStatusDidChange, services.audio), (.activityLogDidChange, services.activity),
            (.permissionsDidChange, services.permissions), (.permissionCheckDidChange, services.permissions),
            (.preferencesDidChange, services.preferences),
        ]
        for (name, announcer) in announcers {
            NotificationCenter.default.addObserver(forName: name, object: announcer, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            }
        }
        update()
    }

    private func update() {
        updateIcon()
        updateMenu()
    }

    /// The permissions whose absence keeps something from being recorded now: those for
    /// sound only while sound is wanted, and none of those the app records nothing with.
    private var missingPermissions: [Permission] {
        let isSoundOn = services.audio.status.isOn
        return Permission.allCases.filter {
            services.permissions.missing.contains($0) && (!$0.isForSound || isSoundOn) && $0.isForRecording
        }
    }

    /// What the icon shows: what is recorded as it is, not as it was asked for.
    var icon: StatusIcon {
        let recording = services.recording
        return StatusIcon(recording, needsAttention: recording.screen == .needsPermission || !recording.failures.isEmpty || !missingPermissions.isEmpty)
    }

    private func updateIcon() {
        let icon = icon
        statusItem?.button?.image = icon.image
        statusItem?.button?.setAccessibilityLabel(icon.accessibilityDescription)
        // What needs the user, said in words.
        var problems = missingPermissions.map(\.consequence)
        problems.insert(contentsOf: services.recording.failures.compactMap(Self.failureSentence), at: 0)
        statusItem?.button?.toolTip = problems.isEmpty ? nil : LocalizedText.sentences(problems)
    }

    private func updateMenu() {
        let preferences = services.preferences
        if !menu.items.starts(with: fixedItems, by: ===) {
            menu.removeAllItems()
            fixedItems.forEach(menu.addItem)
        }
        // The header: the app, whether it is recording, and the switch for everything it records.
        let recording = services.recording
        header.update(isOn: preferences.isRecordingEnabled, status: Self.statusLine(recording))
        // The sources are recorded only while recording is on. While it is off, they are dimmed
        // and keep the user's choices, which apply again when recording is on.
        let permissions = services.permissions
        for (source, row) in sourceRows {
            if row.isEnabled != preferences.isRecordingEnabled {
                row.enclosingMenuItem?.isEnabled = preferences.isRecordingEnabled
            }
            let status = switch source {
            case .audio: Self.audioStatus(preferences.audioRecording, recording: recording)
            case .recorded(let recorded): Self.status(
                of: recorded, isOn: preferences.records(recorded), recording: recording, isAllowed: { permissions.state(of: $0) == .allowed },
                canReadNowPlaying: services.activity.canReadNowPlaying
            )
            }
            let checking = preferences.isRecordingEnabled && source.permissions.contains(where: permissions.isChecking)
            let shown = checking ? SourceStatus(
                isRecording: status.isRecording,
                text: Self.checkingSubtitle
            ) : status
            sourceStatuses[source] = shown
            row.update(isOn: isOn(source), status: shown)
        }

        // The items under them are replaced only when they differ, and never while the menu is
        // open: AppKit's open menu keeps a row for each item it opened with, and an item put in
        // or taken out under it leaves its rows on the wrong items. They follow when it is next
        // about to open, in `menuNeedsUpdate(_:)`, where AppKit lets a delegate change items.
        guard menuOpening == nil else { return }
        replaceOtherItems()
    }

    /// Puts the items under the sources in the menu, when they differ from those it has.
    private func replaceOtherItems() {
        let items = otherItems
        let shown = menu.items.dropFirst(fixedItems.count)
        let same = items.count == shown.count && zip(items, shown).allSatisfy { new, old in
            new.isSeparatorItem == old.isSeparatorItem && new.title == old.title && new.subtitle == old.subtitle && new.isEnabled == old.isEnabled
                && new.keyEquivalent == old.keyEquivalent && new.keyEquivalentModifierMask == old.keyEquivalentModifierMask
        }
        guard !same else { return }
        while menu.items.count > fixedItems.count { menu.removeItem(at: fixedItems.count) }
        items.forEach(menu.addItem)
    }

    /// What each source's row shows now.
    private(set) var sourceStatuses: [Source: SourceStatus] = [:]

    /// Whether a source's switch is on.
    private func isOn(_ source: Source) -> Bool {
        switch source {
        case .audio: services.preferences.audioRecording.isOn
        case .recorded(let recorded): services.preferences.records(recorded)
        }
    }

    /// Identifies this opening. A permission window must not follow the user into
    /// another menu if the first one closed during a permission check.
    private var menuOpening: UUID?

    /// The items under the sources.
    private var otherItems: [NSMenuItem] {
        var items: [NSMenuItem] = []
        @discardableResult
        func add(_ title: String, _ action: Selector?, shortcut: Shortcut? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: shortcut?.menuKeyEquivalent ?? "")
            item.keyEquivalentModifierMask = shortcut?.modifiers ?? []
            item.target = self
            items.append(item)
            return item
        }
        items.append(.separator())
        // A full disk, with the place where space is freed.
        let isDiskFull = Self.offersStorage(services.recording)
        if isDiskFull {
            let item = add(String(localized: "Open \(SystemSettingsNames.storage ?? SystemSettingsNames.systemSettings)…", comment: "A command that opens a place in System Settings: where a permission is given, or Storage while the disk is full; in the app’s menu, an alert, the timeline or Settings. The placeholder is the name of that place in System Settings."), #selector(openStorage))
            item.subtitle = Self.failureSentence(.couldNotSave(.diskFull))
        }
        if isDiskFull { items.append(.separator()) }
        add(String(localized: "Search \(LocalizedText.appName)…", comment: "An item of the app's menu that opens the timeline and its search. The placeholder is the app's name as translated for the Finder; where your language gives the name another form here, write that form instead of the placeholder."), #selector(openTimeline), shortcut: GlobalShortcut.timeline.shortcut)
        let addMarker = add(String(localized: "Add Marker", comment: "A command that adds a marker at the moment shown, to find it again."), #selector(toggleMarker), shortcut: GlobalShortcut.marker.shortcut)
        addMarker.image = MarkerSymbol.marker
        // AppKit hides an item's image unless the item asks for it.
        addMarker.preferredImageVisibility = .visible
        items.append(.separator())
        add(SystemString.settings.text, #selector(openSettings), shortcut: Shortcut(keyCode: 43, modifiers: .command)) // ⌘,
        items.append(.separator())
        let quit = NSMenuItem(title: String(localized: "Quit", comment: "A button or a command that quits the app."), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        items.append(quit)
        return items
    }

    /// What the header's status line says: whether the app records, or is paused by the user.
    /// Why a source is not recorded is said under the source.
    static func statusLine(_ recording: RecordingState) -> String {
        guard recording.isRecordingEnabled else { return LocalizedText.recordingPaused }
        return recording.recordsAnything
            ? String(localized: "Recording", comment: "The app records: the status under the app's name in its menu, and what VoiceOver says of its icon in the menu bar.")
            : String(localized: "Not Recording", comment: "The status under the app's name in its menu: recording is on but nothing records.")
    }

    /// Whether the menu offers Storage: what is recorded cannot be saved for want of space.
    static func offersStorage(_ recording: RecordingState) -> Bool {
        recording.isRecordingEnabled && recording.failures.contains(.couldNotSave(.diskFull))
    }

    /// What a failure of recording means, in a sentence: the icon's help tag,
    /// and the note under the item that opens Storage.
    static func failureSentence(_ state: CaptureController.State) -> String? {
        switch state {
        case .couldNotStart: String(localized: "The screen can’t be recorded right now. Recording is tried again every 30 seconds.", comment: "The help tag of the app's icon in the menu bar when recording the screen could not start.")
        case .couldNotSave(.diskFull): String(localized: "There isn’t enough storage to save what is recorded. Recording continues once space is freed.", comment: "The help tag of the app's icon in the menu bar, and the note under the menu's item that opens Storage, when the disk is full.")
        case .couldNotSave: String(localized: "What is recorded can’t be saved.", comment: "The help tag of the app's icon in the menu bar when what is recorded cannot be saved.")
        default: nil
        }
    }

    @objc private func toggleRecording() {
        services.preferences.isRecordingEnabled.toggle()
    }

    /// Turns the source of the row, or of its menu item, on or off; or, while it is on and a
    /// permission keeps it from being recorded, asks for the permission (`ask(for:of:)`).
    /// Turned by hand, Audio is plainly on or off: a use of the microphone no longer ends it.
    @objc private func toggleSource(_ sender: Any?) {
        let view = (sender as? NSMenuItem)?.view ?? sender as? NSView
        guard let (source, _) = sourceRows.first(where: { $0.value === view }) else { return }
        choose(source)
    }

    /// The optional permission is the choice of the button inside the row. A fresh check
    /// covers only that permission for the button, or all the source needs for the switch.
    private func choose(_ source: Source, permission: Permission? = nil) {
        let required = permission.map { [$0] } ?? source.permissions
        guard !required.isEmpty else { return toggle(source) }
        let opening = menuOpening
        services.permissions.check(permissions: required) { [weak self] in
            guard let self, self.services.preferences.isRecordingEnabled, let status = self.sourceStatuses[source] else { return }
            let missing: [Permission]
            if let permission {
                guard status.partlyMissing == permission else { return }
                missing = [permission]
            } else if !status.missing.isEmpty {
                missing = status.missing
            } else {
                // A click on the switch still takes effect if the menu has since closed.
                return self.toggle(source)
            }
            guard opening == self.menuOpening, missing.allSatisfy({ !self.services.permissions.isGranted($0) }) else { return }
            self.ask(for: missing, of: source)
        }
    }

    private func toggle(_ source: Source) {
        guard services.preferences.isRecordingEnabled else { return }
        let preferences = services.preferences
        switch source {
        case .audio: preferences.audioRecording = preferences.audioRecording.isOn ? .off : .on
        case .recorded(let recorded): preferences.setRecords(recorded, !preferences.records(recorded))
        }
    }

    /// Asks for the permissions a source needs: the system's request alone when it is one
    /// request the system still shows; otherwise, a permission refused before or more than one,
    /// Settings at the source's page, with the rows of the missing permissions pointed at.
    private func ask(for missing: [Permission], of source: Source) {
        let permissions = services.permissions
        // What asks is a window in front of the menu.
        menu.cancelTracking()
        if missing.count == 1, let permission = missing.first, permission.steps(in: permissions.state(of: permission)) == [.ask] {
            Task { await permissions.ask(permission) }
        } else {
            onOpenSettings?(SettingsCatalog.destination(of: missing, on: source.settingsPage))
        }
    }

    @objc private func openTimeline() { onOpenTimeline?() }
    @objc private func toggleMarker() { onToggleMarker?() }
    @objc private func openSettings() { onOpenSettings?(nil) }
    @objc private func openStorage() { services.openSystemSettings(SystemSettingsNames.storageURL) }
}

extension StatusItemController: NSMenuDelegate {
    /// AppKit asks before it shows the menu, the moment it gives a delegate to change items.
    func menuNeedsUpdate(_ menu: NSMenu) {
        MenuBarMenuAccent.keep(in: menu)
        replaceOtherItems()
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        // A release clears the menu item's highlight but keeps the pointer in place.
        // A move to a gap, or away from the menu entirely, clears the pointer as well.
        if item == nil, NSApp.currentEvent?.type == .leftMouseUp { return }
        for row in sourceRows.values where row !== item?.view { row.clearHover() }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpening = UUID()
    }

    /// AppKit's documentation asks that the menu not be changed here; what changed while it was
    /// open waits for the next `menuNeedsUpdate(_:)`.
    func menuDidClose(_ menu: NSMenu) {
        menuOpening = nil
        for row in sourceRows.values { row.clearHover() }
    }
}
