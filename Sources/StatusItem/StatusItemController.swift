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

    private static var audioTitle: String { String(localized: "menu.audioRecording", defaultValue: "Audio Recording", comment: "A switch of the app’s menu that turns audio recording on and off: the recording of the sound the Mac plays and of what the microphone hears. The same name as the switch in Settings.") }
    private let services: AppServices
    private let statusItem: NSStatusItem?
    /// The menu as it is now; tests read it.
    let menu = NSMenu()
    /// The first item: the app's name, its status line and the switch for recording.
    private(set) lazy var header = StatusMenuHeaderView(title: LocalizedText.appName, target: self, action: #selector(toggleRecording))
    /// The second: whether sound is recorded.
    private(set) lazy var audioRow = CircleToggleRowView(
        symbolName: "waveform", title: Self.audioTitle, subtitle: Self.audioSubtitle(.off, recording: services.recording), target: self, action: #selector(toggleAudioRecording)
    )

    /// What Audio's row says under its title: off; or the sources of sound that are recorded
    /// now, only those, and, while Audio is on for one use of the microphone, that it turns
    /// itself off; or, while it is on, that recording is paused, or that nothing is recorded.
    static func audioSubtitle(_ audio: AudioRecording, recording: RecordingState) -> String {
        guard audio.isOn else { return String(localized: "menu.audio.off", defaultValue: "Off", comment: "Under Audio in the app's menu, while Audio is off.") }
        guard recording.isRecordingEnabled else { return LocalizedText.recordingPaused }
        let isThisTimeOnly = audio == .thisTimeOnly
        return switch (recording.recordsMacSound, recording.recordsMicrophone) {
        case (true, true):
            isThisTimeOnly
                ? String(localized: "Mac and Microphone, This Time Only", comment: "Under Audio in the app's menu, while Audio is on only while an app uses the microphone: what is recorded, the sound the Mac plays and the microphone, and that it turns itself off.")
                : String(localized: "Mac and Microphone", comment: "Under Audio in the app's menu: what is recorded now, the sound the Mac plays and the microphone.")
        case (true, false):
            isThisTimeOnly
                ? String(localized: "menu.audio.macThisTimeOnly", defaultValue: "Mac, This Time Only", comment: "Under Audio in the app's menu, while Audio is on only while an app uses the microphone: what is recorded, the sound the Mac plays but no microphone, and that it turns itself off.")
                : String(localized: "menu.audio.mac", defaultValue: "Mac", comment: "Under Audio in the app's menu: what is recorded now, the sound the Mac plays but no microphone.")
        case (false, true):
            isThisTimeOnly
                ? String(localized: "menu.audio.microphoneThisTimeOnly", defaultValue: "Microphone, This Time Only", comment: "Under Audio in the app's menu, while Audio is on only while an app uses the microphone: what is recorded, the microphone but not the sound the Mac plays, and that it turns itself off.")
                : String(localized: "menu.audio.microphone", defaultValue: "Microphone", comment: "Under Audio in the app's menu: what is recorded now, the microphone but not the sound the Mac plays.")
        case (false, false):
            String(localized: "menu.audio.notRecording", defaultValue: "Not Recording", comment: "Under Audio in the app's menu, while Audio and recording are on and no sound is recorded: neither the Mac's sound nor a microphone may or can be recorded.")
        }
    }
    // The two rows that turn things on and off are made once and change in place, so that the
    // open menu they are clicked in stays as it is around them.
    private lazy var toggleItems: [NSMenuItem] = ([(header, LocalizedText.appName), (audioRow, Self.audioTitle)] as [(MenuToggleRowView, String)]).map { view, title in
        let item = NSMenuItem(title: title, action: view.action, keyEquivalent: "")
        item.target = self
        item.view = view
        return item
    }

    /// - Parameter statusBar: Where the item goes; tests give none, so that nothing shows.
    init(services: AppServices, statusBar: NSStatusBar? = .system) {
        self.services = services
        // As wide as the icon, which is wider than the menu bar is tall: the badges stand past
        // the base's right edge, and the image is placed so that it looks centred in the item.
        statusItem = statusBar?.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        // Each item says itself whether it can be chosen: Audio cannot while recording is
        // off, though it has an action.
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem?.menu = menu
        // What is recorded, and what keeps something from being recorded.
        let announcers: [(Notification.Name, AnyObject)] = [
            (.captureStateDidChange, services.capture), (.soundStatusDidChange, services.audio), (.activityLogDidChange, services.activity),
            (.permissionsDidChange, services.permissions), (.preferencesDidChange, services.preferences),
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
        let isSoundOn = services.audio.status.current.isOn
        return Permission.allCases.filter {
            services.permissions.missing.contains($0) && (!$0.isForSound || isSoundOn) && $0.isForRecording
        }
    }

    /// What the icon shows: what is recorded as it is, not as it was asked for.
    var icon: StatusIcon {
        let recording = services.recording
        return StatusIcon(recording, needsAttention: recording.screen == .needsPermission || recording.screen.isFailed || !missingPermissions.isEmpty)
    }

    private func updateIcon() {
        let icon = icon
        statusItem?.button?.image = icon.image
        statusItem?.button?.setAccessibilityLabel(icon.accessibilityDescription)
        // What needs the user, said in words.
        var problems = missingPermissions.map(\.consequence)
        if let failure = Self.failureSentence(services.capture.state) { problems.insert(failure, at: 0) }
        statusItem?.button?.toolTip = problems.isEmpty ? nil : LocalizedText.sentences(problems)
    }

    private func updateMenu() {
        let preferences = services.preferences
        if !menu.items.starts(with: toggleItems, by: ===) {
            menu.removeAllItems()
            toggleItems.forEach(menu.addItem)
        }
        // The header: the app, whether it is recording, and the switch for everything it records.
        let recording = services.recording
        header.update(isOn: preferences.isRecordingEnabled, status: Self.statusLine(recording))
        // Sound is recorded only while recording is on. While it is off, Audio is dimmed and
        // keeps the user's choice, which applies again when recording is on.
        toggleItems[1].isEnabled = preferences.isRecordingEnabled
        audioRow.update(isOn: preferences.audioRecording.isOn, subtitle: Self.audioSubtitle(preferences.audioRecording, recording: recording))

        // The items under them are replaced only when they differ, and never while the menu is
        // open: AppKit's open menu keeps a row for each item it opened with, and an item put in
        // or taken out under it leaves its rows on the wrong items. They follow when it closes.
        guard !isMenuOpen else { return }
        let items = otherItems
        let shown = menu.items.dropFirst(toggleItems.count)
        let same = items.count == shown.count && zip(items, shown).allSatisfy { new, old in
            new.isSeparatorItem == old.isSeparatorItem && new.title == old.title && new.subtitle == old.subtitle && new.isEnabled == old.isEnabled
                && new.keyEquivalent == old.keyEquivalent && new.keyEquivalentModifierMask == old.keyEquivalentModifierMask
        }
        guard !same else { return }
        while menu.items.count > toggleItems.count { menu.removeItem(at: toggleItems.count) }
        items.forEach(menu.addItem)
    }

    /// Whether the menu is open now; tests set it through the menu's delegate.
    private var isMenuOpen = false

    /// The items under the header and Audio.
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
        let sound = services.audio.status.current
        if sound.isOn, sound.microphonePermission == .allowed, sound.microphones.isEmpty {
            add(String(localized: "No Microphone", comment: "A line of the app's menu while Audio is on and the Mac has no microphone."), nil).isEnabled = false
        }
        items.append(.separator())
        // What is not being recorded for want of a permission, each with the way to allow it.
        let missing = missingPermissions
        for permission in missing {
            let item = add(permission.allowTitle, #selector(allowPermission(_:)))
            item.subtitle = permission.consequence
            item.representedObject = permission.rawValue
        }
        // A full disk, with the place where space is freed.
        let isDiskFull = Self.offersStorage(services.recording)
        if isDiskFull {
            let item = add(String(localized: "Open \(SystemSettingsNames.storage ?? SystemSettingsNames.systemSettings)…", comment: "A command that opens where a permission is given: an item of the app’s menu, or a button in Settings. The placeholder is the name of that place in System Settings."), #selector(openStorage))
            item.subtitle = Self.failureSentence(services.capture.state)
        }
        if !missing.isEmpty || isDiskFull { items.append(.separator()) }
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

    /// What the header's status line says: whether the app records, paused by the user, and
    /// while recording is on but the screen is not recorded, why.
    static func statusLine(_ recording: RecordingState) -> String {
        let notRecording = String(localized: "Not Recording", comment: "The status under the app's name in its menu: recording is on but nothing records yet.")
        let isRecording = String(localized: "Recording", comment: "The app records: the status under the app's name in its menu, and what VoiceOver says of its icon in the menu bar.")
        guard recording.isRecordingEnabled else { return LocalizedText.recordingPaused }
        return switch recording.screen {
        case .capturing: isRecording
        // The screen's recording is starting; the rest may already record.
        case .paused: recording.recordsAnything ? isRecording : notRecording
        case .turnedOff: recording.recordsAnything ? String(localized: "Recording Without Screen", comment: "The status under the app's name in its menu: the app records, but the user turned off recording the screen in Settings.") : notRecording
        case .displaysAsleep: String(localized: "Displays Asleep", comment: "The status under the app's name in its menu: nothing is recorded while the displays sleep.")
        case .needsPermission: String(localized: "Not Allowed in \(SystemSettingsNames.privacyAndSecurity ?? SystemSettingsNames.systemSettings)", comment: "The status under the app's name in its menu: the app may not record the screen. The placeholder is the name of System Settings' Privacy & Security, or of System Settings.")
        case .couldNotStart: String(localized: "Can’t Record the Screen", comment: "The status under the app's name in its menu: recording the screen could not start, and is tried again.")
        case .couldNotSave(.diskFull): String(localized: "Not Enough Storage", comment: "The status under the app's name in its menu: what is recorded cannot be saved because the disk is full.")
        case .couldNotSave: String(localized: "Can’t Save Recordings", comment: "The status under the app's name in its menu: what is recorded cannot be saved.")
        }
    }

    /// Whether the menu offers Storage: what is recorded cannot be saved for want of space.
    static func offersStorage(_ recording: RecordingState) -> Bool {
        recording.isRecordingEnabled && recording.screen == .couldNotSave(.diskFull)
    }

    /// What a failure of the screen's recording means, in a sentence: the icon's help tag,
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

    /// Turned by hand, Audio is plainly on or off: a use of the microphone no longer ends it.
    @objc private func toggleAudioRecording() {
        services.preferences.audioRecording = services.preferences.audioRecording.isOn ? .off : .on
    }

    @objc private func openTimeline() { onOpenTimeline?() }
    @objc private func toggleMarker() { onToggleMarker?() }
    @objc private func openSettings() { onOpenSettings?(nil) }
    @objc private func openStorage() { services.openSystemSettings(SystemSettingsNames.storageURL) }

    /// Opens the permission's row in Settings, on the page of what needs it, where it is
    /// asked for and where what it gives is said.
    @objc private func allowPermission(_ sender: NSMenuItem) {
        guard let permission = (sender.representedObject as? String).flatMap(Permission.init(rawValue:)) else { return }
        onOpenSettings?(SettingsCatalog.destination(of: permission))
    }
}

extension StatusItemController: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        updateMenu()
    }
}
