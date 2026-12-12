import Foundation
/// Every part of the Mac that the app's services read, listen to or ask: the permissions,
/// the system's announcements, the screen, sound, what the activity log reads, the web
/// sites asked for their icons, the socket for agents, the system's Biome store, the user's
/// contacts, the user's languages, the apps on this Mac and the user's other devices and Apple's lookup of them, the disk and network that models are downloaded over, and the clock that playback waits on. The app runs with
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
    /// The user's contacts, read when people are shown.
    var contacts: ContactBook
    /// Where the names and icons of apps are looked up.
    var applications: AppCatalog.Sources
    /// What downloads of models read of the Mac.
    var modelDownloads: ModelDownloader.Conditions
    /// The clock that playback and the timeline's playback wait on: the time between the
    /// player's turns and the moment a movement of the timeline is taken as ended.
    var clock: any Clock<Duration>

    static var real: SystemSources {
        SystemSources(
            permissions: .real, announcements: .real, screen: .real, sound: .real,
            activity: { .real }, siteIcons: { SiteIcons(library: $0, isOnline: nil, fetch: SiteIcons.askSite) },
            agentSocketPath: AgentServer.socketPath(), biomeStore: .real, contacts: .real,
            applications: .real, modelDownloads: .real, clock: ContinuousClock()
        )
    }
}
