/// Every part of the Mac that the app's services read, listen to or ask: the permissions,
/// the system's announcements, the screen, sound, what the activity log reads, the web
/// sites asked for their icons, and the socket for agents. The app runs with `real`. A test gives its own, so
/// that nothing it makes reaches the Mac itself.
struct SystemSources {
    var permissions: PermissionSystem
    var announcements: SystemAnnouncements
    var screen: ScreenSource
    var sound: SoundSources
    /// What the activity log reads, for a log kept in a library.
    var activity: (Library) -> ActivitySources
    /// The icons of web sites, kept in a library.
    var siteIcons: (Library) -> SiteIcons
    /// Where the socket that agents reach the app through is made.
    var agentSocketPath: String

    static var real: SystemSources {
        SystemSources(
            permissions: .real, announcements: .real, screen: .real, sound: .real,
            activity: ActivitySources.real(storingTextIn:), siteIcons: { SiteIcons(library: $0, isOnline: nil, fetch: SiteIcons.askSite) },
            agentSocketPath: AgentServer.socketPath()
        )
    }
}
