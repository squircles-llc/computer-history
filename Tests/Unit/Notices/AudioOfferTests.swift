import AppKit
import Testing
import UserNotifications
@testable import App

/// The offer to record audio: when it is made and taken back, what its choices do, and when
/// Audio on for one use of the microphone ends.
@MainActor @Suite(.timeLimit(.minutes(1))) struct AudioOfferTests {
    @MainActor private final class Mac {
        let test = TestNotices()
        let preferences: Preferences
        let permissions: PermissionMonitor
        var states: [Permission: PermissionState] = [:]
        var asked: [Permission] = []
        /// The apps that run, by bundle identifier; the others are system services.
        var apps: Set<String> = ["com.google.Chrome", "us.zoom.xos"]
        var events: [AudioOffer.Event] = []
        var timers: [(at: Date, action: @MainActor () -> Void)] = []
        var reads = 0
        lazy var audioOffer = AudioOffer(preferences: preferences, permissions: permissions, notices: test.notices, system: AudioOffer.System(
            app: { [weak self] bundleID in
                self?.apps.contains(bundleID) == true ? AudioOffer.App(bundleID: bundleID, name: bundleID == "us.zoom.xos" ? "zoom.us" : "Google Chrome", icon: NSImage()) : nil
            },
            clock: { [test] in test.clock },
            after: { [weak self, test] seconds, action in self?.timers.append((test.clock + seconds, action)) },
            readNow: { [weak self] in self?.reads += 1 },
            record: { [weak self] in self?.events.append($0) }
        ))

        init() async throws {
            preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "AudioOfferTests-\(UUID().uuidString)")))
            var system = PermissionSystem.test { _ in true }
            let box = Box()
            system.state = { box.mac?.states[$0] ?? .allowed }
            system.ask = { permission in
                box.mac?.asked.append(permission)
                box.mac?.states[permission] = .allowed
            }
            permissions = await PermissionMonitor(system: system, workspace: NotificationCenter(), clock: TestClock())
            box.mac = self
        }

        @MainActor final class Box { weak var mac: Mac? }

        /// The log read: these processes hold a microphone, for these apps (`nil` for none).
        func read(_ holders: [(process: String, app: String?)], locked: Bool = false) {
            var readings = holders.map { StateReading(kind: AudioStateSource.inputUseKind, identifier: $0.process, value: ["processName": $0.process], bundleID: $0.app) }
            if locked { readings.append(StateReading(kind: SessionStateSource.screenLockedKind)) }
            audioOffer.update(readings)
        }

        /// Moves the clock on, calling the timers that come due.
        func pass(_ seconds: TimeInterval) {
            test.clock += seconds
            let due = timers.filter { $0.at <= test.clock }
            timers.removeAll { $0.at <= test.clock }
            due.forEach { $0.action() }
        }

        var steps: [AudioOffer.Event.Step] { events.map(\.step) }

        /// The identifier of the offer whose notification is set now.
        var offer: String {
            get throws { try #require(test.set.values.first { $0.content.categoryIdentifier == AudioOffer.category }).identifier }
        }

        /// Answers the offer whose notification is set now.
        func answer(_ action: String) throws {
            test.notices.respond(to: try offer, action: action)
        }
    }

    private static let chrome = (process: "com.google.Chrome.helper", app: Optional("com.google.Chrome"))

    /// An app that holds a microphone for 5 s gets one offer, named by the app its helper works for.
    @Test func anAppHoldingTheMicrophoneFor5SecondsIsOfferedOnce() async throws {
        let mac = try await Mac()
        mac.read([Self.chrome])
        #expect(mac.events.isEmpty && mac.timers.count == 1)
        // The log is read again when the wait ends.
        mac.pass(5)
        #expect(mac.reads == 1)
        mac.read([Self.chrome])
        let request = try #require(mac.test.set[try mac.offer])
        #expect(request.identifier == AudioOffer.identifier(app: "com.google.Chrome", useStart: Date(timeIntervalSinceReferenceDate: 0)))
        #expect(request.content.title == "Record Audio with \(LocalizedText.appName)?")
        #expect(request.content.body == "Google Chrome is using the microphone.")
        #expect(mac.test.actionTitles(of: AudioOffer.category) == ["Record This Time Only", "Keep Audio Recording On", "Don’t Suggest for Google Chrome"])
        #expect(mac.events == [AudioOffer.Event(step: .offered, bundleID: "com.google.Chrome", name: "Google Chrome", process: "com.google.Chrome.helper")])

        // Not again for the same use, nor when the app takes the microphone again within 30 s.
        mac.pass(5)
        mac.read([Self.chrome])
        mac.read([])
        #expect(mac.steps == [.offered, .withdrawn])
        #expect(mac.test.entries.last == "remove \(request.identifier)")
        mac.pass(20)
        mac.read([])
        mac.read([Self.chrome])
        mac.pass(10)
        mac.read([Self.chrome])
        #expect(mac.steps == [.offered, .withdrawn])
        // A new use, after the microphone was free for 30 s, is offered again.
        mac.read([])
        mac.pass(31)
        mac.read([])
        mac.read([Self.chrome])
        mac.pass(5)
        mac.read([Self.chrome])
        #expect(mac.steps == [.offered, .withdrawn, .offered])
    }

    /// No offer for a short hold, a system service, an excluded app, an app answered "Don’t
    /// Suggest", while Audio is on, recording is paused, the screen is locked or offers are off.
    @Test func noOfferWhereTheRuleSaysNone() async throws {
        func noOffer(_ change: (Mac) -> Void, holders: [(process: String, app: String?)] = [Self.chrome], locked: Bool = false) async throws {
            let mac = try await Mac()
            change(mac)
            await mac.permissions.check().value
            mac.read(holders, locked: locked)
            mac.pass(6)
            mac.read(holders, locked: locked)
            #expect(mac.events.isEmpty && mac.test.set.isEmpty)
        }
        let shortHold = try await Mac()
        shortHold.read([Self.chrome])
        shortHold.pass(3)
        shortHold.read([])
        shortHold.pass(3)
        shortHold.read([])
        #expect(shortHold.events.isEmpty)
        try await noOffer({ _ in }, holders: [(process: "com.apple.avconferenced", app: nil)])
        try await noOffer({ $0.apps = [] })
        try await noOffer({ $0.preferences.excludedBundleIDs = ["com.google.Chrome"] })
        try await noOffer({ $0.preferences.audioNotSuggestedBundleIDs = ["com.google.Chrome"] })
        try await noOffer({ $0.preferences.audioNotSuggestedBundleIDs = ["COM.GOOGLE.chrome"] })
        try await noOffer({ $0.preferences.excludedBundleIDs = ["com.google.chrome"] })
        try await noOffer({ $0.preferences.audioRecording = .on })
        try await noOffer({ $0.preferences.isRecordingEnabled = false })
        try await noOffer({ $0.preferences.suggestsAudioRecording = false })
        try await noOffer({ _ in }, locked: true)
        try await noOffer({ $0.states = [.notifications: .refused] })
        // Accepting would record nothing.
        try await noOffer({ $0.states = [.microphone: .refused, .systemAudio: .refused] })
    }

    /// Notifications not decided are asked for at the first use that would make an offer.
    @Test func notificationsAreAskedForAtTheFirstOffer() async throws {
        let mac = try await Mac()
        mac.states = [.notifications: .notDecided]
        await mac.permissions.check().value
        mac.read([Self.chrome])
        #expect(mac.asked.isEmpty)
        mac.pass(5)
        mac.read([Self.chrome])
        while mac.events.isEmpty { await Task.yield() }
        #expect(mac.asked == [.notifications] && mac.steps == [.offered])
    }

    /// "Record This Time Only" turns Audio on until no app has held a microphone for 30 s, any app.
    @Test func recordThisTimeOnlyEndsWhenNoAppHoldsTheMicrophone() async throws {
        let mac = try await Mac()
        mac.read([Self.chrome])
        mac.pass(5)
        mac.read([Self.chrome])
        try mac.answer(AudioOffer.recordThisTimeOnly)
        #expect(mac.preferences.audioRecording == .thisTimeOnly)
        #expect(mac.steps == [.offered, .recordThisTimeOnly])
        #expect(mac.events.last?.place == "notification")
        // Chrome lets go and another app holds on: Audio stays on.
        mac.pass(5)
        mac.read([(process: "us.zoom.xos", app: "us.zoom.xos")])
        mac.pass(40)
        mac.read([(process: "us.zoom.xos", app: "us.zoom.xos")])
        #expect(mac.preferences.audioRecording == .thisTimeOnly)
        // Free for less than 30 s: still on. Then off.
        mac.read([])
        mac.pass(25)
        mac.read([])
        #expect(mac.preferences.audioRecording == .thisTimeOnly)
        mac.pass(5)
        mac.read([])
        #expect(mac.preferences.audioRecording == .off)
        // No withdrawal was logged for the answered offer.
        #expect(!mac.steps.contains(.withdrawn))
    }

    /// Turned off or on by hand, Audio is the user's: the timed end is dropped.
    @Test func audioTurnedByHandDropsTheTimedEnd() async throws {
        let mac = try await Mac()
        mac.preferences.audioRecording = .thisTimeOnly
        mac.read([Self.chrome])
        mac.preferences.audioRecording = .on
        mac.read([])
        mac.pass(60)
        mac.read([])
        #expect(mac.preferences.audioRecording == .on)
    }

    /// "Keep Audio Recording On" turns Audio plainly on; "Don’t Suggest" adds the app to
    /// the list and takes the offer back.
    @Test func theOtherChoices() async throws {
        let mac = try await Mac()
        mac.read([Self.chrome])
        mac.pass(5)
        mac.read([Self.chrome])
        try mac.answer(AudioOffer.keepRecordingOn)
        #expect(mac.preferences.audioRecording == .on)

        let other = try await Mac()
        other.read([Self.chrome])
        other.pass(5)
        other.read([Self.chrome])
        let offer = try other.offer
        try other.answer(AudioOffer.dontSuggest)
        #expect(other.preferences.audioNotSuggestedBundleIDs == ["com.google.Chrome"])
        #expect(other.preferences.audioRecording == .off)
        #expect(other.steps == [.offered, .dontSuggest])
        #expect(other.test.entries.last == "remove \(offer)")
    }

    /// The alert: its words, its buttons with Not Now last, the checkbox for the length, and its
    /// closing by itself when the microphone is let go.
    @Test func theAlertOffersTheSameChoices() async throws {
        let mac = try await Mac()
        mac.read([Self.chrome])
        mac.pass(5)
        mac.read([Self.chrome])
        let content = await mac.audioOffer.notice(for: AudioOffer.App(bundleID: "com.google.Chrome", name: "Google Chrome", icon: NSImage()), identifier: try mac.offer).alert()
        #expect(content.message == "Record audio with \(LocalizedText.appName)?")
        #expect(content.informativeText == "Google Chrome is using the microphone. Recording stops when the microphone is no longer in use.")
        #expect(content.checkbox == "Keep audio recording on afterward")
        #expect(content.buttons.map(\.title) == ["Record", "Don’t Suggest for Google Chrome", "Not Now"])
        #expect(content.buttons.map(\.role) == [.default, .other, .cancel])

        // Not Now changes nothing; the offer stands until the use ends.
        mac.test.answerAlert = { _ in 2 }
        try mac.answer(UNNotificationDefaultActionIdentifier)
        await mac.test.settle()
        #expect(mac.steps == [.offered, .notNow] && mac.preferences.audioRecording == .off)

        // Record with the checkbox: on until turned off.
        mac.test.answerAlert = { alert in
            alert.suppressionButton?.state = .on
            return 0
        }
        try mac.answer(UNNotificationDefaultActionIdentifier)
        await mac.test.settle()
        #expect(mac.preferences.audioRecording == .on && mac.events.last?.step == .keepRecordingOn && mac.events.last?.place == "alert")

        // The microphone let go while the alert is open: it closes, and nothing changes.
        let third = try await Mac()
        third.read([Self.chrome])
        third.pass(5)
        third.read([Self.chrome])
        third.test.whileAlertRuns = { [weak third] _ in third?.read([]) }
        third.test.answerAlert = { _ in 0 }
        try third.answer(UNNotificationDefaultActionIdentifier)
        await third.test.settle()
        #expect(third.test.entries.contains("abort"))
        #expect(third.steps == [.offered, .withdrawn] && third.preferences.audioRecording == .off)
        // Closing the notification is kept.
        let fourth = try await Mac()
        fourth.read([Self.chrome])
        fourth.pass(5)
        fourth.read([Self.chrome])
        try fourth.answer(UNNotificationDismissActionIdentifier)
        #expect(fourth.steps == [.offered, .closed])
    }

    /// Audio turned on another way takes the offer back.
    @Test func audioTurnedOnTakesTheOfferBack() async throws {
        let mac = try await Mac()
        mac.read([Self.chrome])
        mac.pass(5)
        mac.read([Self.chrome])
        let offer = try mac.offer
        mac.preferences.audioRecording = .on
        #expect(mac.steps == [.offered, .withdrawn])
        #expect(mac.test.set[offer] == nil)
    }

    /// An offer is a notification: refused while it stands, it is taken back, and none is made
    /// until they are allowed again.
    @Test func notificationsRefusedTakeTheOfferBack() async throws {
        let mac = try await Mac()
        mac.read([Self.chrome])
        mac.pass(5)
        mac.read([Self.chrome])
        let offer = try mac.offer
        mac.states[.notifications] = .refused
        await mac.permissions.check().value
        #expect(mac.steps == [.offered, .withdrawn] && mac.test.set[offer] == nil)
        mac.read([Self.chrome])
        #expect(mac.steps == [.offered, .withdrawn] && mac.asked.isEmpty)
    }

    /// Each offer has its own identifier, for its app and its use. An answer that comes for an
    /// offer that has ended, from its notification or a click on it, is refused: it neither
    /// turns Audio on for the offer that stands now nor opens that offer's alert.
    @Test func anAnswerToAnEndedOfferIsRefused() async throws {
        let mac = try await Mac()
        mac.read([Self.chrome])
        mac.pass(5)
        mac.read([Self.chrome])
        let chrome = try mac.offer
        // Chrome lets go; Zoom holds a microphone and is offered.
        let zoom = (process: "us.zoom.xos", app: Optional("us.zoom.xos"))
        mac.read([zoom])
        mac.pass(5)
        mac.read([zoom])
        let zoomOffer = try mac.offer
        #expect(zoomOffer != chrome)
        #expect(mac.steps == [.offered, .withdrawn, .offered])

        // The answers to Chrome's ended offer change nothing.
        for action in [AudioOffer.recordThisTimeOnly, AudioOffer.keepRecordingOn, AudioOffer.dontSuggest, UNNotificationDismissActionIdentifier] {
            mac.test.notices.respond(to: chrome, action: action)
        }
        mac.test.answerAlert = { _ in 0 }
        mac.test.notices.respond(to: chrome, action: UNNotificationDefaultActionIdentifier)
        await mac.test.settle()
        #expect(mac.preferences.audioRecording == .off)
        #expect(mac.preferences.audioNotSuggestedBundleIDs.isEmpty)
        #expect(mac.test.alerts.isEmpty)
        #expect(mac.steps == [.offered, .withdrawn, .offered])
        #expect(try mac.offer == zoomOffer)

        // The offer that stands is answered as ever.
        try mac.answer(AudioOffer.recordThisTimeOnly)
        #expect(mac.preferences.audioRecording == .thisTimeOnly)
        #expect(mac.events.last == AudioOffer.Event(step: .recordThisTimeOnly, bundleID: "us.zoom.xos", name: "zoom.us", process: "us.zoom.xos", place: "notification"))
    }

    /// A later use by the same app is another offer, with another identifier.
    @Test func aLaterUseOfTheSameAppIsAnotherOffer() async throws {
        let mac = try await Mac()
        mac.read([Self.chrome])
        mac.pass(5)
        mac.read([Self.chrome])
        let first = try mac.offer
        mac.read([])
        mac.pass(31)
        mac.read([])
        mac.read([Self.chrome])
        mac.pass(5)
        mac.read([Self.chrome])
        let second = try mac.offer
        #expect(first != second)
        mac.test.notices.respond(to: first, action: AudioOffer.keepRecordingOn)
        #expect(mac.preferences.audioRecording == .off)
        mac.test.notices.respond(to: second, action: AudioOffer.keepRecordingOn)
        #expect(mac.preferences.audioRecording == .on)
    }
}
