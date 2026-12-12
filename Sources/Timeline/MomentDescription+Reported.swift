import Foundation

/// What macOS reported of the user's devices at a moment, as the moment's info shows it:
/// under one line that says macOS reported it, so that nothing reported reads as recorded by
/// the app, each device with what it reported.
extension MomentDescription {
    /// What one device reported at a moment.
    struct DeviceReport: Equatable {
        /// One thing reported, and when.
        struct Item: Equatable {
            let text: String
            let time: String
        }

        let device: String
        let items: [Item]
    }

    /// The line over what macOS reported.
    static var reportedSource: String {
        String(localized: "Reported by macOS", comment: "Over the rows of a moment's Your Devices: what they say was not recorded by the app, but reported by macOS.")
    }

    /// For each device in the order it first reported, the states that held at the moment,
    /// then what happened within the reach, in order.
    /// - Parameter appName: The name of an app by its bundle identifier.
    static func reported(
        in moment: MomentRecord, time: (Date) -> String, since: (SpanRecord) -> String, appName: (String) -> String
    ) -> [DeviceReport] {
        // By the device's identity, not its name: two devices may have the same name.
        var states: [(deviceID: Int64, item: DeviceReport.Item)] = []
        // A call is a span and a message an event; both happened at a time, and go in its order.
        var happenings: [(date: Date, deviceID: Int64, item: DeviceReport.Item)] = []
        for span in moment.spans where span.isImported {
            guard let text = text(ofSpan: span, appName: appName) else { continue }
            if span.kind == SpanRecord.interactionKind {
                happenings.append((span.startDate, span.deviceID, .init(text: text, time: time(span.startDate))))
            } else {
                states.append((span.deviceID, .init(text: text, time: since(span))))
            }
        }
        for event in moment.events where event.isImported {
            guard let text = text(ofEvent: event, appName: appName) else { continue }
            happenings.append((event.date, event.deviceID, .init(text: text, time: time(event.date))))
        }
        // Sorting keeps the order of things at the same time.
        let items = states + happenings.enumerated().sorted { ($0.element.date, $0.offset) < ($1.element.date, $1.offset) }.map { ($0.element.deviceID, $0.element.item) }
        return unique(items.map(\.deviceID)).map { id in
            DeviceReport(device: deviceName(moment.devices[id]), items: items.filter { $0.deviceID == id }.map(\.item))
        }
    }

    /// The device as the user knows it: the name they gave it, this Mac, or what the system
    /// says it is.
    static func deviceName(_ device: DeviceRecord?) -> String {
        guard let device else { return unknownDevice }
        if let label = device.label { return label }
        // The Mac the app records on is the one with a hardware identifier.
        if device.identifier != nil { return String(localized: "This Mac", comment: "The Mac the app records on, where a device is named.") }
        return platformName(device.platform)
    }

    /// The kind of device, in the words Apple uses for it. Product names are Apple's and stay
    /// as they are in every language.
    static func platformName(_ platform: String?) -> String {
        switch platform {
        case "iPhone": "iPhone"
        case "iPad": "iPad"
        case "MacDesktop", "MacPortable": "Mac"
        case "TV": "Apple TV"
        case "Watch": "Apple Watch"
        case "HomePod": "HomePod"
        case "Vision": "Apple Vision Pro"
        case "HomeAccessory": String(localized: "Home Accessory", comment: "A kind of device: an accessory of the Home app, such as a light or a lock.")
        default: unknownDevice
        }
    }

    private static var unknownDevice: String {
        String(localized: "Unknown Device", comment: "A device whose kind and name are not known.")
    }

    static func decode<T: Decodable>(_ type: T.Type, _ value: String) -> T? {
        try? JSONDecoder().decode(type, from: Data(value.utf8))
    }

    private static func text(ofSpan span: SpanRecord, appName: (String) -> String) -> String? {
        switch span.kind {
        case SpanRecord.appFocusKind:
            guard let value = decode(AppFocusValue.self, span.value) else { return nil }
            return value.focusType == "SystemUI"
                ? String(localized: "\(appName(value.bundleID)), a system screen, in front", comment: "A row of a moment's Your Devices: a screen of the system, by the name of its app, was in front on a device.")
                : String(localized: "\(appName(value.bundleID)) in front", comment: "A row of a moment's Your Devices: the app in front on a device, by its name.")
        case SpanRecord.nowPlayingKind:
            return decode(NowPlayingValue.self, span.value).map { $0.summary(appName: appName) }
        case SpanRecord.focusKind:
            guard let value = decode(FocusValue.self, span.value) else { return nil }
            // The system gives the kind of a Focus and not its name.
            return switch value.semanticType {
            case "Default": String(localized: "Do Not Disturb on", comment: "A row of a moment's Your Devices: the Focus Do Not Disturb was on, by its name in Control Center.")
            case "Custom": String(localized: "A Focus on", comment: "A row of a moment's Your Devices: a Focus the user made was on; macOS does not give its name.")
            case "PersonalTime": String(localized: "Personal Focus on", comment: "A row of a moment's Your Devices: the Focus Personal was on, by its name in Control Center.")
            case "Sleep": String(localized: "Sleep Focus on", comment: "A row of a moment's Your Devices: the Focus Sleep was on, by its name in Control Center.")
            case "Work": String(localized: "Work Focus on", comment: "A row of a moment's Your Devices: the Focus Work was on, by its name in Control Center.")
            case "Driving": String(localized: "Driving Focus on", comment: "A row of a moment's Your Devices: the Focus Driving was on, by its name in Control Center.")
            case "Exercise": String(localized: "Fitness Focus on", comment: "A row of a moment's Your Devices: the Focus Fitness was on, by its name in Control Center.")
            default: String(localized: "\(value.semanticType) Focus on", comment: "A row of a moment's Your Devices: a Focus was on, by the kind macOS gave in English, which is not translated.")
            }
        case SpanRecord.interactionKind:
            return decode(InteractionValue.self, span.value).map { $0.summary(appName: appName) }
        default:
            return nil
        }
    }

    private static func text(ofEvent event: EventRecord, appName: (String) -> String) -> String? {
        switch event.kind {
        case EventRecord.notificationKind: decode(NotificationValue.self, event.value).map {
            String(localized: "Notification from \(appName($0.bundleID))", comment: "A row of a moment's Your Devices: a notification arrived from an app, by its name.")
        }
        case SpanRecord.interactionKind: decode(InteractionValue.self, event.value).map { $0.summary(appName: appName) }
        default: nil
        }
    }

    /// What a source of reported activity is, for a stretch in which it could not be read.
    static func reportedSourceName(_ identifier: String) -> String? {
        switch identifier {
        case RecordingSwitch.reportedActivity.logIdentifier: String(localized: "Other Devices", comment: "The name of the Other Devices pane of Settings, which holds the settings of the activity macOS reports from the user’s other devices, in its sidebar and its window’s title.")
        case BiomeStream.appInFocus.source: String(localized: "Apps on Other Devices", comment: "A kind of activity macOS reports that could not be read for a stretch: the apps used on the user's other devices.")
        case BiomeStream.nowPlaying.source: String(localized: "Now Playing", comment: "What was playing on the Mac, by the name macOS gives it in Control Center: a kind of activity that could not be recorded or read for a stretch, and the name of the pane of Settings that holds its switch.")
        case BiomeStream.focusMode.source: String(localized: "Focus", comment: "A kind of activity macOS reports that could not be read for a stretch: the Focus that was on, by the name macOS gives it.")
        case BiomeStream.notificationUsage.source: String(localized: "Notifications", comment: "A kind of activity macOS reports that could not be read for a stretch: notifications.")
        case BiomeStream.messageHistory.source: String(localized: "Messages", comment: "A kind of activity macOS reports that could not be read for a stretch: messages sent and received.")
        case BiomeStream.callHistory.source: String(localized: "Calls", comment: "A kind of activity macOS reports that could not be read for a stretch: calls made and received.")
        case BiomeStream.audioHistory.source: String(localized: "Media Requests", comment: "A kind of activity macOS reports that could not be read for a stretch: requests to play media, such as to Siri.")
        case BiomeStream.interactionHistory.source: String(localized: "Other Activity", comment: "A kind of activity macOS reports that could not be read for a stretch: everything else.")
        default: nil
        }
    }
}
