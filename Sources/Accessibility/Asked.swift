/// What came of a question to the accessibility process. No answer is not an answer that
/// says nothing: `unanswered` tells that nothing is known, of a process that could not be
/// started, ended, was busy, did not answer in time, or may not use the Accessibility API.
nonisolated enum Asked<Value: Sendable>: Sendable {
    case answered(Value)
    case unanswered

    /// The answer; `nil` when there is none.
    var answer: Value? {
        if case .answered(let value) = self { value } else { nil }
    }
}

extension Asked: Equatable where Value: Equatable {}
