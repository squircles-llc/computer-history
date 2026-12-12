import CryptoKit
import Foundation
import Testing
@testable import App

/// The build's script that makes the acknowledgments from cargo-about's listing and the bill
/// of materials (`Scripts/Acknowledgments/MakeAcknowledgments.swift`), run on files made here.
@Suite(.temporaryFolder)
struct MakeAcknowledgmentsTests {
    /// The script, in the repository's folder, three folders above this file.
    static let script = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Scripts/Acknowledgments/MakeAcknowledgments.swift")

    static let mitTerms = """
    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software, to deal in the Software without restriction.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND.
    """

    static let apache = """
                                     Apache License
                               Version 2.0, January 2004
                            http://www.apache.org/licenses/

       TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

       1. Definitions.

       END OF TERMS AND CONDITIONS

       APPENDIX: How to apply the Apache License to your work.

          To apply the Apache License to your work, attach the following
          boilerplate notice, with the fields enclosed by brackets "[]"
          replaced with your own identifying information.

       Copyright [yyyy] [name of copyright owner]

       Licensed under the Apache License, Version 2.0 (the "License");
       limitations under the License.
    """

    /// The files the script reads: a listing of three packages, the folder of one copied
    /// project, a model's and a Swift package's licences, the bill of materials and the
    /// licences accepted.
    struct Fixture {
        let folder = TemporaryFolder.current.appending(path: "Acknowledgments-\(UUID().uuidString)")
        /// Lines before the terms of each package's MIT text.
        var mitHeads = ["MIT License\n\nCopyright (c) <year> <copyright holders>\n", "Copyright (c) 2015 Andrew Gallant\n"]
        var apacheText = MakeAcknowledgmentsTests.apache
        var copiedLicense = MakeAcknowledgmentsTests.apache
        var checksum: String?
        var listedFolder = "Example"
        var extraFiles: [String: String] = [:]
        var copiedLicenseID = "Apache-2.0"

        func run() throws -> (status: Int32, output: String, error: String) {
            let manager = FileManager.default
            func write(_ text: String, to path: String) throws {
                let url = folder.appending(path: path)
                try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
            // Three packages: two under the MIT License, one under the Apache License with a NOTICE file.
            try write("[package]\n", to: "registry/sketch-1.0/Cargo.toml")
            try write("Sketch\nCopyright 2025 The Foundation\n", to: "registry/sketch-1.0/NOTICE")
            func package(_ name: String, _ version: String, _ license: String, _ manifest: String) -> [String: Any] {
                ["package": [
                    "name": name, "version": version, "license": license, "description": "The \(name) package.",
                    "authors": ["\(name.capitalized) Author <author@example.com>"], "repository": "https://example.com/\(name)",
                    "manifest_path": folder.appending(path: manifest).path,
                ]]
            }
            let listing: [String: Any] = [
                "crates": [
                    package("tantivy", "0.27.0", "MIT", "registry/tantivy/Cargo.toml"),
                    package("memchr", "2.7.0", "Unlicense OR MIT", "registry/memchr/Cargo.toml"),
                    package("sketch", "1.0.0", "Apache-2.0", "registry/sketch-1.0/Cargo.toml"),
                ],
                "licenses": [
                    ["id": "MIT", "name": "MIT License", "text": mitHeads[0] + "\n" + MakeAcknowledgmentsTests.mitTerms, "used_by": [["crate": ["name": "tantivy", "version": "0.27.0"]]]],
                    ["id": "MIT", "name": "MIT License", "text": mitHeads[1] + "\n" + MakeAcknowledgmentsTests.mitTerms.replacingOccurrences(of: "copy\nof", with: "copy of"), "used_by": [["crate": ["name": "memchr", "version": "2.7.0"]]]],
                    ["id": "Apache-2.0", "name": "Apache License 2.0", "text": apacheText, "used_by": [["crate": ["name": "sketch", "version": "1.0.0"]]]],
                ],
            ]
            try JSONSerialization.data(withJSONObject: listing).write(to: folder.appending(path: "listing.json"))

            // Source files copied into the repository, and a model under the MIT License.
            try write(copiedLicense, to: "Example/LICENSE")
            for (path, text) in extraFiles { try write(text, to: path) }
            let modelLicense = "MIT License\n\nCopyright (c) 2020 Nils\n\n" + MakeAcknowledgmentsTests.mitTerms
            try write(modelLicense, to: "ModelLicenses/Model.txt")
            let packageLicense = "MIT License\n\nCopyright (c) Ann Example <ann@example.com>\n\n" + MakeAcknowledgmentsTests.mitTerms
            try write(packageLicense, to: "PackageLicenses/SwiftPackage.txt")
            let sha = checksum ?? Self.sha256(copiedLicense)
            let bom: [String: Any] = ["bomFormat": "CycloneDX", "components": [
                [
                    "bom-ref": "copied", "type": "library", "name": "ExampleCopy", "description": "Runs the example.",
                    "licenses": [["license": ["id": copiedLicenseID, "url": "\(listedFolder)/LICENSE"]]],
                    "externalReferences": [["type": "license", "url": "\(listedFolder)/LICENSE", "hashes": [["alg": "SHA-256", "content": sha]]]],
                    "evidence": ["occurrences": [["location": listedFolder]]],
                    "pedigree": ["ancestors": [["name": "Example", "version": "abcdef0123456789", "externalReferences": [["type": "vcs", "url": "https://github.com/example/example"]]]]],
                ],
                [
                    "bom-ref": "model", "type": "machine-learning-model", "name": "Model", "description": "Finds things.",
                    "licenses": [["license": ["id": "MIT", "url": "ModelLicenses/Model.txt"]]],
                    "externalReferences": [["type": "license", "url": "ModelLicenses/Model.txt", "hashes": [["alg": "SHA-256", "content": Self.sha256(modelLicense)]]]],
                    "pedigree": ["ancestors": [["name": "model-1", "publisher": "Example Labs", "version": "1234567890abcdef"]]],
                ],
                [
                    "bom-ref": "swift-package", "type": "library", "name": "SwiftPackage", "version": "3.1.0", "description": "Does a thing.",
                    "licenses": [["license": ["id": "MIT", "url": "PackageLicenses/SwiftPackage.txt"]]],
                    "externalReferences": [
                        ["type": "vcs", "url": "https://github.com/example/swift-package"],
                        ["type": "license", "url": "PackageLicenses/SwiftPackage.txt", "hashes": [["alg": "SHA-256", "content": Self.sha256(packageLicense)]]],
                    ],
                ],
                ["bom-ref": "tool", "type": "application", "name": "A tool"],
            ]]
            try JSONSerialization.data(withJSONObject: bom).write(to: folder.appending(path: "bom.json"))
            try write(#"accepted = ["MIT", "Apache-2.0"]"#, to: "about.toml")

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = [
                "swift", MakeAcknowledgmentsTests.script.path,
                "--cargo-about", folder.appending(path: "listing.json").path, "--bom", folder.appending(path: "bom.json").path,
                "--accepted", folder.appending(path: "about.toml").path, "--repository", folder.path,
                "--output", folder.appending(path: "Acknowledgments.json").path,
            ]
            let environment = ProcessInfo.processInfo.environment
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": environment["HOME"] ?? NSHomeDirectory(), "TMPDIR": environment["TMPDIR"] ?? NSTemporaryDirectory()]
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

        func acknowledgments() throws -> Acknowledgments {
            try JSONDecoder().decode(Acknowledgments.self, from: Data(contentsOf: folder.appending(path: "Acknowledgments.json")))
        }

        static func sha256(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
    }

    @Test func licenceTextsAreSplitIntoSharedTermsAndEachComponentsOwnNotices() throws {
        let fixture = Fixture()
        let result = try fixture.run()
        try #require(result.status == 0, "\(result.error)")
        let acknowledgments = try fixture.acknowledgments()
        // The MIT texts read the same once wrapped alike: their terms are kept once, the
        // model's too, and each component keeps its own copyright lines.
        #expect(acknowledgments.licenses.map(\.spdx) == ["MIT", "Apache-2.0"])
        let mit = try #require(acknowledgments.licenses.first)
        #expect(mit.paragraphs == [
            "Permission is hereby granted, free of charge, to any person obtaining a copy of this software, to deal in the Software without restriction.",
            "THE SOFTWARE IS PROVIDED \"AS IS\", WITHOUT WARRANTY OF ANY KIND.",
        ])
        func component(_ name: String) throws -> Acknowledgments.Component { try #require(acknowledgments.components.first { $0.name == name }) }
        // The template's copyright line is left out, and the package's authors kept, without their addresses.
        #expect(try component("tantivy").copyright.isEmpty)
        #expect(try component("tantivy").authors == ["Tantivy Author"])
        #expect(try component("memchr").copyright == ["Copyright (c) 2015 Andrew Gallant"])
        #expect(try component("memchr").offeredUnder == "Unlicense OR MIT")
        // The Apache License ends with its terms; its heading keeps its lines.
        let apache = try #require(acknowledgments.licenses.last)
        #expect(apache.paragraphs.first == "Apache License\nVersion 2.0, January 2004\nhttp://www.apache.org/licenses/")
        #expect(apache.paragraphs.last == "END OF TERMS AND CONDITIONS")
        #expect(try component("sketch").notice == "Sketch\nCopyright 2025 The Foundation")
        // The copied source files and the model, by the revision used.
        let copied = try component("Example")
        #expect(copied.kind == .source && copied.version == "abcdef0" && copied.homepage == URL(string: "https://github.com/example/example"))
        #expect(copied.terms.map(\.license) == [apache.id])
        let model = try component("model-1")
        #expect(model.kind == .model && model.publisher == "Example Labs" && model.copyright == ["Copyright (c) 2020 Nils"])
        #expect(model.terms.map(\.license) == [mit.id])
        // A Swift package, by its own name and the version taken.
        let package = try component("SwiftPackage")
        #expect(package.kind == .package && package.id == "package:SwiftPackage@3.1.0" && package.version == "3.1.0")
        #expect(package.copyright == ["Copyright (c) Ann Example <ann@example.com>"] && package.homepage == URL(string: "https://github.com/example/swift-package"))
        #expect(package.terms.map(\.license) == [mit.id])
        // The bill of materials' components without licence files are not acknowledged.
        #expect(acknowledgments.components.count == 6)
    }

    @Test func aCopyrightLineFilledIntoTheApacheAppendixIsKept() throws {
        var fixture = Fixture()
        fixture.apacheText = MakeAcknowledgmentsTests.apache.replacingOccurrences(of: "[yyyy] [name of copyright owner]", with: "2019 Mike Heffner")
        let result = try fixture.run()
        try #require(result.status == 0, "\(result.error)")
        #expect(try fixture.acknowledgments().components.first { $0.name == "sketch" }?.copyright == ["Copyright 2019 Mike Heffner"])
    }

    @Test func aTemplatesPlaceholderInTheTermsFailsTheBuild() throws {
        var fixture = Fixture()
        fixture.mitHeads[1] = "Copyright (c) 2015 Andrew Gallant\n\nPermission is hereby granted to <OWNER>.\n"
        let result = try fixture.run()
        #expect(result.status != 0)
        #expect(result.error.contains("<owner>"))
    }

    @Test func licencesListedAfterTheApacheTermsFailTheBuild() throws {
        var fixture = Fixture()
        fixture.apacheText = MakeAcknowledgmentsTests.apache + "\n\nAPPENDIX B: Parts of this product are under the MIT License.\n"
        let result = try fixture.run()
        #expect(result.status != 0)
        #expect(result.error.contains("names the MIT licence after its terms"))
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
        fixture.checksum = Fixture.sha256("The text that was read.\n")
        let result = try fixture.run()
        #expect(result.status != 0)
        #expect(result.error.contains("not the text that was read"))
    }

    @Test func aLicenceFileNotListedFailsTheBuild() throws {
        var fixture = Fixture()
        fixture.extraFiles = ["Example/Other/NOTICE.txt": "Other terms.\n"]
        let result = try fixture.run()
        #expect(result.status != 0)
        #expect(result.error.contains("Example/Other/NOTICE.txt"))
    }

    @Test func aLicenceNotAcceptedFailsTheBuild() throws {
        var fixture = Fixture()
        fixture.copiedLicenseID = "GPL-3.0"
        let result = try fixture.run()
        #expect(result.status != 0)
        #expect(result.error.contains("does not accept"))
    }
}
