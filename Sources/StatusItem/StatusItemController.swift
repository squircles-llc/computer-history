import AppKit

/// The menu bar item: shows whether capture is running and offers the main commands.
final class StatusItemController: NSObject, NSMenuDelegate {
    var onOpenTimeline: (() -> Void)?
    var onStarMoment: (() -> Void)?
    var onOpenSettings: (() -> Void)?

    private let services: AppServices
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

    init(services: AppServices) {
        self.services = services
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        NotificationCenter.default.addObserver(
            forName: .captureStateDidChange, object: services.capture, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateIcon() }
        }
        updateIcon()
    }

    private func updateIcon() {
        let (symbolName, description) = switch services.capture.state {
        case .capturing: ("backward.fill", "Recording")
        case .paused: ("pause.fill", "Paused")
        case .needsPermission: ("exclamationmark.triangle.fill", "Screen Recording permission needed")
        case .failed: ("exclamationmark.triangle.fill", "Not recording")
        case .displaysAsleep: ("backward.fill", "Recording when the displays wake")
        }
        statusItem.button?.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: description)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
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
        add("Search Computer History…", #selector(openTimeline), shortcut: preferences.timelineShortcut)
        add("Star Moment", #selector(starMoment), shortcut: preferences.starShortcut)
        menu.addItem(.separator())
        if services.capture.state == .needsPermission {
            add("Allow Screen Recording…", #selector(openScreenRecordingSettings))
        }
        add("Screen Capture", #selector(toggleCapture)).state = preferences.isCaptureEnabled ? .on : .off
        add("Audio Capture", #selector(toggleAudioCapture)).state = preferences.isAudioCaptureEnabled ? .on : .off
        let sound = services.audio.status.current
        if sound.isOn {
            if sound.microphonePermission == .refused {
                add("Allow Microphone Access…", #selector(openMicrophoneSettings))
            } else if sound.microphones.isEmpty {
                add("No Microphone", nil)
            }
            if sound.systemSoundPermission == .refused {
                add("Allow System Audio Recording…", #selector(openScreenRecordingSettings))
            }
        }
        menu.addItem(.separator())
        add("Settings…", #selector(openSettings), shortcut: Shortcut(keyCode: 43, modifiers: .command)) // ⌘,
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func toggleCapture() {
        services.capture.setCaptureEnabled(!services.preferences.isCaptureEnabled)
    }

    @objc private func toggleAudioCapture() {
        services.preferences.isAudioCaptureEnabled.toggle()
    }

    @objc private func openMicrophoneSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }

    @objc private func openTimeline() { onOpenTimeline?() }
    @objc private func starMoment() { onStarMoment?() }
    @objc private func openSettings() { onOpenSettings?() }

    @objc private func openScreenRecordingSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }
}
