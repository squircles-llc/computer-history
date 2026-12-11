import AppKit
import Foundation
import Testing
@testable import App

/// The notices of the open-source software in the app, as the build writes them and the About
/// panel shows them.
@Suite(.temporaryFolder)
@MainActor
struct AcknowledgmentsTests {
    @Test func theNoticesNameThePackagesAndCarryTheirTexts() throws {
        let text = try String(contentsOf: Acknowledgments.url(), encoding: .utf8)
        #expect(text.contains("tantivy"))
        #expect(text.contains("Permission is hereby granted, free of charge"))
        #expect(text.contains("Apache License"))
        // A package's NOTICE file is passed on with it.
        #expect(text.contains("Apache DataSketches"))
        // The project whose source files are copied into the repository, with the commit copied.
        #expect(text.contains("FluidAudio 21da845"))
        // The models, which are installed beside the app, with the revision used.
        #expect(text.contains("Qwen3-Reranker-0.6B e61197e"))
        #expect(text.contains("Copyright (c) 2020 Nils L. Westhausen"))
    }

    // MARK: The listing of the licences in the bill of materials

    /// Copied sources as the listing finds them: their folder in the repository, with the
    /// licence, and their component in the bill of materials with the commit copied and the list
    /// of what was read. With `model`, a model under the same text is listed as well, which has
    /// no folder.
    private struct Fixture {
        let folder = TemporaryFolder.current.appending(path: "Acknowledgments-\(UUID().uuidString)")
        var license = "Permission is hereby granted, free of charge, to any person.\n"
        var extraFiles: [String: String] = [:]
        var listedFolder = "Example"
        var checksum: String?
        var licenseID = "MIT"
        var model = false

        func run() throws -> (status: Int32, output: String, error: String) {
            let checkout = folder.appending(path: "Example")
            try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
            try license.write(to: checkout.appending(path: "LICENSE"), atomically: true, encoding: .utf8)
            for (path, text) in extraFiles {
                let url = checkout.appending(path: path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
            let sha = checksum ?? Self.sha256(of: license)
            let bom = #"{"bomFormat":"CycloneDX","specVersion":"1.7","components":[{"type":"library","name":"ExampleCopy","licenses":[{"license":{"id":"\#(licenseID)","url":"\#(listedFolder)/LICENSE"}}],"externalReferences":[{"type":"license","url":"\#(listedFolder)/LICENSE","hashes":[{"alg":"SHA-256","content":"\#(sha)"}]}],"evidence":{"occurrences":[{"location":"\#(listedFolder)"}]},"pedigree":{"ancestors":[{"type":"library","name":"Example","version":"abcdef0123456789"}]}}\#(model ? modelComponent(sha: sha) : "")]}"#
            try bom.write(to: folder.appending(path: "bom.json"), atomically: true, encoding: .utf8)
            try #"accepted = ["MIT", "Apache-2.0"]"#.write(to: folder.appending(path: "about.toml"), atomically: true, encoding: .utf8)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [
                AcknowledgmentsTests.script.path, folder.path, folder.appending(path: "bom.json").path,
                folder.appending(path: "about.toml").path,
            ]
            process.environment = ["PATH": "/usr/bin:/bin:/opt/homebrew/bin"]
            let output = Pipe()
            let error = Pipe()
            process.standardOutput = output
            process.standardError = error
            try process.run()
            let out = output.fileHandleForReading.readDataToEndOfFile()
            let err = error.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: out, as: UTF8.self), String(decoding: err, as: UTF8.self))
        }

        private func modelComponent(sha: String) -> String {
            #",{"type":"machine-learning-model","name":"Example model","licenses":[{"license":{"id":"\#(licenseID)","url":"Example/LICENSE"}}],"externalReferences":[{"type":"license","url":"Example/LICENSE","hashes":[{"alg":"SHA-256","content":"\#(sha)"}]}],"pedigree":{"ancestors":[{"type":"machine-learning-model","name":"ExampleModel","version":"1234567890abcdef"}]}}"#
        }

        static func sha256(of text: String) -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
            process.arguments = ["-a", "256"]
            let input = Pipe()
            let output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            try? process.run()
            input.fileHandleForWriting.write(Data(text.utf8))
            try? input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(String(decoding: data, as: UTF8.self).prefix(64))
        }
    }

    /// The listing script, in the repository's folder, three folders above this file.
    nonisolated static let script = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Scripts/Acknowledgments/listed-licenses.sh")

    @Test func sourcesThatWereReadAreListedWithTheirText() throws {
        let fixture = Fixture()
        let result = try fixture.run()
        #expect(result.status == 0)
        #expect(result.output.contains(#""name": "Example""#))
        #expect(result.output.contains(#""version": "abcdef0""#))
        #expect(result.output.contains("Permission is hereby granted"))
    }

    @Test func aModelIsListedUnderTheTextItShares() throws {
        var fixture = Fixture()
        fixture.model = true
        let result = try fixture.run()
        #expect(result.status == 0)
        let listing = try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any]
        let licenses = listing?["licenses"] as? [[String: Any]] ?? []
        #expect(licenses.count == 1)
        let users = (licenses.first?["used_by"] as? [[String: Any]] ?? []).compactMap { $0["crate"] as? [String: String] }
        #expect(users.map { "\($0["name"] ?? "") \($0["version"] ?? "")" } == ["Example abcdef0", "ExampleModel 1234567"])
    }

    @Test func aFolderThatIsMissingFailsTheBuild() throws {
        var fixture = Fixture()
        fixture.listedFolder = "Other"
        let result = try fixture.run()
        #expect(result.status != 0)
        #expect(result.error.contains("was not found"))
    }

    @Test func aLicenceTextThatChangedFailsTheBuild() throws {
        var fixture = Fixture()
        fixture.checksum = Fixture.sha256(of: "The text that was read.\n")
        let result = try fixture.run()
        #expect(result.status != 0)
        #expect(result.error.contains("not the text that was read"))
    }

    @Test func aLicenceFileNotListedFailsTheBuild() throws {
        var fixture = Fixture()
        fixture.extraFiles = ["Other/NOTICE.txt": "Other terms.\n"]
        let result = try fixture.run()
        #expect(result.status != 0)
        #expect(result.error.contains("Other/NOTICE.txt"))
    }

    @Test func aLicenceNotAcceptedFailsTheBuild() throws {
        var fixture = Fixture()
        fixture.licenseID = "GPL-3.0"
        let result = try fixture.run()
        #expect(result.status != 0)
        #expect(result.error.contains("does not accept"))
    }

    /// The About panel's credits are the page read as HTML, which AppKit does in the system's
    /// web processes.
    @Test(.liveSystem) func theNoticesReadInLightAndDarkAppearance() {
        let credits = Acknowledgments.credits()
        #expect(credits.string.contains("tantivy"))
        var colors: [NSColor] = []
        credits.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: credits.length)) { value, _, _ in
            colors.append(value as? NSColor ?? .black)
        }
        #expect(!colors.isEmpty)
        #expect(colors.allSatisfy { $0 == .labelColor })
    }
}
