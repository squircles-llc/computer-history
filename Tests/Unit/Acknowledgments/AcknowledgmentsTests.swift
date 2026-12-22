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

    @Test func thePackagesTheWordIndexBringsInAreListedUnderTheOnesItTakes() throws {
        let acknowledgments = try Acknowledgments.load()
        // The word index takes tantivy and unicode-normalization; every other package comes
        // with one of them or both.
        let taken = acknowledgments.taken.filter { $0.kind == .package }
        #expect(taken.map(\.name).sorted() == ["tantivy", "unicode-normalization"])
        let tantivy = try #require(taken.first { $0.name == "tantivy" })
        #expect(acknowledgments.included(in: tantivy).count > 100)
        let packages = acknowledgments.components.filter { $0.kind == .package }
        let takenIDs = Set(taken.map(\.id))
        #expect(packages.filter { !takenIDs.contains($0.id) }.allSatisfy { !$0.includedIn.isEmpty && Set($0.includedIn).isSubset(of: takenIDs) })
        // Every model names the folder it is installed in; nothing else does.
        #expect(acknowledgments.components.allSatisfy { ($0.kind == .model) == ($0.folder != nil) })
    }

    @Test func onlyTheModelsInstalledAreAcknowledged() throws {
        let acknowledgments = try Acknowledgments.load()
        let none = acknowledgments.holding(installedModels: [])
        #expect(!none.components.contains { $0.kind == .model })
        #expect(none.components.count == acknowledgments.components.count - 6)
        // The picture model and its finder share a folder, as the transcription model and its echo canceller do.
        let some = acknowledgments.holding(installedModels: ["siglip2-base-patch16-256", "embeddinggemma-2-text"])
        #expect(Set(some.components.filter { $0.kind == .model }.map(\.name)) == ["siglip2-base-patch16-256", "PP-DocLayoutV4_safetensors", "embeddinggemma-2"])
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
                offeredUnder: nil, authors: [], terms: [.init(license: "Apache-2.0-1", copyright: [])], notice: "Alpha\nCopyright 2024 The Foundation",
                includedIn: ["package:zeta@1.0"]
            ),
            .init(
                id: "model:m", name: "Model", version: "abcdef0", kind: .model, summary: "Finds pictures.", publisher: "Example", homepage: URL(string: "https://example.com/m"),
                offeredUnder: nil, authors: [], terms: [.init(license: "Apache-2.0-1", copyright: [])], notice: nil, folder: "m"
            ),
        ]
    )

    @MainActor @Test func aComponentsLicenceIsItsCopyrightLinesAndNoticeThenTheSharedTerms() {
        let zeta = Self.sample.components[0], alpha = Self.sample.components[1]
        let mit = Self.sample.licenses[0], apache = Self.sample.licenses[1]
        // Each licence of a component under two carries the copyright lines given with it.
        #expect(AcknowledgmentsLicenseViewController.text(of: mit, for: zeta).string == "Copyright 2020 Ann\nCopyright 2021 Bo\nPermission is hereby granted.\nTHE SOFTWARE IS PROVIDED \"AS IS\".")
        #expect(AcknowledgmentsLicenseViewController.text(of: apache, for: zeta).string == "Copyright 2021 Bo\nApache License\nVersion 2.0\nEND OF TERMS AND CONDITIONS")
        // A notice comes before the terms.
        #expect(AcknowledgmentsLicenseViewController.text(of: apache, for: alpha).string == "Alpha\nCopyright 2024 The Foundation\nApache License\nVersion 2.0\nEND OF TERMS AND CONDITIONS")
    }

    @Test func aCopyrightLineIsShownOnce() {
        #expect(Self.sample.components[0].copyright == ["Copyright 2020 Ann", "Copyright 2021 Bo"])
        #expect(Self.sample.licenses[1].paragraphs == ["Apache License\nVersion 2.0", "END OF TERMS AND CONDITIONS"])
    }

    @MainActor @Test func theListShowsWhatTheAppTakesAndAComponentsPageWhatComesWithIt() throws {
        let list = AcknowledgmentsPages.list(Self.sample, strings: .app)
        let rows = list.groups.flatMap(\.content.declaredRows)
        #expect(!rows.contains { $0.id == "about.component.package:alpha@2.0" })
        let zeta = try #require(rows.first { $0.id == "about.component.package:zeta@1.0" })
        #expect(zeta.note()?.contains("Includes 1 package") == true)
        let page = AcknowledgmentsPages.component(Self.sample.components[0], in: Self.sample, strings: .app)
        let included = try #require(page.groups.last)
        #expect(included.id == "about.component.package:zeta@1.0.included" && included.title == "Included Packages")
        guard case .subpage(.component("package:alpha@2.0"), _)? = included.content.declaredRows.first?.control else {
            Issue.record("The included package does not open its own page")
            return
        }
    }
}
