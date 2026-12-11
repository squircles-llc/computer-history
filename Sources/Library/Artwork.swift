import CryptoKit
import Foundation

/// The picture of an item that played, as the app that played it gave it.
nonisolated struct Artwork: Sendable, Hashable {
    let data: Data
    /// Its MIME type, such as `image/jpeg`, when the app gave one.
    let type: String?

    /// What names the picture: the hexadecimal SHA-256 of its bytes, so that one picture is
    /// kept once however many spans show it.
    var name: String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
