import Foundation

/// The long-lived parts of the app, created once at launch and shared by the interface.
final class AppServices {
    let preferences: Preferences
    let library: Library
    let capture: CaptureController
    let activity: ActivityController
    let imageProvider: FrameImageProvider
    let semanticIndex: SemanticIndex
    let searchModel: EmbeddingModelStore

    init(preferences: Preferences, library: Library, seeds: IdentifierSeeds) {
        self.preferences = preferences
        self.library = library
        let activity = ActivityController(library: library, preferences: preferences)
        self.activity = activity
        let imageProvider = FrameImageProvider(location: library.location)
        self.imageProvider = imageProvider
        capture = CaptureController(library: library, seeds: seeds, preferences: preferences, imageProvider: imageProvider) {
            await activity.frontWindow(at: $0)
        }
        semanticIndex = SemanticIndex(library: library)
        searchModel = EmbeddingModelStore(location: library.location, index: semanticIndex)
    }
}
