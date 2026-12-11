/// Where played sound goes to be heard: mono samples at `SoundTrack.sampleRate`, in order.
/// The app gives the Mac's sound output; a test gives its own, so that it makes no sound.
nonisolated protocol SoundOutput: AnyObject, Sendable {
    func start() throws
    /// Stops the output; what waits is not heard.
    func stop()
    /// Lets go of what waits, which is not heard; the output stays started.
    func flush()
    /// Has `samples` heard after everything given before.
    func enqueue(_ samples: [Float])
    /// How many of the samples given have not been heard yet.
    var waitingSampleCount: Int { get }
}
