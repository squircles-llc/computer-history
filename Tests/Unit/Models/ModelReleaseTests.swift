import Foundation
import Testing
@testable import App

/// The published models, downloaded for real.
///
/// Runs only when asked for: with `TEST_RUNNER_LIVE_SYSTEM=1` and
/// `TEST_RUNNER_MODEL_DOWNLOAD_DIRECTORY` naming a folder to download into (never a library's).
/// With `TEST_RUNNER_MODEL_REFERENCE_DIRECTORY` naming a library's `Models` folder, each
/// downloaded model must be file for file the one installed there, which is only read.
@Suite(.liveSystem, .enabled(if: ProcessInfo.processInfo.environment["MODEL_DOWNLOAD_DIRECTORY"] != nil))
struct ModelReleaseTests {
    static let packages: [ModelPackage] = [
        EmbeddingModel.standard.package, PictureModel.standard.package, RerankerModel.standard.package, TranscriptionModel.package,
    ]

    @Test(.timeLimit(.minutes(60)), arguments: packages.map(\.identifier))
    func aPublishedModelIsDownloadedCheckedAndUnpacked(identifier: String) async throws {
        let package = try #require(Self.packages.first { $0.identifier == identifier })
        let environment = ProcessInfo.processInfo.environment
        let location = LibraryLocation(directory: URL(filePath: try #require(environment["MODEL_DOWNLOAD_DIRECTORY"]), directoryHint: .isDirectory))
        // Every archive's SHA-256 is checked by the download itself.
        try await ModelDownloader(conditions: .real, allowsLimitedNetwork: true).install(package, in: location)
        #expect(package.isInstalled(in: location))
        let downloaded = package.directory(in: location)
        // What the app keeps stored data under for these files, to compare with a library's.
        let provenances: [Provenance]
        switch identifier {
        case EmbeddingModel.standard.identifier: provenances = [try await EmbeddingModel.standard.provenance(in: downloaded)]
        case PictureModel.standard.identifier:
            let pictures = try await PictureModel.standard.provenance(in: downloaded)
            provenances = [pictures.vectors, pictures.regions]
        case TranscriptionModel.identifier: provenances = [try await TranscriptionModel.provenance(in: downloaded)]
        default: provenances = []
        }
        print("\(identifier): \(try Self.digests(in: downloaded).count) files, provenance \(provenances.isEmpty ? "none" : provenances.map(\.description).joined(separator: ", "))")

        guard let reference = environment["MODEL_REFERENCE_DIRECTORY"] else { return }
        let installed = URL(filePath: reference, directoryHint: .isDirectory).appending(path: identifier, directoryHint: .isDirectory)
        #expect(try Self.digests(in: downloaded) == Self.digests(in: installed))
    }

    /// The SHA-256 of every regular file in a model's folder, by its path there, except the
    /// app's record of them.
    static func digests(in directory: URL) throws -> [String: String] {
        var digests: [String: String] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: directory.path) where path != "FileDigests.json" {
            let url = directory.appending(path: path)
            guard try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular else { continue }
            digests[path] = ModelDownloader.sha256(of: url)
        }
        return digests
    }
}
