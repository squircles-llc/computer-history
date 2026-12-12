import AppKit
import OSLog

/// What Settings holds: the panes, each as groups of rows, declared once. The window
/// shows them, search finds them, and a link from elsewhere in the app names a row by its
/// identifier here.
final class SettingsCatalog {
    /// The width of a pane's rows inside their group, for a view of the app's own in a row.
    static let rowContentWidth = SettingsWindowController.detailWidth - 2 * SettingsPageViewController.margin - 2 * SettingsRowView.inset

    let services: AppServices
    /// The words of the panes, and the language they are searched in.
    let strings: SettingsStrings
    private(set) var pages: [SettingsPage] = []
    /// Where the panes take the names and icons of apps from.
    let apps: AppCatalog
    /// The illustrations at the head of panes and groups.
    let examples: SettingsExamples
    /// How far the recordings are prepared for search, read while the Search pane is shown.
    let readiness: SearchReadinessReader

    init(services: AppServices, strings: SettingsStrings = .app, apps: AppCatalog = .shared) {
        self.services = services
        self.strings = strings
        self.apps = apps
        examples = SettingsExamples(apps: apps, motion: services.motion, strings: strings)
        readiness = SearchReadinessReader(
            clock: services.clock, models: [services.searchModel, services.transcriptionModel, services.pictureModel, services.rerankerModel],
            missingModels: { services.missingSearchModels }
        ) { try? await services.indexingProgress() }
        pages = [general, search, shortcuts, screen, appsAndWindows, audio, keyboardAndClicks, clipboard, nowPlaying, otherDevices, about]
    }

    /// The headings of the sidebar's sections.
    var headings: [SettingsPage.Section: String] {
        [
            .recording: strings(.init("settings.section.recording", defaultValue: "Recording", comment: "In the sidebar of the Settings window: the heading over the panes of what the app records, one for each source: the screen, apps and windows, audio, and so on.")),
            .about: LocalizedText.appName,
        ]
    }

    func page(_ id: SettingsPage.ID) -> SettingsPage {
        pages.first { $0.id == id }!
    }

    // MARK: - Search

    /// The panes and the rows declared in them, as entries of the search index.
    var entries: [SettingsSearchIndex.Entry] {
        places.flatMap { page, subpage in
            // A page that a row opens is found by that row.
            (subpage == nil ? [SettingsSearchIndex.Entry(destination: SettingsDestination(page.id), title: page.title, keywords: page.keywords, page: page.title)] : [])
                + page.groups.flatMap { group -> [SettingsSearchIndex.Entry] in
                    let own = group.keywords.flatMap { keywords in
                        group.title.map { SettingsSearchIndex.Entry(destination: SettingsDestination(page.id, row: group.id, subpage: subpage), title: $0, keywords: keywords, page: place(of: page, subpage: subpage).page) }
                    }
                    return [own].compactMap { $0 } + group.content.declaredRows.compactMap { entry(for: $0, in: group, of: page, subpage: subpage) }
                }
        }
    }

    /// The panes, and the pages of Settings' own that their rows open.
    private var places: [(page: SettingsPage, subpage: SettingsSubpage?)] {
        var places: [(page: SettingsPage, subpage: SettingsSubpage?)] = pages.map { ($0, nil) } + [(devices, .devices), (audioNotSuggested, .audioNotSuggested)]
        if let acknowledgments {
            places.append((AcknowledgmentsPages.list(acknowledgments, strings: strings), .acknowledgments))
            // The packages that come with a component are found on its page.
            for component in acknowledgments.taken where !acknowledgments.included(in: component).isEmpty {
                places.append((AcknowledgmentsPages.component(component, in: acknowledgments, strings: strings), .component(component.id)))
            }
        }
        return places
    }

    /// The acknowledgments of what the app holds now: the models installed are acknowledged,
    /// and those not installed are not.
    var acknowledgments: Acknowledgments? {
        bundledAcknowledgments?.holding(installedModels: installedModels)
    }

    /// The folders of the models installed now.
    var installedModels: Set<String> {
        let models = [services.searchModel, services.pictureModel, services.rerankerModel, services.transcriptionModel]
        return Set(models.filter { $0.state == .installed }.map(\.package.identifier))
    }

    /// The acknowledgments in the app's resources, read when first asked for.
    private lazy var bundledAcknowledgments: Acknowledgments? = {
        do {
            return try Acknowledgments.load()
        } catch {
            Logger(subsystem: "Settings", category: "SettingsCatalog").fault("The acknowledgments could not be read: \(String(describing: error), privacy: .public)")
            return nil
        }
    }()

    /// A page that a row opens, as Settings declares it; `nil` for one that is not a
    /// declared page, or not there.
    func page(_ subpage: SettingsSubpage) -> SettingsPage? {
        switch subpage {
        case .devices: devices
        case .audioNotSuggested: audioNotSuggested
        case .acknowledgments: acknowledgments.map { AcknowledgmentsPages.list($0, strings: strings) }
        case .component(let id): acknowledgments.flatMap { all in all.component(id).map { AcknowledgmentsPages.component($0, in: all, strings: strings) } }
        case .license: nil
        }
    }

    /// The rows that come from data, read now: the apps, the devices.
    func loadedEntries() async -> [SettingsSearchIndex.Entry] {
        var entries: [SettingsSearchIndex.Entry] = []
        for (page, subpage) in places {
            for group in page.groups {
                switch group.content {
                case .rows, .header:
                    break
                case .loaded(let read):
                    entries += await read({}).compactMap { entry(for: $0, in: group, of: page, subpage: subpage) }
                case .apps(let list, _):
                    let chosen = list.chosen()
                    entries += chosen.map {
                        SettingsSearchIndex.Entry(
                            destination: SettingsDestination(page.id, row: list.rowPrefix + $0, subpage: subpage), title: list.icons.name(for: $0), keywords: [$0],
                            group: place(of: page, subpage: subpage, group: list.title ?? group.title).group, page: place(of: page, subpage: subpage).page
                        )
                    }
                    // An app that is not on the list is found too, as the command that adds it: the
                    // sheet opens with the app selected.
                    guard let addTitle = list.addTitle else { break }
                    let applications = await list.icons.applications()
                    entries += list.additions(applications).accepted.map {
                        SettingsSearchIndex.Entry(
                            destination: SettingsDestination(page.id, row: list.addRowID($0.bundleID), subpage: subpage), title: addTitle($0.name), keywords: [$0.name, $0.bundleID],
                            group: place(of: page, subpage: subpage, group: list.title ?? group.title).group, page: place(of: page, subpage: subpage).page
                        )
                    }
                }
            }
        }
        return entries
    }

    /// A row as search finds it: by its search title when it has one, its label then among
    /// what else is said of it. `nil` for a row that only informs.
    private func entry(for row: SettingsPage.Row, in group: SettingsPage.Group, of page: SettingsPage, subpage: SettingsSubpage? = nil) -> SettingsSearchIndex.Entry? {
        guard row.isSearchable else { return nil }
        let place = place(of: page, subpage: subpage, group: group.title)
        return SettingsSearchIndex.Entry(
            destination: SettingsDestination(page.id, row: row.id, subpage: subpage), title: row.searchTitle ?? row.title, keywords: row.keywords, group: place.group,
            page: place.page,
            note: [row.searchTitle == nil || row.isCode ? nil : row.title, row.note(), group.description, group.footer].compactMap { $0 }.joined(separator: "\n")
        )
    }

    /// Where a search result is, as the user goes there: a pane's row is in the pane and its
    /// group; a row of a page that a row opens is in that pane, then that page.
    private func place(of page: SettingsPage, subpage: SettingsSubpage?, group: String? = nil) -> (page: String, group: String?) {
        guard let subpage else { return (page.title, group) }
        return (self.page(subpage.page).title, page.title)
    }
}
