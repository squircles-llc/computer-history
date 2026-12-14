/// What the accessibility process told of an element: what was asked for, or that the
/// element belongs to an app that is not recorded, of which it read nothing.
nonisolated enum Excludable<Value: Sendable>: Sendable {
    case excluded
    case value(Value)
}

extension Excludable: Equatable where Value: Equatable {}
