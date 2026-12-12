import Foundation
import Synchronization

/// The app that sent each notification on this Mac, by the notification's identifier.
///
/// Notification Center shows a notification with its record's identifier, and the system
/// writes every notification it delivers to Biome's stream of notifications
/// (`BiomeStream.notificationUsage`) with the same identifier and the app's bundle
/// identifier. A notification on the screen was delivered moments before, so its record is
/// in one of the newest segments of this Mac's stream: those are read, from where the last
/// reading stopped, whenever an identifier is asked for that is not known yet. Safe to call
/// from any thread.
nonisolated final class NotificationSenders: Sendable {
    /// How many of the newest segments are read: a record written just before the system
    /// started a new segment is in the one before it.
    private static let segmentsRead = 2
    /// How many identifiers are kept, the newest: far more than notifications can be on the
    /// screen, which keeps an alert left there for days.
    private static let keptCount = 10_000

    private struct State {
        var senders: [UUID: (bundleID: String, date: Date)] = [:]
        /// How many entries of each segment were read.
        var readCounts: [String: Int] = [:]
    }

    private let store: BiomeStore
    private let state = Mutex(State())

    init(store: BiomeStore) {
        self.store = store
    }

    /// The bundle identifier of the app that sent the notification `identifier`; `nil` when
    /// no record names it.
    func app(of identifier: UUID) -> String? {
        state.withLock { state in
            if state.senders[identifier] == nil { read(into: &state) }
            return state.senders[identifier].flatMap { $0.bundleID.isEmpty ? nil : $0.bundleID }
        }
    }

    private func read(into state: inout State) {
        guard let folder = store.folders(of: .notificationUsage).first(where: { $0.owner == .thisDevice }) else { return }
        let names = Array(store.segments(in: folder).suffix(Self.segmentsRead))
        state.readCounts = state.readCounts.filter { names.contains($0.key) }
        for name in names {
            let readCount = state.readCounts[name] ?? 0
            guard let header = store.header(of: name, in: folder), let count = try? BiomeSegment.recordCount(header: header), count > readCount,
                  let data = store.contents(of: name, in: folder),
                  let segment = try? BiomeSegment(data, from: readCount, mayGrow: name == names.last)
            else { continue }
            for record in segment.records where record.state == .written && record.isIntact {
                guard let fact = try? BiomeStream.notificationUsage.fact(of: record),
                      case .event(_, let identifier?, _) = fact.change, let uuid = UUID(uuidString: identifier),
                      case .named(let bundleID) = fact.app, !bundleID.isEmpty
                else { continue }
                // An identifier that records give to two apps names neither.
                let known = state.senders[uuid]?.bundleID
                state.senders[uuid] = (known == nil || known == bundleID ? bundleID : "", fact.date)
            }
            state.readCounts[name] = segment.readCount
        }
        if state.senders.count > Self.keptCount {
            let newest = state.senders.sorted { $0.value.date > $1.value.date }.prefix(Self.keptCount)
            state.senders = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
    }
}
