// Makes the app's acknowledgments: every component of other projects that the app is built
// from or runs, with what its licence asks to be passed on, as a JSON file that the app
// reads (`Acknowledgments` in the app's sources). Run by `build.sh`, which gives it
// cargo-about's listing of the Rust packages and Cargo's graph of them; it reads the
// components of the bill of materials that have licence files itself: the source files copied
// from other projects and the models.
//
//   xcrun swift MakeAcknowledgments.swift --cargo-about <listing.json> --cargo-metadata <metadata.json>
//       --bom <bom.json> --accepted <about.toml> --repository <folder> --output <Acknowledgments.json>
//
// A component is one the app takes itself, or one that comes with such a component: a Rust
// package that the word index does not name in its manifest is listed under each package it
// names that brings it in (`includedIn`), so that the app can list what it takes and keep
// every notice of what comes with it one step away. A model names the folder it is installed
// in (`folder`), so that the app lists only the models installed.
//
// A licence text as a package ships it holds two kinds of thing: the terms, which are the
// same for every component under the licence, and the component's own notices (its copyright
// lines, and for the Apache License any line filled into the appendix). Each text is split
// into the two. The terms are kept once for every component whose terms read the same, and
// each component keeps its own notices. What a licence's text holds for its licensors only
// is left out: a copyright line that is still the template's (`Copyright (c) <year>
// <copyright holders>`), and the Apache License's appendix, "How to apply the Apache License
// to your work", which follows "END OF TERMS AND CONDITIONS".
//
// It fails, so that the build fails, when a component has no licence text, a licence is not
// one that about.toml accepts or that this script knows how to read, a placeholder of a
// template would reach the app, the text after an Apache License's terms names other licences
// (it may list parts under them), or the bill of materials does not match the files: a copied
// source's folder with a licence file the component does not list, a listed file missing,
// or a text that is not the one read (its SHA-256 differs).

import CryptoKit
import Foundation

// MARK: - What is written

/// The file the app reads. Its shape is `Acknowledgments` in the app's sources.
struct Output: Encodable {
    var licenses: [License]
    var components: [Component]
}

struct License: Encodable {
    /// The SPDX identifier and a digest of the terms: texts of one licence that read
    /// differently are different entries.
    let id: String
    let spdx: String
    let name: String
    /// The terms, paragraph by paragraph, separated by an empty line.
    let text: String
}

struct Component: Encodable {
    let id: String
    let name: String
    let version: String?
    let kind: String
    let summary: String?
    let publisher: String?
    let homepage: String?
    /// The licence expression the component is offered under, when it offers a choice.
    let offeredUnder: String?
    let authors: [String]
    var terms: [Term]
    var notice: String?
    /// The components the app takes itself that bring this one in; empty for one of those.
    var includedIn: [String] = []
    /// For a model, the folder of the library's models it is installed in.
    var folder: String? = nil
}

struct Term: Encodable {
    let license: String
    var copyright: [String]
}

/// The terms of a component with one entry for each licence: a component that ships two
/// files of the same terms, each with its own copyright lines, has both files' lines.
func merged(_ terms: [Term]) -> [Term] {
    var result: [Term] = []
    for term in terms {
        if let index = result.firstIndex(where: { $0.license == term.license }) {
            result[index].copyright += term.copyright.filter { !result[index].copyright.contains($0) }
        } else {
            result.append(term)
        }
    }
    return result
}

// MARK: - Failing

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

// MARK: - Licences

/// How the texts of each licence are read: the name it is shown under (the SPDX licence
/// list's, without the BSD licences' nicknames in quotation marks), and the line its terms
/// begin with. What comes before that line is the component's own: its copyright lines.
struct Family {
    let name: String
    let termsBegin: String
}

let families: [String: Family] = [
    "MIT": Family(name: "MIT License", termsBegin: "Permission is hereby granted"),
    "Apache-2.0": Family(name: "Apache License 2.0", termsBegin: "Apache License"),
    "BSD-2-Clause": Family(name: "BSD 2-Clause License", termsBegin: "Redistribution and use in source and binary forms"),
    "BSD-3-Clause": Family(name: "BSD 3-Clause License", termsBegin: "Redistribution and use in source and binary forms"),
    "Zlib": Family(name: "zlib License", termsBegin: "This software is provided"),
    "Unicode-3.0": Family(name: "Unicode License v3", termsBegin: "NOTICE TO USER"),
]

/// The fields of the templates that a licensor fills in. None may reach the app.
let placeholders = [
    "[yyyy]", "[name of copyright owner]", "<year>", "<copyright holders>", "<owner>", "<organization>",
    "[year]", "[fullname]", "<yyyy>", "<name of author>", "[name of author]",
]

func placeholder(in text: String) -> String? {
    let folded = text.lowercased()
    return placeholders.first { folded.contains($0) }
}

/// A title line before the terms, such as "MIT License" or "COPYRIGHT AND PERMISSION
/// NOTICE": the licence's name, which the app shows in its own place.
func isTitle(_ line: String) -> Bool {
    let folded = line.lowercased().trimmingCharacters(in: .whitespaces)
    if folded == "copyright and permission notice" { return true }
    guard !folded.contains("copyright"), !folded.contains("©"), folded.rangeOfCharacter(from: .decimalDigits.subtracting(CharacterSet(charactersIn: "23"))) == nil else { return false }
    return folded.contains("license") || folded.contains("licence")
}

/// Whether a line begins an item of a list: it starts a line of its own.
func beginsItem(_ line: String) -> Bool {
    line.range(of: #"^(\d+\.|\([a-z0-9]+\)|[*•-])\s"#, options: .regularExpression) != nil
}

/// The paragraphs of plain text that was wrapped to a width: the lines of a paragraph are
/// joined where a line was broken for the width (a line of 40 characters or more, followed
/// by a line that does not begin an item of a list), so the app wraps them to its own. A
/// short line, such as a heading's or an address's, ends its line.
func paragraphs(_ lines: [String]) -> [String] {
    var result: [String] = []
    var current = ""
    var previous = ""
    for raw in lines {
        let line = raw.replacingOccurrences(of: "\u{0C}", with: "").trimmingCharacters(in: .whitespaces)
        if line.isEmpty {
            if !current.isEmpty { result.append(current) }
            current = ""
            continue
        }
        if current.isEmpty {
            current = line
        } else if previous.count >= 40, !beginsItem(line) {
            current += " " + line
        } else {
            current += "\n" + line
        }
        previous = line
    }
    if !current.isEmpty { result.append(current) }
    return result
}

/// A text as a component ships it, split into the licence's terms and the component's own.
struct SplitText {
    var terms: [String]
    var copyright: [String]
}

/// Names of licences other than the Apache License's own, by which a text after its terms
/// that lists the licences of parts a component includes is found.
let otherLicenses = ["MIT", "BSD", "Mozilla", "GPL", "ISC", "zlib", "Unicode", "Creative Commons", "Boost", "Python Software"]

func split(_ text: String, spdx: String, of component: String) -> SplitText {
    guard let family = families[spdx] else {
        fail("\(component) is under \(spdx), which MakeAcknowledgments.swift cannot read. Add the licence to its families.")
    }
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    guard let begin = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(family.termsBegin) }) else {
        fail("\(component)'s \(spdx) text has no line beginning \"\(family.termsBegin)\": it is not the licence's text.")
    }
    var copyright = lines[..<begin]
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty && !isTitle($0) && placeholder(in: $0) == nil }
    var terms = Array(lines[begin...])
    if spdx == "Apache-2.0", let end = terms.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "END OF TERMS AND CONDITIONS" }) {
        // What follows the terms is not part of them: the appendix that tells a licensor how
        // to apply the licence to their work. A licensor who filled in its notice gave their
        // copyright line there, which is kept. A text there that lists the licences of parts
        // the component includes would oblige more, and is left to a person to read.
        let appendix = terms[(end + 1)...].map { $0.trimmingCharacters(in: .whitespaces) }
        terms = Array(terms[...end])
        copyright += appendix.filter { $0.hasPrefix("Copyright") && placeholder(in: $0) == nil }
        let tail = appendix.joined(separator: " ")
        if let name = otherLicenses.first(where: { tail.range(of: "\\b\($0)\\b", options: .regularExpression) != nil }) {
            fail("\(component)'s Apache License names the \(name) licence after its terms: it may include parts under other licences. Read it and list them.")
        }
    }
    return SplitText(terms: paragraphs(terms), copyright: copyright)
}

/// The licences, each set of terms once.
final class Licenses {
    private(set) var all: [License] = []
    private var ids: [String: String] = [:]

    /// The entry of `terms`, made when no text reads the same.
    func entry(spdx: String, terms: [String]) -> String {
        let reading = terms.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let key = "\(spdx)\n\(reading)"
        if let id = ids[key] { return id }
        let digest = SHA256.hash(data: Data(reading.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        let id = "\(spdx)-\(digest)"
        ids[key] = id
        all.append(License(id: id, spdx: spdx, name: families[spdx]!.name, text: terms.joined(separator: "\n\n")))
        return id
    }
}

// MARK: - Reading

func read(_ path: String) -> String {
    guard let data = FileManager.default.contents(atPath: path) else { fail("\(path) could not be read.") }
    return String(decoding: data, as: UTF8.self)
}

func json(_ path: String) -> [String: Any] {
    guard let object = try? JSONSerialization.jsonObject(with: Data(read(path).utf8)) as? [String: Any] else { fail("\(path) is not JSON.") }
    return object
}

func sha256(ofFile path: String) -> String {
    SHA256.hash(data: FileManager.default.contents(atPath: path) ?? Data()).map { String(format: "%02x", $0) }.joined()
}

/// A short piece of text on one line.
func oneLine(_ text: String?) -> String? {
    guard let text else { return nil }
    let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return line.isEmpty ? nil : line
}

/// A name from a package's list of authors, without the address after it.
func authorName(_ author: String) -> String {
    let name = author.replacingOccurrences(of: #"\s*<[^>]*>"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    return name.isEmpty ? author : name
}

func notices(in folder: URL) -> String? {
    let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    let texts = files.filter { $0.lastPathComponent.uppercased().hasPrefix("NOTICE") }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
        .map { paragraphs(read($0.path).components(separatedBy: "\n")).joined(separator: "\n\n") }
        .filter { !$0.isEmpty }
    return texts.isEmpty ? nil : texts.joined(separator: "\n\n")
}

// MARK: - The arguments

var arguments: [String: String] = [:]
var remaining = CommandLine.arguments.dropFirst()
while let key = remaining.popFirst() {
    guard key.hasPrefix("--"), let value = remaining.popFirst() else { fail("usage: --cargo-about <file> --cargo-metadata <file> --bom <file> --accepted <file> --repository <folder> --output <file>") }
    arguments[String(key.dropFirst(2))] = value
}
func argument(_ name: String) -> String {
    guard let value = arguments[name] else { fail("--\(name) is missing.") }
    return value
}
let repository = URL(filePath: argument("repository"))
let accepted = Set(read(argument("accepted")).components(separatedBy: "\n")
    .first { $0.hasPrefix("accepted") }?
    .components(separatedBy: "[").last?.components(separatedBy: "]").first?
    .components(separatedBy: ",")
    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) } ?? [])

let licenses = Licenses()
var components: [Component] = []

// MARK: - The Rust packages

if let path = arguments["cargo-about"] {
    let listing = json(path)
    let crates = listing["crates"] as? [[String: Any]] ?? []
    let texts = listing["licenses"] as? [[String: Any]] ?? []
    for crate in crates {
        guard let package = crate["package"] as? [String: Any], let name = package["name"] as? String, let version = package["version"] as? String else {
            fail("cargo-about listed a package without a name and version.")
        }
        var terms: [Term] = []
        for text in texts {
            let users = (text["used_by"] as? [[String: Any]] ?? []).compactMap { $0["crate"] as? [String: Any] }
            guard users.contains(where: { $0["name"] as? String == name && $0["version"] as? String == version }) else { continue }
            guard let spdx = text["id"] as? String, let body = text["text"] as? String else { fail("cargo-about listed a licence of \(name) without its text.") }
            guard accepted.contains(spdx) else { fail("\(name) is under \(spdx), which about.toml does not accept.") }
            let split = split(body, spdx: spdx, of: "\(name) \(version)")
            terms.append(Term(license: licenses.entry(spdx: spdx, terms: split.terms), copyright: split.copyright))
        }
        guard !terms.isEmpty else { fail("\(name) \(version) has no licence text.") }
        let manifest = URL(filePath: package["manifest_path"] as? String ?? "")
        let notice = notices(in: manifest.deletingLastPathComponent())
        let expression = oneLine(package["license"] as? String)
        let homepage = (package["homepage"] as? String) ?? (package["repository"] as? String) ?? "https://crates.io/crates/\(name)"
        components.append(Component(
            id: "package:\(name)@\(version)", name: name, version: version, kind: "package",
            summary: oneLine(package["description"] as? String), publisher: nil, homepage: homepage,
            offeredUnder: expression.flatMap { $0.contains(" OR ") ? $0 : nil },
            authors: (package["authors"] as? [String] ?? []).map(authorName),
            terms: merged(terms), notice: notice
        ))
    }
}

// MARK: - Which Rust packages come with which

// Cargo's graph says which packages the word index names (the root's dependencies, apart from
// those it uses only for its tests) and which each of those brings in, however deep.
if let path = arguments["cargo-metadata"] {
    let metadata = json(path)
    let packages = Dictionary(uniqueKeysWithValues: (metadata["packages"] as? [[String: Any]] ?? []).compactMap { package -> (String, String)? in
        guard let id = package["id"] as? String, let name = package["name"] as? String, let version = package["version"] as? String else { return nil }
        return (id, "package:\(name)@\(version)")
    })
    let resolve = metadata["resolve"] as? [String: Any] ?? [:]
    let nodes = Dictionary(uniqueKeysWithValues: (resolve["nodes"] as? [[String: Any]] ?? []).compactMap { node -> (String, [[String: Any]])? in
        (node["id"] as? String).map { ($0, node["deps"] as? [[String: Any]] ?? []) }
    })
    /// The packages a package takes to be built and run: every edge but those for its tests alone.
    func dependencies(of id: String) -> [String] {
        (nodes[id] ?? []).filter { dependency in
            (dependency["dep_kinds"] as? [[String: Any]] ?? []).contains { $0["kind"] as? String != "dev" }
        }.compactMap { $0["pkg"] as? String }
    }
    guard let root = resolve["root"] as? String, nodes[root] != nil else { fail("Cargo's graph has no root package.") }
    let direct = dependencies(of: root)
    var includedIn: [String: [String]] = [:]
    for top in direct {
        guard let topID = packages[top] else { continue }
        var seen: Set<String> = [top], queue = [top]
        while let next = queue.popLast() {
            for id in dependencies(of: next) {
                guard !seen.contains(id) else { continue }
                seen.insert(id)
                queue.append(id)
            }
        }
        for id in seen.subtracting([top]).compactMap({ packages[$0] }) where !direct.compactMap({ packages[$0] }).contains(id) {
            includedIn[id, default: []].append(topID)
        }
    }
    let directIDs = Set(direct.compactMap { packages[$0] })
    for index in components.indices where components[index].kind == "package" {
        let id = components[index].id
        guard directIDs.contains(id) || includedIn[id] != nil else { fail("\(id) is in cargo-about's listing but not in Cargo's graph of the word index.") }
        components[index].includedIn = (includedIn[id] ?? []).sorted()
    }
    // A package listed under another is reached through it, so it is listed under those that
    // are listed themselves; one that comes only with packages not listed would be on no page.
    let listed = Set(components.map(\.id))
    for index in components.indices where !components[index].includedIn.isEmpty {
        let parents = components[index].includedIn
        components[index].includedIn = parents.filter(listed.contains)
        guard !components[index].includedIn.isEmpty else {
            fail("\(components[index].id) comes only with \(parents.joined(separator: ", ")), which cargo-about does not list: its notice would be on no page.")
        }
    }
}

// MARK: - The components of the bill of materials with licence files

// Two kinds of component have their licence texts in the repository: source files copied
// from other projects, in a folder of their own with the licence's text (evidence.occurrences
// names the folder); and models, which are installed beside the app and whose licences' texts
// are in ModelLicenses/. Each lists the files read (externalReferences of the type license,
// with their SHA-256) and, for each licence, the file with its text (licenses[].license.url).
// A file that no licence names is a notice. Each is named by the project it was made from
// (pedigree.ancestors), at the revision used. A model names the folder it is installed in
// (the property computer-history:model:folder).
let bom = json(argument("bom"))
for source in bom["components"] as? [[String: Any]] ?? [] {
    let references = (source["externalReferences"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "license" }
    guard !references.isEmpty else { continue }
    let locations = ((source["evidence"] as? [String: Any])?["occurrences"] as? [[String: Any]] ?? []).compactMap { $0["location"] as? String }
    let kind = source["type"] as? String == "machine-learning-model" ? "model" : "source"
    guard kind == "model" || !locations.isEmpty else { fail("bom.json does not say where the files of \(source["name"] as? String ?? "a component") are.") }
    let ancestor: [String: Any] = ((source["pedigree"] as? [String: Any])?["ancestors"] as? [[String: Any]])?.first ?? [:]
    let name = ancestor["name"] as? String ?? source["name"] as? String ?? ""
    let version = (ancestor["version"] as? String).map { String($0.prefix(7)) }
    let folder = (source["properties"] as? [[String: Any]] ?? []).first { $0["name"] as? String == "computer-history:model:folder" }?["value"] as? String
    if kind == "model", folder == nil { fail("bom.json does not say which folder \(name) is installed in.") }
    guard let version, !version.isEmpty else { fail("bom.json does not say which revision or version of \(name) is used.") }
    let listed = Set(references.compactMap { $0["url"] as? String })

    // Every licence file of a copied source's folder must have been read.
    for location in locations {
        let folder = repository.appending(path: location).resolvingSymlinksInPath()
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else {
            fail("the folder of \(name) was not found at \(folder.path).")
        }
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
        while let file = enumerator?.nextObject() as? URL {
            let fileName = file.lastPathComponent.lowercased()
            guard ["licence", "license", "copying", "notice"].contains(where: fileName.hasPrefix),
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let relative = location + file.resolvingSymlinksInPath().path.dropFirst(folder.path.count)
            guard listed.contains(relative) else { fail("\(name) has the licence file \(relative), which bom.json does not list. Read it and list it.") }
        }
    }

    let licensed = (source["licenses"] as? [[String: Any]] ?? []).compactMap { $0["license"] as? [String: Any] }
    var terms: [Term] = []
    var notice: [String] = []
    for reference in references {
        guard let path = reference["url"] as? String else { continue }
        let file = repository.appending(path: path).path
        guard FileManager.default.fileExists(atPath: file) else { fail("\(name) has no file \(path), which bom.json lists.") }
        let checksum = (reference["hashes"] as? [[String: Any]] ?? []).first { $0["alg"] as? String == "SHA-256" }?["content"] as? String
        guard checksum == sha256(ofFile: file) else { fail("\(name)'s \(path) is not the text that was read. Read it again and update its checksum in bom.json.") }
        guard let spdx = licensed.first(where: { $0["url"] as? String == path })?["id"] as? String else {
            notice.append(paragraphs(read(file).components(separatedBy: "\n")).joined(separator: "\n\n"))
            continue
        }
        guard accepted.contains(spdx) else { fail("\(name)'s \(path) is under \(spdx), which about.toml does not accept.") }
        let split = split(read(file), spdx: spdx, of: name)
        terms.append(Term(license: licenses.entry(spdx: spdx, terms: split.terms), copyright: split.copyright))
    }
    guard !terms.isEmpty else { fail("\(name) lists no file with its licence's text.") }
    let project = ancestor
    let homepage = (project["externalReferences"] as? [[String: Any]] ?? []).first { $0["type"] as? String == "vcs" }?["url"] as? String
    components.append(Component(
        id: "\(kind):\(source["bom-ref"] as? String ?? name)", name: name, version: version,
        kind: kind, summary: oneLine(source["description"] as? String), publisher: project["publisher"] as? String,
        homepage: homepage, offeredUnder: nil, authors: [], terms: merged(terms), notice: notice.isEmpty ? nil : notice.joined(separator: "\n\n"),
        folder: folder
    ))
}

// MARK: - The checks, and the file

components.sort { ($0.kind, $0.name.lowercased(), $0.version ?? "") < ($1.kind, $1.name.lowercased(), $1.version ?? "") }
var used: [String: Int] = [:]
for component in components {
    for term in component.terms { used[term.license, default: 0] += 1 }
    let texts = [component.name, component.summary, component.notice].compactMap(\.self) + component.terms.flatMap(\.copyright)
    for text in texts {
        if let field = placeholder(in: text) { fail("\(component.name)'s acknowledgment would show the template's \(field).") }
    }
}
for license in licenses.all {
    if let field = placeholder(in: license.text) { fail("a text of the \(license.name) would show the template's \(field). Find which package ships it and clarify its licence in about.toml.") }
    if license.text.contains("How to apply the Apache License") { fail("a text of the \(license.name) still holds its appendix.") }
}
let output = Output(
    licenses: licenses.all.sorted { (-(used[$0.id] ?? 0), $0.name) < (-(used[$1.id] ?? 0), $1.name) },
    components: components
)
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
do {
    try encoder.encode(output).write(to: URL(filePath: argument("output")))
} catch {
    fail("\(argument("output")) could not be written: \(error)")
}
