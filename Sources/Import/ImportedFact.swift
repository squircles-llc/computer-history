import Foundation

/// What one record of an outside source says, as the change it makes to the library.
nonisolated struct ImportedFact: Sendable, Equatable {
    enum Change: Sendable, Equatable {
        /// A state began. Any other state of the kind that the device still has open ends
        /// with it: at this moment when the source reports every change
        /// (`endsOthersExactly`), else at this moment at the latest.
        case begin(kind: String, identifier: String?, value: String, endsOthersExactly: Bool)
        /// A state ended: the one with the identifier, or with `nil` whichever is open. Not
        /// `exactly`: it ended at this moment at the latest, which ends only a state still open.
        case end(kind: String, identifier: String?, exactly: Bool)
        /// Something happened at one moment.
        case event(kind: String, identifier: String?, value: String)
        /// Something that several devices may each report: one row for all reports with
        /// one key. A span when it has a length, else an event.
        case shared(kind: String, key: String, value: String, duration: TimeInterval?)
    }

    var change: Change
    /// When it happened, by the clock of the device that reported it.
    var date: Date
    /// The app it is about, for leaving out apps the user has excluded.
    var app: App = .none

    /// A call with an end after a pause began must wait too. Its complete span
    /// can be stored only once the time of resumption is known.
    func reaches(_ boundary: Date) -> Bool {
        if date >= boundary { return true }
        if case .shared(_, _, _, let duration?) = change { return date.addingTimeInterval(duration) > boundary }
        return false
    }

    enum App: Sendable, Equatable {
        /// It is not about an app.
        case none
        /// It is about an app that the record does not name.
        case unnamed
        case named(String)
    }
}
