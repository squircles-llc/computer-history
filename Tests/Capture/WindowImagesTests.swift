import Testing
@testable import App

/// Which apps' windows are left out of the images of the screen.
struct WindowImagesTests {
    /// While any app is excluded, Notification Center's window is left out with it: a
    /// notification of the excluded app cannot be told apart in it from the others.
    @Test func notificationsAreLeftOutWhileAnyAppIsExcluded() {
        let excluded: Set<String> = ["com.example.vault"]
        #expect(WindowImages.isLeftOut("com.example.vault", excluded: excluded))
        #expect(WindowImages.isLeftOut(WindowImages.notificationCenter, excluded: excluded))
        #expect(!WindowImages.isLeftOut("com.example.editor", excluded: excluded))
        #expect(!WindowImages.isLeftOut(WindowImages.notificationCenter, excluded: []))
    }
}
