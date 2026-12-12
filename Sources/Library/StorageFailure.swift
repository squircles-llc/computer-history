import AVFoundation
import Foundation

/// Why the library could not be opened or written, when the error says so in a way the user
/// can act on. Read from the error's own codes, and from the errors under it
/// (`NSUnderlyingErrorKey`), never from its text.
nonisolated enum StorageFailure: Equatable, Sendable {
    /// The disk has no space left.
    case diskFull
    /// The database file is not a database, or is damaged.
    case damaged
    /// The app may not read or write the library's folder.
    case notPermitted

    /// The failure `error` says, or `nil` when it says none of these.
    init?(_ error: any Error) {
        var next: NSError? = error as NSError
        var seen = 0
        while let current = next, seen < 8 {
            if let failure = Self.failure(of: current, original: seen == 0 ? error : nil) {
                self = failure
                return
            }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
            seen += 1
        }
        return nil
    }

    private static func failure(of error: NSError, original: (any Error)?) -> StorageFailure? {
        if let sqlite = original as? SQLiteError {
            // The primary result code is the low byte of an extended one.
            switch sqlite.code & 0xFF {
            case 13: return .diskFull // SQLITE_FULL
            case 11, 26: return .damaged // SQLITE_CORRUPT, SQLITE_NOTADB
            case 3, 23: return .notPermitted // SQLITE_PERM, SQLITE_AUTH
            default: return nil
            }
        }
        switch (error.domain, error.code) {
        case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError): return .diskFull
        case (NSCocoaErrorDomain, NSFileWriteNoPermissionError), (NSCocoaErrorDomain, NSFileReadNoPermissionError): return .notPermitted
        case (NSPOSIXErrorDomain, Int(ENOSPC)), (NSPOSIXErrorDomain, Int(EDQUOT)): return .diskFull
        case (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)): return .notPermitted
        case (AVFoundationErrorDomain, AVError.Code.diskFull.rawValue): return .diskFull
        default: return nil
        }
    }
}
