import Foundation
/// Every part of the Mac that the app's services read, listen to or ask: the permissions,
/// the system's announcements, the screen, sound, what the activity log reads, the web
/// sites asked for their icons, the socket for agents, the system's Biome store, the user's
/// languages, and the disk and network that models are downloaded over. The app runs with
/// `real`. A test gives its own, so that nothing it makes reaches the Mac itself.
struct SystemSources {
    var permissions: PermissionSystem
    var announcements: SystemAnnouncements
    var screen: ScreenSource
    var sound: SoundSources
    /// What the activity log reads, made for each log.
    var activity: () -> ActivitySources
    /// The icons of web sites, kept in a library.
    var siteIcons: (Library) -> SiteIcons
    /// Where the socket that agents reach the app through is made.
    var agentSocketPath: String
    /// The system's own record of activity on the user's devices.
    var biomeStore: BiomeStore
    /// The languages the user prefers, most preferred first, as they are set at the time of the call.
    var preferredLanguages: @Sendable () -> [String]
    /// What downloads of models read of the Mac.
    var modelDownloads: ModelDownloader.Conditions

    static var real: SystemSources {
        SystemSources(
            permissions: .real, announcements: .real, screen: .real, sound: .real,
            activity: { .real }, siteIcons: { SiteIcons(library: $0, isOnline: nil, fetch: SiteIcons.askSite) },
            agentSocketPath: AgentServer.socketPath(), biomeStore: .real, preferredLanguages: { Locale.preferredLanguages },
            modelDownloads: .real
        )
    }
}
