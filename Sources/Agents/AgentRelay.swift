import AppKit
import Darwin

/// The app's executable as an agent's server: `<app>/Contents/MacOS/<executable> mcp`.
///
/// An agent starts its servers as programs that speak on standard input and output. This
/// one starts no app of its own: it passes each line between the agent and the running
/// app's socket (`AgentServer`), so the agent is answered by the app that keeps the
/// library, with its search and its rules about what is private.
nonisolated enum AgentRelay {
    /// The argument that starts the executable as a relay.
    static let argument = "mcp"

    /// Passes lines both ways until either side ends. Returns the process's exit status.
    static func run(path: String = AgentServer.socketPath()) -> Int32 {
        let socket: Int32
        do {
            socket = try UnixSocket.connect(to: path)
        } catch {
            FileHandle.standardError.write(Data((unavailability() + "\n").utf8))
            return 1
        }
        // What the agent writes goes to the app; when the agent closes its end, the app is
        // told, answers what it was asked, and closes the connection.
        let input = Thread {
            pump(from: STDIN_FILENO, to: socket)
            shutdown(socket, SHUT_WR)
        }
        input.start()
        pump(from: socket, to: STDOUT_FILENO)
        return 0
    }

    private static func pump(from source: Int32, to destination: Int32) {
        var bytes = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(source, &bytes, bytes.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0, UnixSocket.write(Data(bytes[0..<count]), to: destination) else { return }
        }
    }

    /// Why the app cannot be reached, as the agent shows it to the user.
    private static func unavailability() -> String {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "The app"
        let isRunning = Bundle.main.bundleIdentifier.map {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0).contains { $0.processIdentifier != getpid() }
        } ?? false
        return isRunning
            ? "\(name) does not allow external agents. Select “\(AgentServer.allowTitle)” in \(name) Settings, General."
            : "\(name) is not open. Open it, then start this server again."
    }
}
