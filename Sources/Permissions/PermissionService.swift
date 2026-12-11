import Foundation
import OSLog

/// The system's permission service, asked through the private functions of the TCC
/// framework that System Settings is built on. The public calls of the screen and of
/// Accessibility say only whether a permission is given; this tells a permission the user
/// was never asked about, which the system still asks for with a request of its own, from
/// one the user turned off. For the Mac's sound there is no public call at all.
nonisolated enum PermissionService {
    private static let log = Logger(subsystem: "llc.squircles.computer-history", category: "PermissionService")

    /// The service's name of a permission, where it has one the app asks it about.
    static func name(of permission: Permission) -> String? {
        switch permission {
        case .screenRecording: "kTCCServiceScreenCapture"
        case .accessibility: "kTCCServiceAccessibility"
        case .systemAudio: "kTCCServiceAudioCapture"
        case .microphone, .fullDiskAccess, .contacts, .notifications: nil
        }
    }

    /// What the service says now, without asking the user: 0 is allowed, 1 is refused, and
    /// 2 is not decided, the user has not been asked. `nil` when the function is missing.
    static func preflight(_ permission: Permission) -> PermissionState? {
        guard let name = name(of: permission), let preflight = functions?.preflight else { return nil }
        return switch preflight(name as CFString, nil) {
        case 0: .allowed
        case 1: .refused
        default: .notDecided
        }
    }

    /// Shows the system's request for a permission the user has not decided, and returns
    /// once the user answered it. Returns at once when the function is missing.
    static func request(_ permission: Permission) async {
        guard let name = name(of: permission), let request = functions?.request else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            request(name as CFString, nil) { _ in continuation.resume() }
        }
    }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    private static let functions: (preflight: Preflight, request: Request)? = {
        let path = "/System/Library/PrivateFrameworks/TCC.framework/TCC"
        guard let framework = dlopen(path, RTLD_NOW),
              let preflight = dlsym(framework, "TCCAccessPreflight"), let request = dlsym(framework, "TCCAccessRequest") else {
            log.fault("TCCAccessPreflight or TCCAccessRequest is missing from \(path, privacy: .public)")
            return nil
        }
        return (unsafeBitCast(preflight, to: Preflight.self), unsafeBitCast(request, to: Request.self))
    }()
}
