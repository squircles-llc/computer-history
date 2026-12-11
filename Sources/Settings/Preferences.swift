import Foundation

extension Notification.Name {
    static let preferencesDidChange = Notification.Name("Preferences.didChange")
}

/// How long recordings are kept before they are deleted.
enum RetentionPeriod: String, CaseIterable {
    case oneWeek, oneMonth, threeMonths, sixMonths, oneYear, forever

    var title: String {
        switch self {
        case .oneWeek: "1 week"
        case .oneMonth: "1 month"
        case .threeMonths: "3 months"
        case .sixMonths: "6 months"
        case .oneYear: "1 year"
        case .forever: "Forever"
        }
    }

    /// The date before which recordings should be deleted, or `nil` to keep everything.
    func cutoff(from date: Date = Date()) -> Date? {
        let calendar = Calendar.current
        return switch self {
        case .oneWeek: calendar.date(byAdding: .day, value: -7, to: date)
        case .oneMonth: calendar.date(byAdding: .month, value: -1, to: date)
        case .threeMonths: calendar.date(byAdding: .month, value: -3, to: date)
        case .sixMonths: calendar.date(byAdding: .month, value: -6, to: date)
        case .oneYear: calendar.date(byAdding: .year, value: -1, to: date)
        case .forever: nil
        }
    }
}

/// The user's settings, stored in the user defaults. Posts `preferencesDidChange` on every change.
final class Preferences {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // A setting stored under a former name keeps its value under the present one. A value
        // is under a former name only if a build that knew no other wrote it, so it is the
        // user's latest choice.
        for (former, present) in Key.formerNames {
            guard let value = defaults.object(forKey: former) else { continue }
            defaults.set(value, forKey: present)
            defaults.removeObject(forKey: former)
        }
        defaults.register(defaults: [
            Key.isRecordingEnabled: true,
            Key.captureInterval: 2.0,
            Key.retentionPeriod: RetentionPeriod.forever.rawValue,
            Key.opensWithScrollGesture: true,
            Key.recordsTypedText: true,
            Key.recordsClipboard: true,
            Key.remindsWhenPaused: true,
            Key.timelineShortcut: Shortcut.defaultTimeline.storedValue,
            Key.markerShortcut: Shortcut.defaultMarker.storedValue,
        ])
    }

    private enum Key {
        static let isRecordingEnabled = "isRecordingEnabled"
        static let isAudioRecordingEnabled = "isAudioRecordingEnabled"
        static let captureInterval = "captureInterval"
        static let excludedBundleIDs = "excludedBundleIDs"
        static let retentionPeriod = "retentionPeriod"
        static let showsInDock = "showsInDock"
        static let opensWithScrollGesture = "opensWithScrollGesture"
        static let timelineShortcut = "timelineShortcut"
        static let markerShortcut = "markerShortcut"
        static let searchPanelOrigin = "searchPanelOrigin"
        static let timelineZoom = "timelineZoom"
        static let recordsTypedText = "recordsTypedText"
        static let recordsClipboard = "recordsClipboard"
        static let remindsWhenPaused = "remindsWhenPaused"
        static let openMomentInfoGroups = "openMomentInfoGroups"
        static let allowsAgents = "allowsAgents"
        static let stoppedModels = "stoppedModels"
        /// Each setting that was stored under another name, with that name.
        static let formerNames = [
            ("isCaptureEnabled", isRecordingEnabled), ("isAudioCaptureEnabled", isAudioRecordingEnabled), ("starShortcut", markerShortcut),
        ]
    }

    /// Whether the app records what happens on this Mac: the screen, sound, and the
    /// activity log. While it is off, recording is paused. On at first.
    var isRecordingEnabled: Bool {
        get { defaults.bool(forKey: Key.isRecordingEnabled) }
        set { set(newValue, for: Key.isRecordingEnabled) }
    }

    /// Whether what the Mac plays and what its microphones hear is recorded, while recording
    /// is on. Off until the user turns it on.
    var isAudioRecordingEnabled: Bool {
        get { defaults.bool(forKey: Key.isAudioRecordingEnabled) }
        set { set(newValue, for: Key.isAudioRecordingEnabled) }
    }

    /// Seconds between frames while the screen keeps changing.
    var captureInterval: TimeInterval {
        get { max(defaults.double(forKey: Key.captureInterval), 0.5) }
        set { set(newValue, for: Key.captureInterval) }
    }

    var excludedBundleIDs: Set<String> {
        get { Set(defaults.stringArray(forKey: Key.excludedBundleIDs) ?? []) }
        set { set(newValue.sorted(), for: Key.excludedBundleIDs) }
    }

    var retentionPeriod: RetentionPeriod {
        get { defaults.string(forKey: Key.retentionPeriod).flatMap(RetentionPeriod.init) ?? .forever }
        set { set(newValue.rawValue, for: Key.retentionPeriod) }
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

    /// Whether what the user types is kept in the activity log.
    var recordsTypedText: Bool {
        get { defaults.bool(forKey: Key.recordsTypedText) }
        set { set(newValue, for: Key.recordsTypedText) }
    }

    /// Whether what the user copies is kept in the activity log.
    var recordsClipboard: Bool {
        get { defaults.bool(forKey: Key.recordsClipboard) }
        set { set(newValue, for: Key.recordsClipboard) }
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

    var timelineShortcut: Shortcut? {
        get { Shortcut(storedValue: defaults.string(forKey: Key.timelineShortcut)) }
        set { set(newValue?.storedValue ?? "", for: Key.timelineShortcut) }
    }

    var markerShortcut: Shortcut? {
        get { Shortcut(storedValue: defaults.string(forKey: Key.markerShortcut)) }
        set { set(newValue?.storedValue ?? "", for: Key.markerShortcut) }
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

    private func set(_ value: Any, for key: String) {
        defaults.set(value, forKey: key)
        NotificationCenter.default.post(name: .preferencesDidChange, object: self)
    }
}
