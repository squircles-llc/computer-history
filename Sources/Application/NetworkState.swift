import Foundation
import Network

/// What the network the Mac is on allows.
nonisolated enum NetworkState: Sendable, Equatable {
    /// No connection.
    case none
    /// The user turned on Low Data Mode for the network.
    case constrained
    /// A cellular connection or a personal hotspot.
    case expensive
    /// A connection without either limit.
    case unlimited

    init(_ path: NWPath) {
        self = path.status != .satisfied ? .none : path.isConstrained ? .constrained : path.isExpensive ? .expensive : .unlimited
    }

    /// The state of this Mac's network now and at every change, until the stream is dropped.
    static func monitored() -> AsyncStream<NetworkState> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { continuation.yield(NetworkState($0)) }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "NetworkState", qos: .utility))
        }
    }
}
