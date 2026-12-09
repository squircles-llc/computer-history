import AppKit
import Foundation
import Testing
@testable import App

/// The notices of the open-source software in the app, as the build writes them and the About
/// panel shows them.
@MainActor
struct AcknowledgmentsTests {
    @Test func theNoticesNameThePackagesAndCarryTheirTexts() {
        let text = Acknowledgments.credits().string
        #expect(text.contains("tantivy"))
        #expect(text.contains("Permission is hereby granted, free of charge"))
        #expect(text.contains("Apache License"))
        // A package's NOTICE file is passed on with it.
        #expect(text.contains("Apache DataSketches"))
        // The Swift packages, with the licences of the code they carry that the app builds,
        // and not of the code it leaves out.
        #expect(text.contains("FluidAudio"))
        #expect(text.contains("Daniel Müllner"))
        #expect(text.contains("BUT Speech@FIT"))
        #expect(!text.contains("espeak-ng"))
    }

    // MARK: The listing of the Swift packages

    /// A package as the listing finds it: a resolved pin, its checkout and the list of what
    /// was read.
    private struct Fixture {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Acknowledgments-\(UUID().uuidString)")
        var license = "Permission is hereby granted, free of charge, to any person.\n"
        var extraFiles: [String: String] = [:]
        var listed = true
        var checksum: String?
        var licenseID = "MIT"

        func run() throws -> (status: Int32, output: String, error: String) {
            let checkout = folder.appending(path: "checkouts/Example")
            try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
            try license.write(to: checkout.appending(path: "LICENSE"), atomically: true, encoding: .utf8)
            for (path, text) in extraFiles {
                let url = checkout.appending(path: path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
            let resolved = #"{"pins":[{"identity":"example","kind":"remoteSourceControl","location":"https://example.com/Example.git","state":{"version":"1.2.3","revision":"abcdef0123"}}],"version":3}"#
            try resolved.write(to: folder.appending(path: "Package.resolved"), atomically: true, encoding: .utf8)
            let sha = checksum ?? Self.sha256(of: license)
            let packages = listed
                ? #"{"licenseNames":{"MIT":"MIT License","GPL-3.0":"GNU General Public License v3.0"},"packages":{"example":{"name":"Example","licenses":[{"path":"LICENSE","license":"\#(licenseID)","sha256":"\#(sha)"}],"notices":[],"notBuilt":{}}}}"#
                : #"{"licenseNames":{},"packages":{}}"#
            try packages.write(to: folder.appending(path: "packages.json"), atomically: true, encoding: .utf8)
            try #"accepted = ["MIT", "Apache-2.0"]"#.write(to: folder.appending(path: "about.toml"), atomically: true, encoding: .utf8)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [
                AcknowledgmentsTests.script.path, folder.appending(path: "Package.resolved").path, folder.appending(path: "checkouts").path,
                folder.appending(path: "packages.json").path, folder.appending(path: "about.toml").path,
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

    /// The listing script, beside the tests in the source folder.
    nonisolated static let script = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Acknowledgments/swift-packages.sh")

    @Test func aPackageThatWasReadIsListedWithItsText() throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let result = try fixture.run()
        #expect(result.status == 0)
        #expect(result.output.contains(#""name": "Example""#))
        #expect(result.output.contains(#""version": "1.2.3""#))
        #expect(result.output.contains("Permission is hereby granted"))
    }

    @Test func aPackageThatWasNotReadFailsTheBuild() throws {
        var fixture = Fixture()
        fixture.listed = false
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let result = try fixture.run()
        #expect(result.status != 0)
        #expect(result.error.contains("not in Acknowledgments/packages.json"))
    }

    @Test func aLicenceTextThatChangedFailsTheBuild() throws {
        var fixture = Fixture()
        fixture.checksum = Fixture.sha256(of: "The text that was read.\n")
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let result = try fixture.run()
        #expect(result.status != 0)
        #expect(result.error.contains("not the text that was read"))
    }

    @Test func aLicenceFileNotListedFailsTheBuild() throws {
        var fixture = Fixture()
        fixture.extraFiles = ["ThirdPartyLicenses/other-LICENSE.md": "Other terms.\n"]
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let result = try fixture.run()
        #expect(result.status != 0)
        #expect(result.error.contains("ThirdPartyLicenses/other-LICENSE.md"))
    }

    @Test func aLicenceNotAcceptedFailsTheBuild() throws {
        var fixture = Fixture()
        fixture.licenseID = "GPL-3.0"
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let result = try fixture.run()
        #expect(result.status != 0)
        #expect(result.error.contains("does not accept"))
    }

    @Test func theNoticesReadInLightAndDarkAppearance() {
        let credits = Acknowledgments.credits()
        var colors: [NSColor] = []
        credits.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: credits.length)) { value, _, _ in
            colors.append(value as? NSColor ?? .black)
        }
        #expect(!colors.isEmpty)
        #expect(colors.allSatisfy { $0 == .labelColor })
    }
}
