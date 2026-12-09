import AVFoundation

/// Whether the user lets the app record a source of sound.
nonisolated enum SoundPermission: String, Sendable, Codable {
    case allowed
    case refused
    case notDecided

    /// The permission to record the microphones.
    static var microphone: SoundPermission {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .allowed
        case .notDetermined: .notDecided
        default: .refused
        }
    }

    /// Asks the user, when they have not decided, whether the app may record the microphones.
    static func requestMicrophone() async -> SoundPermission {
        guard microphone == .notDecided else { return microphone }
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        return microphone
    }

    /// The permission to record what the Mac plays. The system has no public call that
    /// reads it without asking, so this asks the private one that System Settings is built
    /// on. Where that is not there, the permission is taken as not decided.
    static var systemSound: SoundPermission {
        guard let framework = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_NOW),
              let symbol = dlsym(framework, "TCCAccessPreflight") else { return .notDecided }
        typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
        switch unsafeBitCast(symbol, to: Preflight.self)("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: return .allowed
        case 1: return .refused
        default: return .notDecided
        }
    }
}
