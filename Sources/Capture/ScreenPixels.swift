/// Pixels of an image of a display: rows from the top, each pixel 32 bits, blue, green, red
/// and a fourth byte.
nonisolated protocol ScreenPixels: AnyObject {
    var width: Int { get }
    var height: Int { get }
    var bytesPerRow: Int { get }
    /// The bytes, valid only inside `body`.
    func withPixels<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result
}
