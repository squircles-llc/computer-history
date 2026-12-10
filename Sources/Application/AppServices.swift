import Foundation

/// The long-lived parts of the app, created once at launch and shared by the interface.
final class AppServices {
    let preferences: Preferences
    let library: Library
    let capture: CaptureController
    let activity: ActivityController
    let imageProvider: FrameImageProvider
    let semanticIndex: SemanticIndex
    let searchModel: ModelStore
    let pictureModel: ModelStore
    let pictureSearch: PictureSearch
    let audio: AudioCaptureController
    let speechIndexer: SpeechIndexer
    let transcriptionModel: ModelStore
    let permissions: PermissionMonitor
    let siteIcons: SiteIcons

    init(preferences: Preferences, library: Library, seeds: IdentifierSeeds, permissions: PermissionMonitor = PermissionMonitor()) {
        self.preferences = preferences
        self.permissions = permissions
        self.library = library
        siteIcons = SiteIcons(library: library)
        let soundStatus = SoundCaptureStatusBox()
        let captureState = CaptureStateBox()
        let activity = ActivityController(library: library, preferences: preferences, soundStatus: soundStatus, captureState: captureState)
        self.activity = activity
        let speechIndexer = SpeechIndexer(library: library)
        self.speechIndexer = speechIndexer
        audio = AudioCaptureController(
            library: library, preferences: preferences, status: soundStatus,
            onSoundEnded: { speechIndexer.readWaitingSounds() }, onStatusChange: { activity.soundStatusDidChange() }
        )
        let imageProvider = FrameImageProvider(location: library.location)
        self.imageProvider = imageProvider
        let pictureSearch = PictureSearch(library: library)
        self.pictureSearch = pictureSearch
        let capture = CaptureController(
            library: library, seeds: seeds, preferences: preferences, imageProvider: imageProvider, stateBox: captureState
        ) {
            await activity.frontWindow(at: $0)
        }
        self.capture = capture
        let semanticIndex = SemanticIndex(library: library)
        self.semanticIndex = semanticIndex
        // Each model is used from the moment its files are in the library's folder, and
        // no longer once they are deleted.
        let embeddingModel = EmbeddingModel.standard
        searchModel = ModelStore(
            package: embeddingModel.package, location: library.location,
            onInstalled: { directory in
                await semanticIndex.setModel(embeddingModel, directory: directory)
                Task(priority: .utility) { await semanticIndex.indexPending() }
            },
            onDeleted: { await semanticIndex.setModel(embeddingModel, directory: nil) }
        )
        let pictures = PictureModel.standard
        pictureModel = ModelStore(
            package: pictures.package, location: library.location,
            onInstalled: { directory in
                let encoder = PictureEncoder(model: pictures, directory: directory)
                await pictureSearch.setEncoder(encoder)
                await capture.setPictureEncoder(encoder)
            },
            onDeleted: {
                await pictureSearch.setEncoder(nil)
                await capture.setPictureEncoder(nil)
            }
        )
        transcriptionModel = ModelStore(
            package: TranscriptionModel.package, location: library.location,
            onInstalled: { speechIndexer.setModel($0) }, onDeleted: { speechIndexer.setModel(nil) }
        )
    }
}
