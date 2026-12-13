import Foundation

extension ProcessInfo {
    /// The path of a running process's executable; `nil` when the process has ended or access is denied.
    nonisolated static func executablePath(of pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = Int(proc_pidpath(pid, &path, UInt32(path.count)))
        guard length > 0 else { return nil }
        return String(decoding: path[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
