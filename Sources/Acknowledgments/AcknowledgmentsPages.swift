import AppKit

/// The pages of the acknowledgments in Settings, About, as Settings declares its panes: the
/// list of the components the app takes, by kind, each a row that opens its page, and a
/// component's page, whose licence rows open each licence as the component's notice and whose
/// included packages, those that come with it, each open their own page.
enum AcknowledgmentsPages {
    /// Every component the app ships whose licence asks for a notice, in groups by kind.
    static func list(_ acknowledgments: Acknowledgments, strings s: SettingsStrings) -> SettingsPage {
        var intro = SettingsPage.Row("about.acknowledgments.intro", s(.init(
            "Portions of this software may utilize the following copyrighted material, the use of which is hereby acknowledged.",
            comment: "In Settings, About, Acknowledgments: the first words, as Apple’s apps open their acknowledgments."
        )))
        intro.isSearchable = false
        var groups = [SettingsPage.Group(id: "about.acknowledgments.intro", content: .rows([intro]))]
        for kind in Acknowledgments.Kind.allCases {
            let components = acknowledgments.taken.filter { $0.kind == kind }
            guard !components.isEmpty else { continue }
            groups.append(SettingsPage.Group(id: "about.acknowledgments.\(kind.rawValue)", title: title(of: kind, strings: s), content: .rows(components.map { component in
                row(for: component, in: acknowledgments, strings: s)
            })))
        }
        return SettingsPage(id: .about, title: s(SettingsCatalog.acknowledgmentsTitle), symbolName: "info.circle", section: .about, groups: groups)
    }

    /// The row of a component that opens its page: its name, with its version, its licences
    /// and how many packages come with it.
    static func row(for component: Acknowledgments.Component, in acknowledgments: Acknowledgments, strings s: SettingsStrings) -> SettingsPage.Row {
        let names = acknowledgments.licenses(of: component).map(\.name).formatted(.list(type: .and))
        let included = acknowledgments.included(in: component).count
        let includes = included == 0 ? nil : s(.init("Includes \(included) packages", comment: "In Settings, About, Acknowledgments: in the note under a component, how many software packages come with it, each with its own acknowledgment on the component’s page."))
        return SettingsPage.Row(
            "about.component.\(component.id)", component.name, note: LocalizedText.facts([component.version, names, includes].compactMap(\.self)),
            keywords: keywords(of: component, in: acknowledgments), control: .subpage(.component(component.id))
        )
    }

    static func title(of kind: Acknowledgments.Kind, strings s: SettingsStrings) -> String {
        switch kind {
        case .model: s(.init("acknowledgments.models", defaultValue: "Models", comment: "In Settings, About, Acknowledgments: the header of the machine learning models the app runs."))
        case .source: s(.init("Source Code", comment: "In Settings, About, Acknowledgments: the header of the source code copied into the app from other projects."))
        case .package: s(.init("Packages", comment: "In Settings, About, Acknowledgments: the header of the software packages the app is built with."))
        }
    }

    /// The words a component is found by besides its name: its licences, its publisher and
    /// its version.
    static func keywords(of component: Acknowledgments.Component, in acknowledgments: Acknowledgments) -> [String] {
        acknowledgments.licenses(of: component).flatMap { [$0.name, $0.spdx] } + [component.publisher, component.version].compactMap(\.self)
    }

    /// What a component is, where it comes from, its copyright, its notice and its licences.
    static func component(_ component: Acknowledgments.Component, in acknowledgments: Acknowledgments, strings s: SettingsStrings) -> SettingsPage {
        let id = "about.component.\(component.id)"
        var groups: [SettingsPage.Group] = []
        if let summary = component.summary {
            var row = SettingsPage.Row(id + ".summary", summary)
            row.isSearchable = false
            groups.append(SettingsPage.Group(id: id + ".summary", content: .rows([row])))
        }
        let kind = switch component.kind {
        case .model: s(.init("Model", comment: "In Settings, About, Acknowledgments: what a component is: a machine learning model the app runs."))
        case .source: s(.init("Source code", comment: "In Settings, About, Acknowledgments: what a component is: source code copied into the app from another project."))
        case .package: s(.init("Package", comment: "In Settings, About, Acknowledgments: what a component is: a software package the app is built with."))
        }
        var details = [SettingsPage.Row(id + ".kind", s(.init("Kind", comment: "In Settings, About, Acknowledgments: the title of the row of a component that says what it is: a model, source code or a package.")), control: .value { kind })]
        if let version = component.version {
            let title = component.kind == .package
                ? s(.init("Version", comment: "In Settings, About, Acknowledgments: the title of the row of a package that gives its version."))
                : s(.init("Revision", comment: "In Settings, About, Acknowledgments: the title of the row of a model or of copied source code that gives the revision of its project it was made from."))
            details.append(SettingsPage.Row(id + ".version", title, control: .value { version }))
        }
        if let publisher = component.publisher {
            details.append(SettingsPage.Row(id + ".publisher", s(.init("Publisher", comment: "In Settings, About, Acknowledgments: the title of the row of a component that names who publishes it.")), control: .value { publisher }))
        }
        if let homepage = component.homepage {
            details.append(SettingsPage.Row(id + ".website", s(.init("Website", comment: "In Settings, About, Acknowledgments: the title of the row of a component that links to its project’s website.")), control: .link(homepage)))
        }
        groups.append(SettingsPage.Group(id: id + ".details", content: .rows(details.map { var row = $0; row.isSearchable = false; return row })))
        func text(_ suffix: String, title: String, _ text: String) {
            var row = SettingsPage.Row(id + "." + suffix, text)
            row.isSearchable = false
            groups.append(SettingsPage.Group(id: id + "." + suffix, title: title, content: .rows([row])))
        }
        if !component.copyright.isEmpty {
            text("copyright", title: s(.init("Copyright", comment: "In Settings, About, Acknowledgments: the header of the copyright lines of a component.")), component.copyright.joined(separator: "\n"))
        }
        // Where a licence's text names no copyright holder, the authors the package names are
        // shown as its authors, not as a copyright line.
        if component.terms.contains(where: \.copyright.isEmpty), !component.authors.isEmpty {
            text("authors", title: s(.init("Authors", comment: "In Settings, About, Acknowledgments: the header of the authors of a component, shown when its license names no copyright holder.")), component.authors.formatted(.list(type: .and)))
        }
        if let notice = component.notice {
            text("notice", title: s(.init("Notice", comment: "In Settings, About, Acknowledgments: the header of the notice that a component asks to be passed on with it.")), notice)
        }
        let licenses = acknowledgments.licenses(of: component)
        groups.append(SettingsPage.Group(
            id: id + ".licenses",
            title: licenses.count == 1
                ? s(.init("License", comment: "In Settings, About, Acknowledgments: the header of the license a component is under."))
                : s(.init("Licenses", comment: "In Settings, About, Acknowledgments: the header of the licenses a component is under, when it is under more than one.")),
            footer: component.offeredUnder.map {
                s(.init("Offered under \($0).", comment: "In Settings, About, Acknowledgments: under the licenses of a component, the license expression its project offers it under when it offers a choice, such as MIT OR Apache-2.0."))
            },
            content: .rows(licenses.map {
                var row = SettingsPage.Row(id + ".license.\($0.id)", $0.name, control: .subpage(.license(component: component.id, license: $0.id)))
                row.isSearchable = false
                return row
            })
        ))
        let included = acknowledgments.included(in: component)
        if !included.isEmpty {
            groups.append(SettingsPage.Group(
                id: id + ".included",
                title: s(.init("Included Packages", comment: "In Settings, About, Acknowledgments: the header of the software packages that come with a component, each a row that opens its own acknowledgment.")),
                content: .rows(included.map { row(for: $0, in: acknowledgments, strings: s) })
            ))
        }
        return SettingsPage(id: .about, title: component.name, symbolName: "info.circle", section: .about, groups: groups)
    }
}
