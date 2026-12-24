/// What came of asking an element for something. That it has none is told apart from
/// that nothing is known, because the request failed: whether a password field has the
/// keyboard is not taken from a request that failed.
enum AccessibilityRead<Value> {
    case value(Value)
    /// The element answered that it has none.
    case none
    /// The request failed: the app did not answer, or the system did not let it through.
    /// - Parameter error: The number of the system's error, for the log.
    case unknown(error: Int32)

    var value: Value? {
        if case .value(let value) = self { value } else { nil }
    }
}

extension AccessibilityRead: Sendable where Value: Sendable {}
