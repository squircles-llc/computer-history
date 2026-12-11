import AppKit

/// The menu bar item: shows whether recording is running and offers the main commands.
///
/// The menu is made again whenever something it shows changes, never as it opens, so
/// that opening it waits on nothing.
final class StatusItemController: NSObject {
    var onOpenTimeline: (() -> Void)?
    var onStarMoment: (() -> Void)?
    var onOpenSettings: (() -> Void)?

    private let services: AppServices
    private let statusItem: NSStatusItem?
    /// The menu as it is now; tests read it.
    let menu = NSMenu()

    /// - Parameter statusBar: Where the item goes; tests give none, so that nothing shows.
    init(services: AppServices, statusBar: NSStatusBar? = .system) {
        self.services = services
        // As wide as the icon, which is wider than the menu bar is tall: the badges stand past
        // the base's right edge, and the image is placed so that it looks centred in the item.
        statusItem = statusBar?.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        // Each item says itself whether it can be chosen: Audio Recording cannot while
        // Recording is off, though it has an action.
        menu.autoenablesItems = false
        statusItem?.menu = menu
        NotificationCenter.default.addObserver(
            forName: .captureStateDidChange, object: services.capture, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        let announcers: [(Notification.Name, AnyObject)] = [
            (.permissionsDidChange, services.permissions), (.soundStatusDidChange, services.audio), (.preferencesDidChange, services.preferences),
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
    /// sound only while sound is wanted, and not the one for what the system recorded.
    private var missingPermissions: [Permission] {
        let isSoundOn = services.audio.status.current.isOn
        return Permission.allCases.filter {
            services.permissions.missing.contains($0) && (!$0.isForSound || isSoundOn) && !$0.isForReading
        }
    }

    /// What the icon shows: the state of recording as it is, not as it was asked for.
    var icon: StatusIcon {
        let state = services.capture.state
        let sound = services.audio.status.current
        return StatusIcon(
            // Displays that sleep show nothing to record; recording goes on when they wake.
            isRecording: state == .capturing || state == .displaysAsleep,
            isRecordingAudio: sound.isOn && (!sound.microphones.isEmpty || sound.systemSoundPermission == .allowed),
            needsAttention: state == .needsPermission || state == .failed || !missingPermissions.isEmpty
        )
    }

    private func updateIcon() {
        let icon = icon
        statusItem?.button?.image = icon.image
        statusItem?.button?.setAccessibilityLabel(icon.accessibilityDescription)
        // What needs the user, said in words.
        var problems = missingPermissions.map(\.consequence)
        if services.capture.state == .failed { problems.insert("Recording could not start, or what was recorded could not be saved.", at: 0) }
        statusItem?.button?.toolTip = problems.isEmpty ? nil : problems.joined(separator: " ")
    }

    private func updateMenu() {
        menu.removeAllItems()
        @discardableResult
        func add(_ title: String, _ action: Selector?, shortcut: Shortcut? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: shortcut?.menuKeyEquivalent ?? "")
            item.keyEquivalentModifierMask = shortcut?.modifiers ?? []
            item.target = self
            menu.addItem(item)
            return item
        }
        let preferences = services.preferences
        // What is not being recorded for want of a permission comes first, each with the
        // way to allow it.
        let missing = missingPermissions
        for permission in missing {
            let item = add(
                permission.settingsName.map { "Allow \($0)…" } ?? "Open \(permission.settingsPlace)…", #selector(allowPermission(_:))
            )
            item.subtitle = permission.consequence
            item.representedObject = permission.rawValue
        }
        if !missing.isEmpty { menu.addItem(.separator()) }
        add("Search Computer History…", #selector(openTimeline), shortcut: preferences.timelineShortcut)
        add("Star Moment", #selector(starMoment), shortcut: preferences.starShortcut)
        menu.addItem(.separator())
        let recording = add("Recording", #selector(toggleRecording))
        recording.state = preferences.isRecordingEnabled ? .on : .off
        // AppKit hides a menu item's image unless the item asks for it to be shown.
        recording.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil)
        recording.preferredImageVisibility = .visible
        // Sound is recorded only while recording is on. While it is off, Audio Recording is
        // dimmed and keeps the user's choice, which applies again when recording is on.
        let audio = add("Audio Recording", #selector(toggleAudioRecording))
        audio.state = preferences.isAudioRecordingEnabled ? .on : .off
        audio.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
        audio.preferredImageVisibility = .visible
        if !preferences.isRecordingEnabled {
            audio.isEnabled = false
            audio.subtitle = "Turn on Recording to use Audio Recording."
        }
        let sound = services.audio.status.current
        if sound.isOn, sound.microphonePermission == .allowed, sound.microphones.isEmpty {
            add("No Microphone", nil).isEnabled = false
        }
        menu.addItem(.separator())
        add("Settings…", #selector(openSettings), shortcut: Shortcut(keyCode: 43, modifiers: .command)) // ⌘,
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func toggleRecording() {
        services.preferences.isRecordingEnabled.toggle()
    }

    @objc private func toggleAudioRecording() {
        services.preferences.isAudioRecordingEnabled.toggle()
    }

    @objc private func openTimeline() { onOpenTimeline?() }
    @objc private func starMoment() { onStarMoment?() }
    @objc private func openSettings() { onOpenSettings?() }

    @objc private func allowPermission(_ sender: NSMenuItem) {
        (sender.representedObject as? String).flatMap(Permission.init(rawValue:)).map(services.permissions.request)
    }
}
