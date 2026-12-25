import CoreAI
import Foundation

/// What runs the reranking model's file: Core AI in the app, a stand-in in tests.
nonisolated protocol RerankerRuntime: Sendable {
    /// The model's file as already specialized for this Mac, or `nil` when it is not; at once.
    func specialized(_ url: URL) throws -> (any RerankerProgram)?
    /// Specializes the model's file for this Mac, which takes minutes, and keeps the result
    /// for `specialized(_:)`.
    func specialize(_ url: URL) async throws -> any RerankerProgram
    /// Forgets what was specialized from the file.
    func forget(_ url: URL) throws
}

/// A model's file, opened.
nonisolated protocol RerankerProgram: Sendable {
    /// The function that reads inputs of `length` tokens.
    func function(forLength length: Int) throws -> any RerankerFunction
}

/// One function of the model's file.
nonisolated protocol RerankerFunction: Sendable {
    /// The model's log-odds of "yes" against "no" at the token marked in `last`, for the
    /// tokens `identifiers`, which fill the function's input.
    func logOdds(identifiers: [Int32], last: [Float16]) async throws -> Float
}

/// The model through Core AI, on the Neural Engine. The GPU is not offered, as for the
/// embedding model (`Lessons.md`, "Tests and tools").
nonisolated struct CoreAIRerankerRuntime: RerankerRuntime {
    private static let options = SpecializationOptions(preferredComputeUnitKind: .neuralEngine)

    func specialized(_ url: URL) throws -> (any RerankerProgram)? {
        try AIModelCache.default.model(for: url, options: Self.options).map(Program.init)
    }

    func specialize(_ url: URL) async throws -> any RerankerProgram {
        Program(file: try await AIModel.specialize(contentsOf: url, options: Self.options))
    }

    func forget(_ url: URL) throws {
        try AIModelCache.default.deleteEntries(for: url)
    }

    private struct Program: RerankerProgram {
        let file: AIModel

        func function(forLength length: Int) throws -> any RerankerFunction {
            guard let function = try file.loadFunction(named: RerankerModel.functionName(forLength: length)) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return Function(function: function)
        }
    }

    private struct Function: RerankerFunction {
        let function: InferenceFunction

        func logOdds(identifiers: [Int32], last: [Float16]) async throws -> Float {
            var output = try await function.run(inputs: [
                "ids": NDArray(scalars: identifiers, shape: [1, identifiers.count]), "last": NDArray(scalars: last, shape: [1, last.count]),
            ])
            guard let score = output.remove("score")?.ndArray else { throw CocoaError(.fileReadCorruptFile) }
            // One number, which is laid out contiguously; anything else is not this model.
            switch score.scalarType {
            case .float16:
                guard let elements = score.view(as: Float16.self).contiguousElements, elements.count == 1 else { throw CocoaError(.fileReadCorruptFile) }
                return Float(elements[0])
            case .float32:
                guard let elements = score.view(as: Float.self).contiguousElements, elements.count == 1 else { throw CocoaError(.fileReadCorruptFile) }
                return elements[0]
            default:
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }
}
