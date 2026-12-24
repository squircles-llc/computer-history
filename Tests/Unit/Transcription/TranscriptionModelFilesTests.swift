import XCTest

@testable import App

/// The files the app installs are the files its transcriber opens.
final class TranscriptionModelFilesTests: XCTestCase {

    func testTheInstalledDecoderIsTheOneThePipelineOpens() {
        let decoder = CohereTranscriber.decoderVariant
        XCTAssertEqual(decoder.compiledFileName, TranscriptionModel.decoderName)
        XCTAssertTrue(decoder.takesCrossKV)
        XCTAssertEqual(ModelNames.CohereTranscribe.crossKVCompiledFile, TranscriptionModel.crossAttentionName)
        let installed = TranscriptionModel.package.productNames
        for name in ModelNames.CohereTranscribe.requiredModelsNanoWithWordTimestamps {
            XCTAssertTrue(installed.contains(name), "\(name) is not installed")
        }
    }
}
