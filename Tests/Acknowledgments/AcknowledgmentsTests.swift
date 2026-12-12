import Foundation
import Testing
@testable import App

/// The acknowledgments as the build writes them into the app, and what the app reads of them.
struct AcknowledgmentsTests {
    /// The fields of the licences' templates, which no component may show.
    static let placeholders = ["[yyyy]", "[name of copyright owner]", "<year>", "<copyright holders>", "<owner>", "<organization>"]

    @Test func everyShippedComponentHasItsLicenceAndNoTemplateReachesTheApp() throws {
        let acknowledgments = try Acknowledgments.load()
        #expect(Set(acknowledgments.components.map(\.kind)) == Set(Acknowledgments.Kind.allCases))
        #expect(Set(acknowledgments.components.map(\.id)).count == acknowledgments.components.count)
        for component in acknowledgments.components {
            #expect(!component.terms.isEmpty, "\(component.name) has no licence")
            #expect(acknowledgments.licenses(of: component).count == component.terms.count, "\(component.name) names a licence that is not there")
        }
        for license in acknowledgments.licenses {
            #expect(acknowledgments.components.contains { $0.terms.contains { $0.license == license.id } }, "\(license.name) is under nothing")
            // The Apache License's appendix is for licensors, and ends nothing of the terms.
            #expect(!license.text.contains("APPENDIX"))
            #expect(!license.text.contains("How to apply"))
        }
        let texts = acknowledgments.licenses.map(\.text) + acknowledgments.components.flatMap { [$0.name, $0.summary ?? "", $0.notice ?? ""] + $0.copyright }
        for text in texts {
            for placeholder in Self.placeholders {
                #expect(!text.lowercased().contains(placeholder), "\(text.prefix(80)) holds \(placeholder)")
            }
        }
        // Each licence's terms are kept once.
        #expect(Set(acknowledgments.licenses.map(\.text)).count == acknowledgments.licenses.count)
        #expect(acknowledgments.licenses.count(where: { $0.spdx == "MIT" }) == 1)
    }

    @Test func eachKindOfComponentCarriesWhatItsLicenceAsks() throws {
        let acknowledgments = try Acknowledgments.load()
        func component(_ name: String) throws -> Acknowledgments.Component {
            try #require(acknowledgments.components.first { $0.name == name })
        }
        // A package with a NOTICE file passes it on.
        #expect(try component("datasketches").notice?.contains("Apache DataSketches") == true)
        // A copyright line that a licensor filled into the Apache License's appendix is kept.
        #expect(try component("sketches-ddsketch").copyright == ["Copyright [2019] [Mike Heffner]"])
        // A package whose licence file is the template names no copyright holder: its authors are kept.
        let common = try component("tantivy-common")
        #expect(common.copyright.isEmpty && common.authors == ["Paul Masurel", "Pascal Seitz"])
        #expect(common.version == "0.27.0" && common.kind == .package)
        // A package under two licences carries both, and what it is offered under.
        let ident = try component("unicode-ident")
        #expect(acknowledgments.licenses(of: ident).map(\.spdx) == ["MIT", "Unicode-3.0"])
        #expect(ident.offeredUnder == "(MIT OR Apache-2.0) AND Unicode-3.0")
        // Source files copied from another project, by the commit copied.
        let fluidAudio = try component("FluidAudio")
        #expect(fluidAudio.kind == .source && fluidAudio.version == "21da845")
        // A model, by the revision its files were made from, with its own copyright line.
        let echoCanceller = try component("DTLN-aec")
        #expect(echoCanceller.kind == .model && echoCanceller.version == "9d24e12")
        #expect(echoCanceller.copyright == ["Copyright (c) 2020 Nils L. Westhausen"])
        #expect(echoCanceller.homepage == URL(string: "https://github.com/breizhn/DTLN-aec"))
        // Swift source files copied from another project, by the commit copied, under the same
        // MIT terms as the Rust packages.
        let shortcuts = try component("KeyboardShortcuts")
        #expect(shortcuts.kind == .source && shortcuts.version == "772133d" && shortcuts.id == "source:keyboard-shortcuts")
        #expect(shortcuts.copyright == ["Copyright (c) Sindre Sorhus <sindresorhus@gmail.com> (https://sindresorhus.com)"])
        #expect(acknowledgments.licenses(of: shortcuts).map(\.spdx) == ["MIT"])
        #expect(shortcuts.homepage == URL(string: "https://github.com/sindresorhus/KeyboardShortcuts"))
        #expect(acknowledgments.components.count { $0.kind == .model } == 6)
    }

    // MARK: - What the app reads of them

    static let sample = Acknowledgments(
        licenses: [
            .init(id: "MIT-1", spdx: "MIT", name: "MIT License", text: "Permission is hereby granted.\n\nTHE SOFTWARE IS PROVIDED \"AS IS\"."),
            .init(id: "Apache-2.0-1", spdx: "Apache-2.0", name: "Apache License 2.0", text: "Apache License\nVersion 2.0\n\nEND OF TERMS AND CONDITIONS"),
        ],
        components: [
            .init(
                id: "package:zeta@1.0", name: "zeta", version: "1.0", kind: .package, summary: "Fast résumé parsing.", publisher: nil, homepage: nil,
                offeredUnder: "MIT OR Apache-2.0", authors: ["Ann"], terms: [.init(license: "MIT-1", copyright: ["Copyright 2020 Ann", "Copyright 2021 Bo"]), .init(license: "Apache-2.0-1", copyright: ["Copyright 2021 Bo"])], notice: nil
            ),
            .init(
                id: "package:alpha@2.0", name: "alpha", version: "2.0", kind: .package, summary: nil, publisher: nil, homepage: nil,
                offeredUnder: nil, authors: [], terms: [.init(license: "Apache-2.0-1", copyright: [])], notice: "Alpha\nCopyright 2024 The Foundation"
            ),
            .init(
                id: "model:m", name: "Model", version: "abcdef0", kind: .model, summary: "Finds pictures.", publisher: "Example", homepage: URL(string: "https://example.com/m"),
                offeredUnder: nil, authors: [], terms: [.init(license: "Apache-2.0-1", copyright: [])], notice: nil
            ),
        ]
    )

    @Test func aCopyrightLineIsShownOnce() {
        #expect(Self.sample.components[0].copyright == ["Copyright 2020 Ann", "Copyright 2021 Bo"])
        #expect(Self.sample.licenses[1].paragraphs == ["Apache License\nVersion 2.0", "END OF TERMS AND CONDITIONS"])
    }
}
