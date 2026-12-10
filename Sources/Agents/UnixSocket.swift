import Darwin
import Foundation

/// A Unix domain socket named by a file.
///
/// The address of such a socket holds at most 103 bytes of path, so the file's path must be
/// short (`AgentServer.socketPath`).
nonisolated enum UnixSocket {
    struct Failure: LocalizedError {
        let operation: String
        let code: Int32

        var errorDescription: String? { "\(operation) failed: \(String(cString: strerror(code)))" }
    }

    /// A listening socket at `path`, readable and writable by this user alone. A file left
    /// there by an earlier run is replaced.
    static func listen(at path: String) throws -> Int32 {
        let socket = try make()
        do {
            unlink(path)
            try withAddress(path) { address, length in
                try check("bind") { bind(socket, address, length) }
            }
            try check("chmod") { chmod(path, 0o600) }
            try check("listen") { Darwin.listen(socket, SOMAXCONN) }
            return socket
        } catch {
            close(socket)
            throw error
        }
    }

    /// A socket connected to `path`.
    static func connect(to path: String) throws -> Int32 {
        let socket = try make()
        do {
            try withAddress(path) { address, length in
                try check("connect") { Darwin.connect(socket, address, length) }
            }
            return socket
        } catch {
            close(socket)
            throw error
        }
    }

    /// Writes all of `data`, however many writes it takes. Returns `false` once the other
    /// end is gone.
    @discardableResult
    static func write(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }

    private static func make() throws -> Int32 {
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { throw Failure(operation: "socket", code: errno) }
        _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
        // A write to a socket whose other end is gone fails with EPIPE instead of ending the process.
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return socket
    }

    private static func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> Void) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { throw Failure(operation: "address", code: ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { path in
            path.copyBytes(from: bytes)
            path[bytes.count] = 0
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + bytes.count + 1)
        address.sun_len = UInt8(length)
        try withUnsafePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, length) }
        }
    }

    private static func check(_ operation: String, _ call: () -> Int32) throws {
        guard call() == 0 else { throw Failure(operation: operation, code: errno) }
    }
}
