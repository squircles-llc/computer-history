import AppKit

/// Offers to record audio when an app uses a microphone while Audio is off, and turns Audio
/// off again when it was turned on for one use of the microphone and no app holds one.
///
/// The offer is made when an app that is not a system service has held a microphone for
/// `wait`, while recording is on, Audio is off, offers are on in Settings, the screen is not
/// locked and notifications are allowed; never for an excluded app, this app, or an app the
/// user answered "Don’t Suggest" for. It reads what the activity log reads
/// (`audioInputInUse`, whose `bundleID` is the app the holding process works for), so a
/// browser's helper counts as the browser, and the offer and the log cannot disagree. One use
/// is offered once: a use goes on through a release of the microphone shorter than `grace`.
/// The offer is taken back when the app lets the microphone go, when Audio is turned on or
/// when it can no longer be made.
final class AudioOffer {
    /// The category of every offer's notification, which holds its actions.
    static let category = "audioOffer"

    /// The identifier of the offer for one use of the microphone: its app and when the use
    /// began. Each offer has its own, so that an answer to an offer that has ended is never
    /// taken for an answer to a later one.
    static func identifier(app bundleID: String, useStart: Date) -> String {
        "\(category).\(bundleID).\(useStart.timeIntervalSinceReferenceDate)"
    }
    /// How long an app holds a microphone before the offer: a level check, a permission test or
    /// a short press to talk passes without one.
    static let wait: TimeInterval = 5
    /// How long a use of the microphone outlasts its release: an app that takes the microphone
    /// again within it goes on with the same use, and Audio on for one use stays on through it.
    /// The same time the recording of sound waits before it ends a recording.
    static let grace: TimeInterval = 30
    /// The kind of the log's events about an offer.
    nonisolated static let eventKind = "audioOffer"

    static let recordThisTimeOnly = "recordThisTimeOnly"
    static let keepRecordingOn = "keepRecordingOn"
    static let dontSuggest = "dontSuggest"
    static let notNow = "notNow"

    /// FaceTime and phone calls on the Mac hold the microphone through a system service, which
    /// has no app; which service is not yet seen in a real call. Until it is, those calls make
    /// no offer. A service seen holding the microphone for an app is named here by its bundle
    /// identifier, with the app the offer names.
    nonisolated static let callServices: [String: String] = [:]

    /// An app that can be offered for.
    struct App: Equatable {
        var bundleID: String
        var name: String
        var icon: NSImage
    }

    /// What the offer is, as the log keeps it.
    nonisolated struct Event: Encodable, Equatable, Sendable {
        enum Step: String, Encodable, Sendable {
            /// The notification was set.
            case offered
            case recordThisTimeOnly, keepRecordingOn, dontSuggest, notNow
            /// The notification was closed.
            case closed
            /// Taken back, not answered, because it no longer held.
            case withdrawn
        }

        var step: Step
        /// The app the offer names.
        var bundleID: String
        var name: String
        /// The process that holds the microphone, by its own bundle identifier.
        var process: String?
        /// Where it was answered.
        var place: String?
    }

    /// The parts of the Mac the offer works through; tests give their own.
    struct System {
        /// The app with this bundle identifier when it runs as an app and is not a system
        /// service (a program in `/System/Library`); `nil` otherwise.
        var app: (String) -> App?
        var clock: () -> Date
        /// Calls an action once, after some seconds.
        var after: (TimeInterval, @escaping @MainActor () -> Void) -> Void
        /// Has the log read every source now.
        var readNow: () -> Void
        /// Keeps an event in the log.
        var record: (Event) -> Void
    }

    /// One use of the microphone by an app.
    private struct Use {
        var start: Date
        var lastSeen: Date
        var process: String?
        var isOffered = false
    }

    private let preferences: Preferences
    private let permissions: PermissionMonitor
    private let notices: Notices
    private let system: System
    private var uses: [String: Use] = [:]
    /// The apps that hold a microphone, as last read.
    private var holders: Set<String> = []
    private var isScreenLocked = false
    /// The offer that stands: notified, and still true.
    private var standing: (app: App, process: String?, identifier: String)?
    /// The apps whose wait ends at a read already asked for.
    private var waiting: Set<String> = []
    /// While Audio is on for one use: when an app last held a microphone, or when that began
    /// to be counted.
    private var lastHeld: Date?
    private var observers: [any NSObjectProtocol] = []

    init(preferences: Preferences, permissions: PermissionMonitor, notices: Notices, system: System) {
        self.preferences = preferences
        self.permissions = permissions
        self.notices = notices
        self.system = system
        for (name, object) in [(Notification.Name.preferencesDidChange, preferences as AnyObject), (.permissionsDidChange, permissions)] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.evaluate() }
            })
        }
    }

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Takes in what the log read: the microphones in use and whether the screen is locked.
    func update(_ readings: [StateReading]) {
        let now = system.clock()
        isScreenLocked = readings.contains { $0.kind == SessionStateSource.screenLockedKind }
        let inputs = readings.filter { $0.kind == AudioStateSource.inputUseKind }
        updateTimedAudio(anyHolder: !inputs.isEmpty, at: now)
        var held: [String: String?] = [:]
        for reading in inputs {
            guard let app = reading.bundleID ?? reading.identifier.flatMap({ Self.callServices[$0] }) else { continue }
            held[app] = reading.identifier
        }
        for (app, process) in held {
            uses[app, default: Use(start: now, lastSeen: now, process: process)].lastSeen = now
        }
        uses = uses.filter { held[$0.key] != nil || now.timeIntervalSince($0.value.lastSeen) < Self.grace }
        holders = Set(held.keys)
        evaluate()
    }

    /// Ends Audio that is on for one use when no app has held a microphone for `grace`. Not
    /// counted while recording is paused: the log reads nothing then.
    private func updateTimedAudio(anyHolder: Bool, at now: Date) {
        guard preferences.audioRecording == .thisTimeOnly, preferences.isRecordingEnabled else {
            lastHeld = nil
            return
        }
        guard !anyHolder, let lastHeld else {
            lastHeld = now
            return
        }
        if now.timeIntervalSince(lastHeld) >= Self.grace {
            self.lastHeld = nil
            preferences.audioRecording = .off
        }
    }

    /// Whether an offer can be made, and stand, now.
    private var canOffer: Bool {
        guard preferences.isRecordingEnabled, preferences.audioRecording == .off, preferences.suggestsAudioRecording, !isScreenLocked,
              // An offer is a notification: one standing when they are refused is taken back.
              permissions.state(of: .notifications) != .refused
        else { return false }
        // Accepting would record nothing.
        return !(permissions.state(of: .microphone) == .refused && permissions.state(of: .systemAudio) == .refused)
    }

    /// Whether the offer may name an app.
    private func mayOffer(for bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return id != Bundle.main.bundleIdentifier?.lowercased() && !preferences.excludedBundleIDs.appIdentifiers.contains(id)
            && !preferences.audioNotSuggestedBundleIDs.appIdentifiers.contains(id)
    }

    /// Takes back an offer that no longer holds, and makes one that is due.
    private func evaluate() {
        if let standing, !(canOffer && holders.contains(standing.app.bundleID) && mayOffer(for: standing.app.bundleID)) {
            self.standing = nil
            notices.withdraw(standing.identifier)
            system.record(Event(step: .withdrawn, bundleID: standing.app.bundleID, name: standing.app.name, process: standing.process))
        }
        guard standing == nil, canOffer else { return }
        let now = system.clock()
        for (bundleID, use) in uses.sorted(by: { $0.value.start < $1.value.start }) where holders.contains(bundleID) && !use.isOffered {
            guard mayOffer(for: bundleID), let app = system.app(bundleID) else { continue }
            let held = now.timeIntervalSince(use.start)
            guard held >= Self.wait else {
                // The log is read when the wait ends, as no announcement may come then.
                if waiting.insert(bundleID).inserted {
                    system.after(Self.wait - held) { [weak self] in
                        self?.waiting.remove(bundleID)
                        self?.system.readNow()
                    }
                }
                continue
            }
            if permissions.state(of: .notifications) == .notDecided {
                // Asked at the first use that would make an offer; the answer comes back as a
                // change of the permissions.
                Task { [permissions] in await permissions.ask(.notifications) }
            } else {
                offer(app, process: use.process, identifier: Self.identifier(app: bundleID, useStart: use.start))
            }
            return
        }
    }

    private func offer(_ app: App, process: String?, identifier: String) {
        uses[app.bundleID]?.isOffered = true
        standing = (app, process, identifier)
        notices.post(notice(for: app, identifier: identifier))
        system.record(Event(step: .offered, bundleID: app.bundleID, name: app.name, process: process))
    }

    /// The notification's action that records while the microphone is in use.
    static var recordThisTimeOnlyTitle: String {
        String(localized: "Record This Time Only", comment: "An action of the notification that offers to record audio: records while the app uses the microphone, then stops.")
    }

    /// The notification's action that turns audio recording on.
    static var keepRecordingOnTitle: String {
        String(localized: "Keep Audio Recording On", comment: "An action of the notification that offers to record audio: turns audio recording on and leaves it on.")
    }

    /// The action and button that stop the offers for an app.
    static func dontSuggestTitle(_ app: String) -> String {
        String(localized: "Don’t Suggest for \(app)", comment: "A button of the offer to record audio: no longer offers it when this app uses the microphone. The placeholder is the app's name.")
    }

    /// The banner shared by the notification and its example in Settings.
    static func banner(for app: String) -> (title: String, body: String) {
        (
            title: String(localized: "Record Audio with \(LocalizedText.appName)?", comment: "The title of the notification that offers to record audio while an app uses the microphone. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."),
            body: String(localized: "\(app) is using the microphone.", comment: "The notification that offers to record audio. The placeholder is the name of the app that uses the microphone.")
        )
    }

    /// The offer for an app: the notification and the alert its click opens. It holds, and
    /// is answered, only while it is the offer that stands.
    func notice(for app: App, identifier: String) -> Notice {
        let dontSuggest = Self.dontSuggestTitle(app.name)
        let banner = Self.banner(for: app.name)
        return Notice(
            identifier: identifier,
            category: Self.category,
            title: banner.title, body: banner.body,
            actions: [
                .init(choice: Self.recordThisTimeOnly, title: Self.recordThisTimeOnlyTitle),
                .init(choice: Self.keepRecordingOn, title: Self.keepRecordingOnTitle),
                .init(choice: Self.dontSuggest, title: dontSuggest),
            ],
            reportsClosing: true,
            alert: {
                Notice.Alert(
                    message: String(localized: "Record audio with \(LocalizedText.appName)?", comment: "The title of the alert that offers to record audio while an app uses the microphone. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."),
                    informativeText: String(localized: "\(app.name) is using the microphone. Recording stops when the microphone is no longer in use.", comment: "The alert that offers to record audio. The placeholder is the name of the app that uses the microphone."),
                    checkbox: String(localized: "Keep audio recording on afterward", comment: "A checkbox of the alert that offers to record audio: leaves audio recording on once the microphone is no longer in use."),
                    buttons: [
                        .init(title: String(localized: "Record", comment: "The button of the alert that offers to record audio, which records."), role: .default, choice: Self.recordThisTimeOnly, choiceWhenChecked: Self.keepRecordingOn),
                        .init(title: dontSuggest, role: .other, choice: Self.dontSuggest),
                        .init(title: SystemString.notNow.text, role: .cancel, choice: Self.notNow),
                    ],
                    icon: Self.icon(badgedWith: app.icon)
                )
            },
            holds: { [weak self] in self?.standing?.identifier == identifier },
            answer: { [weak self] choice, place in self?.answer(choice, at: place, for: app, offer: identifier) }
        )
    }

    /// Takes an answer to the offer `offer`. An answer to an offer that no longer stands is
    /// refused: its sentence is no longer true, and it was not given to the offer that stands.
    private func answer(_ choice: String?, at place: Notice.Place, for app: App, offer: String) {
        guard let standing, standing.identifier == offer, canOffer, mayOffer(for: app.bundleID) else { return }
        let step = choice.flatMap(Event.Step.init(rawValue:)) ?? .closed
        system.record(Event(step: step, bundleID: app.bundleID, name: app.name, process: standing.process, place: place.rawValue))
        switch step {
        case .dontSuggest:
            self.standing = nil
            notices.withdraw(offer)
            preferences.audioNotSuggestedBundleIDs.insert(app.bundleID)
        case .recordThisTimeOnly, .keepRecordingOn:
            self.standing = nil
            notices.withdraw(offer)
            lastHeld = system.clock()
            preferences.audioRecording = step == .recordThisTimeOnly ? .thisTimeOnly : .on
        case .notNow, .closed, .offered, .withdrawn:
            // The offer stands until the use ends, and is not made again for it.
            break
        }
    }

    /// The app's icon with the icon of the app that uses the microphone as a badge at its
    /// lower trailing corner, as the system's alerts badge an icon.
    static func icon(badgedWith badge: NSImage) -> NSImage {
        let base = NSApp.applicationIconImage ?? NSImage()
        return NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            base.draw(in: rect)
            let side = rect.width / 2
            let isRightToLeft = NSApp.userInterfaceLayoutDirection == .rightToLeft
            badge.draw(in: NSRect(x: isRightToLeft ? rect.minX : rect.maxX - side, y: rect.minY, width: side, height: side))
            return true
        }
    }
}

extension AudioOffer.System {
    /// The Mac: its running apps, the clock, the activity log.
    static func real(activity: ActivityController) -> Self {
        Self(
            app: { bundleID in
                guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { $0.activationPolicy != .prohibited }),
                      let url = running.bundleURL, !url.path.hasPrefix("/System/Library/") else { return nil }
                // Nothing here reads the bundle, which can wait without end on a volume that
                // waits for the user's answer: the name is Launch Services', and the icon is the
                // catalog's, which reads the system's apart and has the library's until then.
                return AudioOffer.App(
                    bundleID: bundleID, name: running.localizedName ?? url.deletingPathExtension().lastPathComponent,
                    icon: AppCatalog.shared.icon(for: bundleID)
                )
            },
            clock: Date.init,
            after: { seconds, action in
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated(action) }
            },
            readNow: { activity.readNow() },
            record: { event in
                activity.record(event: AudioOffer.eventKind, identifier: event.bundleID, value: event, bundleID: event.bundleID)
            }
        )
    }
}
