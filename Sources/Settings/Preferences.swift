import Foundation

extension Notification.Name {
    static let preferencesDidChange = Notification.Name("Preferences.didChange")
}

/// How long recordings are kept before they are deleted.
enum RetentionPeriod: String, CaseIterable {
    case oneWeek, oneMonth, threeMonths, sixMonths, oneYear, forever

    /// The period as Settings names it: a length of time written by the system's formatter
    /// in the user's language, such as "3 months".
    var title: String {
        var length = DateComponents()
        switch self {
        case .oneWeek: length.weekOfMonth = 1
        case .oneMonth: length.month = 1
        case .threeMonths: length.month = 3
        case .sixMonths: length.month = 6
        case .oneYear: length.year = 1
        case .forever: return String(localized: "Forever", comment: "In Settings, Storage: the retention period that keeps recordings forever.")
        }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.weekOfMonth, .month, .year]
        return formatter.string(from: length) ?? ""
    }

    /// The date before which recordings should be deleted, or `nil` to keep everything.
    func cutoff(from date: Date = Date(), calendar: Calendar = .current) -> Date? {
        let cutoff: Date? = switch self {
        case .oneWeek: calendar.date(byAdding: .day, value: -7, to: date)
        case .oneMonth: calendar.date(byAdding: .month, value: -1, to: date)
        case .threeMonths: calendar.date(byAdding: .month, value: -3, to: date)
        case .sixMonths: calendar.date(byAdding: .month, value: -6, to: date)
        case .oneYear: calendar.date(byAdding: .year, value: -1, to: date)
        case .forever: nil
        }
        return cutoff.map { calendar.startOfDay(for: $0) }
    }
}

/// When sound is recorded, while recording is on: the Audio switch.
enum AudioRecording: String, CaseIterable {
    case off
    /// On until the user turns it off.
    case on
    /// On until no app holds a microphone, then off again (`AudioOffer`), and never past a
    /// quit: it is not stored.
    case thisTimeOnly

    /// Whether sound is recorded while recording is on.
    var isOn: Bool { self != .off }
}

/// The user's settings, stored in the user defaults. Posts `preferencesDidChange` on every change.
final class Preferences {
    private let defaults: UserDefaults
    /// Agent replies on background queues must see each change before a
    /// notification can start work on capture or playback.
    let agentExclusions = AgentExclusions()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // A setting stored under a former name keeps its value under the present one. A value
        // is under a former name only if a build that knew no other wrote it, so it is the
        // user's latest choice.
        // Audio was a yes or no before it could be on for one use of the microphone.
        for former in Key.formerAudioNames {
            guard let value = defaults.object(forKey: former) as? Bool else { continue }
            defaults.set((value ? AudioRecording.on : .off).rawValue, forKey: Key.audioRecording)
            defaults.removeObject(forKey: former)
        }
        for (former, present) in Key.formerNames {
            guard let value = defaults.object(forKey: former) else { continue }
            defaults.set(value, forKey: present)
            defaults.removeObject(forKey: former)
        }
        // A setting of a feature the app no longer has is forgotten.
        Key.retired.forEach(defaults.removeObject(forKey:))
        GlobalShortcut.migrate(from: defaults)
        var registered: [String: Any] = [
            Key.isRecordingEnabled: true,
            Key.captureInterval: 2.0,
            Key.retentionPeriod: RetentionPeriod.forever.rawValue,
            Key.opensWithScrollGesture: true,
            Key.remindsWhenPaused: true,
            Key.suggestsAudioRecording: true,
        ]
        // Every source is recorded until the user turns it off.
        for source in RecordingSwitch.allCases { registered[Key.records(source)] = true }
        defaults.register(defaults: registered)
        agentExclusions.set(excludedBundleIDs)
    }

    private enum Key {
        static let isRecordingEnabled = "isRecordingEnabled"
        static let audioRecording = "audioRecording"
        static let captureInterval = "captureInterval"
        static let excludedBundleIDs = "excludedBundleIDs"
        static let retentionPeriod = "retentionPeriod"
        static let confirmedRetentionCutoff = "confirmedRetentionCutoff"
        static let showsInDock = "showsInDock"
        static let opensWithScrollGesture = "opensWithScrollGesture"
        static let searchPanelOrigin = "searchPanelOrigin"
        static let timelineZoom = "timelineZoom"
        // Keep the stored key so the command retains its setting across the rename.
        static let isCinemaModeEnabled = "isTheaterModeEnabled"
        /// Whether a source is recorded: `recordsScreen`, `recordsTypedText` and so on.
        static func records(_ source: RecordingSwitch) -> String {
            "records" + source.rawValue.prefix(1).uppercased() + source.rawValue.dropFirst()
        }
        static let remindsWhenPaused = "remindsWhenPaused"
        static let openMomentInfoGroups = "openMomentInfoGroups"
        static let allowsAgents = "allowsAgents"
        static let stoppedModels = "stoppedModels"
        static let suggestsAudioRecording = "suggestsAudioRecording"
        static let audioNotSuggestedBundleIDs = "audioNotSuggestedBundleIDs"
        static let opensAtLoginMac = "opensAtLoginMac"
        /// Each setting that was stored under another name, with that name.
        static let formerNames = [
            ("isCaptureEnabled", isRecordingEnabled),
        ]
        /// The names Audio was stored under as a yes or no.
        static let formerAudioNames = ["isAudioCaptureEnabled", "isAudioRecordingEnabled"]
        /// Settings of features the app no longer has.
        static let retired = ["leavesOutPrivateWindows"]
    }

    /// Whether the app records what happens on this Mac: the screen, sound, and the
    /// activity log. While it is off, recording is paused. On at first.
    var isRecordingEnabled: Bool {
        get { defaults.bool(forKey: Key.isRecordingEnabled) }
        set { set(newValue, for: Key.isRecordingEnabled) }
    }

    /// Whether what the Mac plays and what its microphones hear is recorded, while recording
    /// is on, and until when. Off until the user turns it on.
    /// Audio on for one use of the microphone lasts only while the app runs: it is kept here,
    /// and the stored value stays off, so quitting ends it and a launch never records under it.
    var audioRecording: AudioRecording {
        get {
            if isAudioOnThisTimeOnly { return .thisTimeOnly }
            // A build before this one stored this time only; a launch ends it.
            return defaults.string(forKey: Key.audioRecording).flatMap(AudioRecording.init).map { $0 == .on ? .on : .off } ?? .off
        }
        set {
            isAudioOnThisTimeOnly = newValue == .thisTimeOnly
            set((newValue == .on ? AudioRecording.on : .off).rawValue, for: Key.audioRecording)
        }
    }

    private var isAudioOnThisTimeOnly = false

    /// Whether a notification offers to record audio when an app uses a microphone while
    /// Audio is off (`AudioOffer`). On at first.
    var suggestsAudioRecording: Bool {
        get { defaults.bool(forKey: Key.suggestsAudioRecording) }
        set { set(newValue, for: Key.suggestsAudioRecording) }
    }

    /// The apps, by bundle identifier, the user answered "Don’t Suggest" for: no offer to
    /// record audio is made when they use a microphone.
    var audioNotSuggestedBundleIDs: Set<String> {
        get { Set(defaults.stringArray(forKey: Key.audioNotSuggestedBundleIDs) ?? []) }
        set { set(newValue.sorted(), for: Key.audioNotSuggestedBundleIDs) }
    }

    /// Seconds between frames while the screen keeps changing.
    var captureInterval: TimeInterval {
        get { max(defaults.double(forKey: Key.captureInterval), 0.5) }
        set { set(newValue, for: Key.captureInterval) }
    }

    var excludedBundleIDs: Set<String> {
        get { Set(defaults.stringArray(forKey: Key.excludedBundleIDs) ?? []) }
        set {
            agentExclusions.set(newValue)
            set(newValue.sorted(), for: Key.excludedBundleIDs)
        }
    }

    var retentionPeriod: RetentionPeriod {
        get { defaults.string(forKey: Key.retentionPeriod).flatMap(RetentionPeriod.init) ?? .forever }
        set { setRetention(newValue, cutoff: newValue.cutoff()) }
    }

    var retentionDidChange: ((Date?) -> Void)?

    /// The first pass uses the day shown in the confirmation, even across midnight, and even
    /// when the app ends before it: the day is kept until a pass has used it.
    func setRetention(_ period: RetentionPeriod, cutoff: Date?) {
        guard period != retentionPeriod else { return }
        set(period.rawValue, for: Key.retentionPeriod)
        if let cutoff { defaults.set(cutoff, forKey: Key.confirmedRetentionCutoff) } else { defaults.removeObject(forKey: Key.confirmedRetentionCutoff) }
        retentionDidChange?(cutoff)
    }

    /// The date before which recordings are deleted: the period's, or the day that the user
    /// confirmed while no pass has used it, which is not later.
    func retentionCutoff(now: Date = Date()) -> Date? {
        guard let cutoff = retentionPeriod.cutoff(from: now) else { return nil }
        guard let confirmed = defaults.object(forKey: Key.confirmedRetentionCutoff) as? Date else { return cutoff }
        return min(confirmed, cutoff)
    }

    /// A pass deleted what was recorded before `cutoff`: the day that the user confirmed is
    /// no longer needed when the pass reached it.
    func retentionCutoffWasApplied(_ cutoff: Date) {
        guard let confirmed = defaults.object(forKey: Key.confirmedRetentionCutoff) as? Date, cutoff >= confirmed else { return }
        defaults.removeObject(forKey: Key.confirmedRetentionCutoff)
    }

    var showsInDock: Bool {
        get { defaults.bool(forKey: Key.showsInDock) }
        set { set(newValue, for: Key.showsInDock) }
    }

    /// Whether holding Control and Option while scrolling opens the timeline.
    var opensWithScrollGesture: Bool {
        get { defaults.bool(forKey: Key.opensWithScrollGesture) }
        set { set(newValue, for: Key.opensWithScrollGesture) }
    }

    /// Whether a source is recorded while recording is on. Each is on until the user turns
    /// it off.
    func records(_ source: RecordingSwitch) -> Bool {
        defaults.bool(forKey: Key.records(source))
    }

    func setRecords(_ source: RecordingSwitch, _ isOn: Bool) {
        set(isOn, for: Key.records(source))
    }

    /// The sources the user turned off.
    var turnedOffSources: Set<RecordingSwitch> {
        Set(RecordingSwitch.allCases.filter { !records($0) })
    }

    /// Whether agents on this Mac may read the library through the agent server. Off until
    /// the user turns it on.
    var allowsAgents: Bool {
        get { defaults.bool(forKey: Key.allowsAgents) }
        set { set(newValue, for: Key.allowsAgents) }
    }

    /// Whether a notification says that recording has stayed paused for a while.
    var remindsWhenPaused: Bool {
        get { defaults.bool(forKey: Key.remindsWhenPaused) }
        set { set(newValue, for: Key.remindsWhenPaused) }
    }

    /// The hardware identifier of the Mac on which the app last opened at login, or `nil`
    /// when it did not. Saved without notifying observers: the switch shows the system's
    /// own state.
    var opensAtLoginMac: String? {
        get { defaults.string(forKey: Key.opensAtLoginMac) }
        set { defaults.set(newValue, forKey: Key.opensAtLoginMac) }
    }

    // View state, saved without notifying observers.

    var searchPanelOrigin: CGPoint? {
        get { defaults.string(forKey: Key.searchPanelOrigin).map(NSPointFromString) }
        set { defaults.set(newValue.map(NSStringFromPoint), forKey: Key.searchPanelOrigin) }
    }

    var timelineZoom: Double? {
        get { defaults.object(forKey: Key.timelineZoom) as? Double }
        set { defaults.set(newValue, forKey: Key.timelineZoom) }
    }

    var isCinemaModeEnabled: Bool {
        get { defaults.bool(forKey: Key.isCinemaModeEnabled) }
        set { defaults.set(newValue, forKey: Key.isCinemaModeEnabled) }
    }

    /// The groups of the moment's info the user left open, by name, so that the next moment
    /// shows them open too.
    var openMomentInfoGroups: Set<String> {
        get { Set(defaults.stringArray(forKey: Key.openMomentInfoGroups) ?? []) }
        set { defaults.set(newValue.sorted(), forKey: Key.openMomentInfoGroups) }
    }

    /// The models, by identifier, whose download the user stopped or that the user deleted.
    /// They are not downloaded again until the user asks.
    var stoppedModels: Set<String> {
        get { Set(defaults.stringArray(forKey: Key.stoppedModels) ?? []) }
        set { defaults.set(newValue.sorted(), forKey: Key.stoppedModels) }
    }

    /// Says that a global shortcut changed: KeyboardShortcuts stores the shortcuts, and what
    /// shows them reads them again on this notice like on any other change of a setting.
    func shortcutsDidChange() {
        NotificationCenter.default.post(name: .preferencesDidChange, object: self)
    }

    #if DEBUG
    /// Sets what the stage starts with, in its own store, which is empty at each launch:
    /// recording off, and off the sources that would keep what is typed, copied or asked by
    /// agents, so that the stage records nothing until a scene turns a switch. A scene, the
    /// menu and Settings then turn the switches as they do for the user.
    func prepareForStage() {
        defaults.set(false, forKey: Key.isRecordingEnabled)
        defaults.set(AudioRecording.off.rawValue, forKey: Key.audioRecording)
        defaults.set(false, forKey: Key.records(.typedText))
        defaults.set(false, forKey: Key.records(.clipboard))
        defaults.set(false, forKey: Key.allowsAgents)
    }
    #endif

    private func set(_ value: Any, for key: String) {
        defaults.set(value, forKey: key)
        NotificationCenter.default.post(name: .preferencesDidChange, object: self)
    }
}

nonisolated extension Set where Element == String {
    /// Preferences retain the spelling from the bundle, but macOS can report
    /// another spelling of the same identifier.
    var appIdentifiers: Set<String> { Set(map { $0.lowercased() }) }
}
