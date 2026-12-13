import Foundation
import SQLite3

/// The files of the Biome store, as the app reads them: read-only, and never locked. The
/// app runs with `real`; a test gives a folder of its own or none.
nonisolated struct BiomeStore: Sendable {
    /// A device as the store's sync database lists it.
    struct Peer: Sendable, Equatable {
        /// The identifier that names the device's folders in the store. The device makes it
        /// for itself, and makes a new one at some updates and restores.
        let identifier: String
        let isThisDevice: Bool
        /// The identifier the system's messaging gives the device, which stays when the
        /// sync's identifier changes; `nil` when the database gives none.
        let messagingIdentifier: String?
        /// The system's name for what it is, such as `iPhone`; `nil` when it gives none.
        let platform: String?
        let systemBuild: String?
        let lastSyncDate: Date?
    }

    /// Whose records a folder of a stream holds. The system's sync names each device by an
    /// identifier that the device makes for itself and that travels with its records, so a
    /// device has the same identifier in the store of every device signed in to the account.
    enum Owner: Sendable, Hashable {
        case thisDevice
        case other(syncIdentifier: String)
    }

    struct Folder: Sendable {
        let owner: Owner
        let url: URL

        /// The folder's place in its stream, which names where its records came from.
        var name: String {
            switch owner {
            case .thisDevice: "local"
            case .other(let identifier): "remote/\(identifier)"
            }
        }
    }

    /// The store's folder, `~/Library/Biome`; `nil` for no store.
    var directory: URL?

    static var real: BiomeStore {
        BiomeStore(directory: FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Biome"))
    }

    private var streams: URL? { directory?.appending(path: "streams/restricted") }

    /// Whether the system lets the app read the store. It is one of the folders that only
    /// an app with Full Disk Access reads, and the system has no other way to ask whether
    /// the app has it: the store is listed, and the system refuses or not.
    var access: PermissionState {
        guard let streams else { return .notDecided }
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: streams.path(percentEncoded: false))
            return .allowed
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            return .refused
        } catch {
            // No store on this Mac: nothing says whether the app could read one.
            return .notDecided
        }
    }

    /// The folders of a stream: this Mac's, and one for each other device.
    func folders(of stream: BiomeStream) -> [Folder] {
        guard let root = streams?.appending(path: stream.rawValue) else { return [] }
        var folders = [Folder(owner: .thisDevice, url: root.appending(path: "local"))]
        let remote = root.appending(path: "remote")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: remote.path(percentEncoded: false))) ?? []
        for name in names.sorted() where !name.hasPrefix(".") {
            folders.append(Folder(owner: .other(syncIdentifier: name), url: remote.appending(path: name)))
        }
        return folders
    }

    /// The names of a folder's segment files, oldest first. A segment is named by the time
    /// it was begun, in digits; the folder's other entries are not segments.
    func segments(in folder: Folder) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.url.path(percentEncoded: false))) ?? []
        return names
            .filter { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
            .sorted { ($0.count, $0) < ($1.count, $1) }
    }

    /// The first bytes of a segment, which say how many records it holds; `nil` when the
    /// file cannot be read.
    func header(of segment: String, in folder: Folder) -> Data? {
        guard let file = try? FileHandle(forReadingFrom: folder.url.appending(path: segment)) else { return nil }
        defer { try? file.close() }
        return try? file.read(upToCount: BiomeSegment.headerSize)
    }

    func contents(of segment: String, in folder: Folder) -> Data? {
        try? Data(contentsOf: folder.url.appending(path: segment), options: .mappedIfSafe)
    }

    /// The devices in the sync database (`sync/sync.db`, table `DevicePeer`); empty when it
    /// cannot be read. The database is opened as a file that does not change, which takes
    /// no lock on it and writes nothing beside it.
    func peers() -> [Peer] {
        // A store with no sync database still has local streams. SQLite logs an
        // open failure even when the caller handles the missing file.
        guard let url = directory?.appending(path: "sync/sync.db"), FileManager.default.fileExists(atPath: url.path(percentEncoded: false)),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
        components.queryItems = [URLQueryItem(name: "mode", value: "ro"), URLQueryItem(name: "immutable", value: "1")]
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard let address = components.string, sqlite3_open_v2(address, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return [] }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, "SELECT device_identifier, me, platform, model, ids_device_identifier, last_sync_date FROM DevicePeer", -1, &statement, nil) == SQLITE_OK else { return [] }
        // The numbers of the platforms, in the system's own names.
        let platforms = [1: "iPad", 2: "iPhone", 3: "MacDesktop", 4: "MacPortable", 5: "TV", 6: "Watch", 7: "HomePod", 8: "Vision", 9: "HomeAccessory"]
        var peers: [Peer] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let identifier = sqlite3_column_text(statement, 0).map({ String(cString: $0) }), !identifier.isEmpty else { continue }
            // The column named for the model holds the build of the device's system.
            func text(_ column: Int32) -> String? {
                sqlite3_column_text(statement, column).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
            }
            peers.append(Peer(
                identifier: identifier, isThisDevice: sqlite3_column_int64(statement, 1) != 0, messagingIdentifier: text(4),
                platform: platforms[Int(sqlite3_column_int64(statement, 2))], systemBuild: text(3),
                // Seconds since 1970.
                lastSyncDate: sqlite3_column_type(statement, 5) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 5))
            ))
        }
        return peers
    }
}
