import Testing
@testable import App

@Suite struct BackdropToneTests {
    /// A tone starts dark, turns light over what is clearly bright and dark over what is
    /// clearly dark, and keeps its side in between.
    @Test func aToneTurnsOnlyWhenTheBrightnessIsClearlyTheOtherSide() {
        var tone = BackdropTone()
        #expect(!tone.isLight)
        tone.adapt(toBrightness: 0.5)
        #expect(!tone.isLight)
        tone.adapt(toBrightness: 0.9)
        #expect(tone.isLight)
        tone.adapt(toBrightness: 0.5)
        #expect(tone.isLight)
        tone.adapt(toBrightness: 0.1)
        #expect(!tone.isLight)
    }
}
