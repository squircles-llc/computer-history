/// Records what the Mac plays. `SystemSoundTap` is the real one.
protocol SystemSoundInput: AnyObject {
    /// Starts recording the Mac's sound, leaving out the apps in `excludedBundleIDs`.
    /// - Parameter onChange: Called when the input is to be made again.
    func start(excluding excludedBundleIDs: Set<String>, sink: @escaping AudioDeviceInput.Sink, onChange: @escaping @MainActor () -> Void) throws
    func stop()
    /// Leaves out, from now on, all that plays for the apps in `excludedBundleIDs`, without
    /// starting again. Throws when the input cannot be changed while it runs.
    func exclude(_ excludedBundleIDs: Set<String>) throws
}
