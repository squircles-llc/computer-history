import Foundation
import Synchronization
import Testing
@testable import App

@Suite(.temporaryFolder)
struct PictureEncoderTests {
    private struct Offline: Error {}

    @Test(.timeLimit(.minutes(1))) func aPlanThatRulesOutTheEncoderIsKept() async {
        let checks = Mutex(0)
        let loader = PictureEncoder.Loader(checkPlacement: { _ in
            checks.withLock { $0 += 1 }
            throw PictureEncoder.PlacementError(operations: ["operation"])
        }, renewFiles: { _ in Issue.record("A verdict is no fault of the files.") }, loadFinder: { _ in throw Offline() }, loadEncoder: { _ in throw Offline() })
        let encoder = PictureEncoder(model: .standard, directory: URL(filePath: "/"), loader: loader)
        for _ in 0..<3 {
            await #expect(throws: PictureEncoder.PlacementError.self) { try await encoder.ensurePlacement() }
        }
        #expect(checks.withLock { $0 } == 1)
        #expect(!encoder.isSupported)
    }

    /// Core ML cannot load a plan whose copy of the weights macOS removed from the caches, however often it is asked.
    @Test(.timeLimit(.minutes(1))) func aPlanThatCouldNotBeLoadedIsLoadedFromRenewedFiles() async throws {
        let state = Mutex((checks: 0, renewals: 0))
        let loader = PictureEncoder.Loader(checkPlacement: { _ in
            let isRenewed = state.withLock { state in
                state.checks += 1
                return state.renewals > 0
            }
            if !isRenewed { throw Offline() }
        }, renewFiles: { _ in state.withLock { $0.renewals += 1 } }, loadFinder: { _ in throw Offline() }, loadEncoder: { _ in throw Offline() })
        let encoder = PictureEncoder(model: .standard, directory: URL(filePath: "/"), loader: loader)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { try await encoder.ensurePlacement() }
            }
            try await group.waitForAll()
        }
        #expect(encoder.isSupported)
        #expect(state.withLock { $0 } == (2, 1))
    }

    @Test(.timeLimit(.minutes(1))) func aPlanThatStillCouldNotBeLoadedIsAskedForAgain() async throws {
        let state = Mutex((checks: 0, renewals: 0))
        let loader = PictureEncoder.Loader(checkPlacement: { _ in
            let checks = state.withLock { state in
                state.checks += 1
                return state.checks
            }
            if checks < 4 { throw Offline() }
        }, renewFiles: { _ in state.withLock { $0.renewals += 1 } }, loadFinder: { _ in throw Offline() }, loadEncoder: { _ in throw Offline() })
        let encoder = PictureEncoder(model: .standard, directory: URL(filePath: "/"), loader: loader)
        for _ in 0..<2 {
            await #expect(throws: Offline.self) { try await encoder.ensurePlacement() }
        }
        #expect(encoder.isSupported)
        try await encoder.ensurePlacement()
        try await encoder.ensurePlacement()
        #expect(state.withLock { $0 } == (4, 1))
    }

    @Test func renewedFilesHoldTheSameAndAreOthersOnDisk() throws {
        let model = TemporaryFolder.current.appending(path: "Model.mlmodelc", directoryHint: .isDirectory)
        let file = model.appending(path: "weights/weight.bin")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: file)
        func identifier() throws -> UInt64? {
            try (FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        }
        let before = try #require(try identifier())
        try PictureEncoder.renewFiles(at: model)
        #expect(try Data(contentsOf: file) == Data("weights".utf8))
        #expect(try identifier() != before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: TemporaryFolder.current.path) == ["Model.mlmodelc"])
    }
}
