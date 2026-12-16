import Foundation
import Synchronization
import Testing
@testable import App

struct PictureEncoderTests {
    private struct Offline: Error {}

    @Test(.timeLimit(.minutes(1))) func aPlanThatRulesOutTheEncoderIsKept() async {
        let checks = Mutex(0)
        let loader = PictureEncoder.Loader(checkPlacement: { _ in
            checks.withLock { $0 += 1 }
            throw PictureEncoder.PlacementError(operations: ["operation"])
        }, loadFinder: { _ in throw Offline() }, loadEncoder: { _ in throw Offline() })
        let encoder = PictureEncoder(model: .standard, directory: URL(filePath: "/"), loader: loader)
        for _ in 0..<3 {
            await #expect(throws: PictureEncoder.PlacementError.self) { try await encoder.ensurePlacement() }
        }
        #expect(checks.withLock { $0 } == 1)
        #expect(!encoder.isSupported)
    }

    @Test(.timeLimit(.minutes(1))) func aPlanThatCouldNotBeLoadedIsAskedForAgain() async throws {
        let checks = Mutex(0)
        let loader = PictureEncoder.Loader(checkPlacement: { _ in
            let first = checks.withLock { count in
                count += 1
                return count == 1
            }
            if first { throw Offline() }
        }, loadFinder: { _ in throw Offline() }, loadEncoder: { _ in throw Offline() })
        let encoder = PictureEncoder(model: .standard, directory: URL(filePath: "/"), loader: loader)
        await #expect(throws: Offline.self) { try await encoder.ensurePlacement() }
        #expect(encoder.isSupported)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { try await encoder.ensurePlacement() }
            }
            try await group.waitForAll()
        }
        try await encoder.ensurePlacement()
        #expect(checks.withLock { $0 } == 2)
    }
}
