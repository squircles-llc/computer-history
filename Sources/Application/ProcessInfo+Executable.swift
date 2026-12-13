import Foundation

extension ProcessInfo {
    /// The PID version changes both when a process number is reused and when a
    /// process replaces its executable. Never use the process number alone.
    nonisolated static func executionVersion(of pid: pid_t) -> Int32? {
        // XNU's PROC_PIDUNIQIDENTIFIERINFO. In the 56-byte proc_uniqidentifierinfo,
        // p_idversion follows a 16-byte UUID and two 8-byte process identifiers.
        let uniqueIdentifierInfo: Int32 = 17
        return withUnsafeTemporaryAllocation(byteCount: 56, alignment: 8) { bytes in
            guard proc_pidinfo(pid, uniqueIdentifierInfo, 0, bytes.baseAddress, Int32(bytes.count)) == bytes.count else { return nil }
            let version = bytes.load(fromByteOffset: 32, as: Int32.self)
            return version == 0 ? nil : version
        }
    }

    /// The path of a running process's executable; `nil` when the process has ended or access is denied.
    nonisolated static func executablePath(of pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = Int(proc_pidpath(pid, &path, UInt32(path.count)))
        guard length > 0 else { return nil }
        return String(decoding: path[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
