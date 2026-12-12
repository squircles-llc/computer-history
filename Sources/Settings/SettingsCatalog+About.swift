import Foundation

extension SettingsCatalog {
    var about: SettingsPage {
        let s = strings, k = strings.words
        return SettingsPage(
            id: .about, title: s(.init("settings.about", defaultValue: "About", comment: "The name of the About pane of Settings, which shows the app’s version and opens its acknowledgments, in its sidebar and its window’s title.")),
            symbolName: "info.circle", section: .about,
            keywords: k(.init("version, build, copyright, acknowledgments, licenses, open source", comment: "Search words for the About pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                SettingsPage.Group(id: "about.header", content: .header { SettingsAboutView(strings: s) }),
                SettingsPage.Group(id: "about.links", content: .rows([
                    SettingsPage.Row(
                        "about.acknowledgments", s(Self.acknowledgmentsTitle),
                        keywords: k(.init("licenses, open source, credits, notices, models, packages", comment: "Search words for the acknowledgments in Settings: other words a user may type to find them. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                        control: .subpage(.acknowledgments)
                    ),
                ])),
            ]
        )
    }

    static let acknowledgmentsTitle = LocalizedStringResource("Acknowledgments", comment: "In Settings, About: the row that opens the acknowledgments of the open-source software and models in the app, and the title of that page.")
}
