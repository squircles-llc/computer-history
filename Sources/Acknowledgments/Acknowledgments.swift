import Foundation

/// The software and models of other projects that the app is built from or runs, each with
/// what its licence asks to be passed on with it: its licence's terms, its copyright lines
/// and its notice.
///
/// The build writes it into the app's resources as `Acknowledgments.json`
/// (`Scripts/Acknowledgments/MakeAcknowledgments.swift`), and fails when a component has no
/// licence it can show, so the file is always there and complete. Each licence's terms are
/// kept once; a component names the terms it is under and keeps its own copyright lines.
nonisolated struct Acknowledgments: Decodable, Sendable {
    /// The terms of a licence, as one or more components ship them.
    struct License: Decodable, Sendable, Hashable, Identifiable {
        /// The SPDX identifier and a digest of the terms: texts of one licence that read
        /// differently are different licences here.
        let id: String
        /// The licence's identifier in the SPDX licence list.
        let spdx: String
        /// The licence's name in the SPDX licence list.
        let name: String
        /// The terms, paragraph by paragraph, separated by an empty line.
        let text: String

        var paragraphs: [String] { text.components(separatedBy: "\n\n") }
    }

    /// What a component is, in the order the app lists them.
    enum Kind: String, Decodable, Sendable, CaseIterable {
        /// A model the app runs, installed beside it.
        case model
        /// Source files copied into the app's own sources from another project.
        case source
        /// A package the app is built with.
        case package
    }

    /// A licence a component is under, with the component's own copyright lines for it.
    struct Term: Decodable, Sendable, Hashable {
        /// The `License` by its `id`.
        let license: String
        let copyright: [String]
    }

    struct Component: Decodable, Sendable, Hashable, Identifiable {
        let id: String
        let name: String
        /// The version, or for a model or copied source files the revision they were made from.
        let version: String?
        let kind: Kind
        /// What it is, in a sentence of its own project's or of this app's.
        let summary: String?
        let publisher: String?
        let homepage: URL?
        /// The licence expression the component is offered under, when it offers a choice;
        /// `terms` holds the one the app takes.
        let offeredUnder: String?
        /// Its authors, as its package names them.
        let authors: [String]
        let terms: [Term]
        /// What the component asks to be passed on besides its licence: its `NOTICE` file.
        let notice: String?
        /// The components the app takes itself that bring this one in, by `id`; empty for a
        /// component the app takes itself.
        let includedIn: [String]
        /// For a model, the folder of the library's models it is installed in.
        let folder: String?

        enum CodingKeys: String, CodingKey {
            case id, name, version, kind, summary, publisher, homepage, offeredUnder, authors, terms, notice, includedIn, folder
        }

        init(
            id: String, name: String, version: String?, kind: Kind, summary: String?, publisher: String?, homepage: URL?, offeredUnder: String?,
            authors: [String], terms: [Term], notice: String?, includedIn: [String] = [], folder: String? = nil
        ) {
            self.id = id
            self.name = name
            self.version = version
            self.kind = kind
            self.summary = summary
            self.publisher = publisher
            self.homepage = homepage
            self.offeredUnder = offeredUnder
            self.authors = authors
            self.terms = terms
            self.notice = notice
            self.includedIn = includedIn
            self.folder = folder
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            name = try container.decode(String.self, forKey: .name)
            version = try container.decodeIfPresent(String.self, forKey: .version)
            kind = try container.decode(Kind.self, forKey: .kind)
            summary = try container.decodeIfPresent(String.self, forKey: .summary)
            publisher = try container.decodeIfPresent(String.self, forKey: .publisher)
            homepage = try container.decodeIfPresent(URL.self, forKey: .homepage)
            offeredUnder = try container.decodeIfPresent(String.self, forKey: .offeredUnder)
            authors = try container.decode([String].self, forKey: .authors)
            terms = try container.decode([Term].self, forKey: .terms)
            notice = try container.decodeIfPresent(String.self, forKey: .notice)
            includedIn = try container.decodeIfPresent([String].self, forKey: .includedIn) ?? []
            folder = try container.decodeIfPresent(String.self, forKey: .folder)
        }

        /// Every copyright line, each once, in the order the terms give them.
        var copyright: [String] {
            terms.flatMap(\.copyright).reduce(into: []) { lines, line in
                if !lines.contains(line) { lines.append(line) }
            }
        }
    }

    let licenses: [License]
    let components: [Component]

    init(licenses: [License], components: [Component]) {
        self.licenses = licenses
        self.components = components
    }

    /// The acknowledgments of what this copy of the app holds: every model is acknowledged
    /// while it is installed, because its notice goes with the copy of it that the user has;
    /// the app itself holds no model.
    /// - Parameter installedModels: The folders of the models installed.
    func holding(installedModels: Set<String>) -> Acknowledgments {
        Acknowledgments(licenses: licenses, components: components.filter { $0.kind != .model || $0.folder.map(installedModels.contains) == true })
    }

    /// The components the app takes itself, in their order: those that come with no other.
    var taken: [Component] { components.filter(\.includedIn.isEmpty) }

    /// The components that come with one the app takes, in their order.
    func included(in component: Component) -> [Component] { components.filter { $0.includedIn.contains(component.id) } }

    /// The acknowledgments in the app's resources.
    static func load(from bundle: Bundle = .main) throws -> Acknowledgments {
        guard let url = bundle.url(forResource: "Acknowledgments", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "The build writes Acknowledgments.json into the app's resources"])
        }
        return try JSONDecoder().decode(Acknowledgments.self, from: Data(contentsOf: url))
    }

    func license(_ id: String) -> License? { licenses.first { $0.id == id } }

    func component(_ id: String) -> Component? { components.first { $0.id == id } }

    /// The licences a component is under, in its order.
    func licenses(of component: Component) -> [License] { component.terms.compactMap { license($0.license) } }
}
