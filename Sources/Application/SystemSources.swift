import AppKit
import Foundation
import VisionKit
/// Every part of the Mac that the app's services read, listen to or ask: the permissions,
/// the system's announcements, the screen, sound, which browser windows are private, what the activity log reads, the web
/// sites asked for their icons, the socket for agents, the system's Biome store, the user's
/// contacts, the user's languages, the apps on this Mac and the user's other devices and Apple's lookup of them, the disk and network that models are downloaded over, the reading of the text of the frames recorded, the system's reading of the text of a picture shown, the clock that the services wait on, and how the interface shows its changes. The app runs with
/// `real`. A test gives its own, so that nothing it makes reaches the Mac itself.
struct SystemSources {
    var permissions: PermissionSystem
    var announcements: SystemAnnouncements
    var screen: ScreenSource
    var sound: SoundSources
    /// Which browser windows are private, for everything that records a window's content.
    var privateWindows: PrivateWindows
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
    /// The clock that every wait of the services is measured on: their time limits, the
    /// intervals between their turns and how long they keep what is not used.
    var clock: any Clock<Duration>
    /// Reads the text of the frames recorded: Vision's text recognition.
    var textReader: any TextReader
    /// Reads the text of a picture shown, so that it can be selected: the system's image analysis.
    var readPictureText: @MainActor (CGImage) async throws -> ImageAnalysis?
    /// How the interface shows its changes: AppKit's animations, which step with the displays.
    var motion: Motion
    /// What Settings reads and changes of the Mac.
    var settings: SettingsSystem
    /// Opens a pane of System Settings by its address (`SystemSettingsNames.storageURL`).
    var openSystemSettings: (URL) -> Void

    static var real: SystemSources {
        let privateWindows = PrivateWindows(sources: .real)
        let biomeStore = BiomeStore.real
        return SystemSources(
            permissions: .real, announcements: .real, screen: .real(privateWindows: privateWindows, biomeStore: biomeStore), sound: .real(privateWindows: privateWindows), privateWindows: privateWindows,
            activity: { .real(privateWindows: privateWindows) }, siteIcons: { SiteIcons(library: $0, networkStates: NetworkState.monitored, fetch: SiteIcons.askSite) },
            agentSocketPath: AgentServer.socketPath(), biomeStore: biomeStore, contacts: .real,
            applications: .real, modelDownloads: .real, clock: ContinuousClock(), textReader: TextRecognizer(),
            readPictureText: FrameView.systemReader(), motion: .real, settings: .real,
            openSystemSettings: { NSWorkspace.shared.open($0) }
        )
    }
}
