import AppKit

extension SettingsCatalog {
    var search: SettingsPage {
        let services = services, readiness = readiness
        let s = strings, k = strings.words
        let models: [(id: String, title: String, store: ModelStore, wording: ModelStatusView.Wording, keywords: [String])] = [
            (
                "search.searchModel", s(.init("Search Model", comment: "The name of the search model, which finds text by meaning: its row in Settings.")), services.searchModel, .search,
                k(.init("model, download, meaning, semantic, similar, AI", comment: "Search words for the search model in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
            ),
            (
                "search.pictureModel", s(.init("Picture Model", comment: "In Settings, Search: the name of the model that finds pictures by what they show.")), services.pictureModel, .pictures,
                k(.init("model, download, image, photo, visual, AI", comment: "Search words for the picture model in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
            ),
            (
                "search.rankingModel", s(.init("Ranking Model", comment: "In Settings, Search: the name of the model that puts the best results first.")), services.rerankerModel, .ranking,
                k(.init("model, download, order, relevance, best, AI", comment: "Search words for the ranking model in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
            ),
            (
                "search.transcriptionModel", s(.init("Transcription Model", comment: "In Settings, Search: the name of the model that writes down what was said in recorded audio.")), services.transcriptionModel, .transcription,
                k(.init("model, download, speech, audio, voice, transcript, said, AI", comment: "Search words for the transcription model in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
            ),
        ]
        // Keep the kinds together as counts and model availability change.
        var status = SettingsPage.Row(
            "search.status.overall", s(.init("Status", comment: "In Settings, Search: the name, in search results, of the row that shows how far the recordings are prepared for search. The row itself shows its state in place of this name.")),
            control: .progress { (readiness.readiness.value ?? "", readiness.readiness.fraction) }
        )
        let showsStatus = { readiness.readiness.showsStatus }
        status.isShown = showsStatus
        // Search finds the group, not its rows.
        status.isSearchable = false
        let kinds: [(SearchReadiness.Kind, String)] = [
            (.text, s(.init("Text on Screen", comment: "In Settings, Search: a kind of work that prepares recordings for search: reading the text in pictures of the screen. Beside it is how much is left."))),
            (.speech, s(.init("Speech", comment: "In Settings, Search: a kind of work that prepares recordings for search: writing down what was said in recorded audio. Beside it is how much is left."))),
            (.words, s(.init("Search Index", comment: "In Settings, Search: a kind of work that prepares recordings for search: the index of the words of all recorded text. Beside it is how much is left."))),
            (.meaning, s(.init("Similar Wording", comment: "In Settings, Search: a kind of work that prepares recordings for search: preparing text so that search finds text with a similar meaning. Beside it is how much is left."))),
            (.pictures, s(.init("Picture Contents", comment: "In Settings, Search: a kind of work that prepares recordings for search: looking at pictures of the screen for what they show. Beside it is how much is left."))),
            (.ranking, s(.init("Result Ranking", comment: "In Settings, Search: the status of the model that puts the most relevant search results first."))),
        ]
        let work = kinds.map { kind, title in
            var row = SettingsPage.Row("search.status.\(kind.rawValue)", title, control: .state { SettingsPage.State(value: readiness.readiness.value(of: kind)) })
            row.isShown = showsStatus
            // Search finds the status as one place.
            row.isSearchable = false
            return row
        }
        return SettingsPage(id: .search, title: s(.init("settings.search", defaultValue: "Search", comment: "The name of the Search pane of Settings, which holds the models search uses and how far the recordings are prepared, in its sidebar and its window’s title.")),
            symbolName: "magnifyingglass", keywords: k(.init("models, indexing, find", comment: "Search words for the Search pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")), groups: [
                SettingsPage.Group(id: "search.models", title: s(.init("Models", comment: "In Settings, Search: the title of the group of the models that search can download.")), content: .rows(models.map { Self.modelRow($0.id, $0.title, store: $0.store, wording: $0.wording, keywords: $0.keywords, ask: services.settingsSystem.ask, strings: s) })),
                SettingsPage.Group(
                    id: "search.status", title: s(.init("Indexing", comment: "In Settings, Search: the title of the group that says how far the recordings are prepared for search: the overall status while there is work, then each kind of work.")), content: .rows([status] + work),
                    keywords: k(.init("indexing, progress, preparing, ready", comment: "Search words for the search status in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
                ),
                SettingsPage.Group(
                    id: "search.people", title: s(.init("settings.people", defaultValue: "People", comment: "In Settings, Search: the title of the group about how the app recognizes people in recordings.")),
                    description: s(.init(
                        "\(LocalizedText.appName) recognizes people in recordings by your contacts: in window titles and messages on this Mac, and in activity from your other devices.",
                        comment: "In Settings, Search: the line under the title People, over the Contacts permission. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."
                    )),
                    preview: examples.people, content: .rows([permissionRow(.contacts, id: "search.people.\(Permission.contacts.rawValue)")]),
                    keywords: k(.init("people, contacts, names, person, messages", comment: "Search words for the People group of Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
                ),
            ],
            refreshes: models.map { (.modelStateDidChange, $0.store) } + [(.searchReadinessDidChange, readiness), (.permissionsDidChange, services.permissions)],
            willAppear: { readiness.start(); services.permissions.check() }, didDisappear: { readiness.stop() }
        )
    }

    /// The button that asks whether to delete what its row names.
    private static let deleteTitle = LocalizedStringResource("Delete…", comment: "In Settings: a button that asks whether to delete what its row names, then deletes it.")

    /// A model's row: what search does with it or lacks without it, its size, how far its
    /// download has come, and the button for what can be done with it now.
    static func modelRow(
        _ id: String, _ title: String, store: ModelStore, wording: ModelStatusView.Wording, keywords: [String] = [], ask: @escaping SettingsSystem.Ask = SettingsSystem.sheet,
        strings s: SettingsStrings = .app
    ) -> SettingsPage.Row {
        let download = ByteCountFormatter.string(fromByteCount: store.package.byteCount, countStyle: .file)
        // What deleting the model gives back.
        let installed = ByteCountFormatter.string(fromByteCount: store.package.unpackedByteCount, countStyle: .file)
        let cancel = SettingsPage.Action(title: s(.cancel)) { _ in store.cancelDownload() }
        let failed = s(.init("Download Failed", comment: "In Settings, Search: what the warning symbol beside a model stands for, read by VoiceOver and shown as its help tag when the model’s download failed. A click on the symbol tells why."))
        let paused = s(.init("settings.model.paused", defaultValue: "Download Paused", comment: "In Settings, Search: what the grey circle beside a model stands for, read by VoiceOver and shown as its help tag while the model’s download waits. A click on the circle tells why."))
        let row = SettingsPage.Row(
            id, title,
            // What the model adds; why a download failed or waits is in the popover of its status.
            note: wording.purpose,
            keywords: keywords,
            control: .state {
                switch store.state {
                case .notDownloaded:
                    if let error = store.lastError {
                        SettingsPage.State(
                            showsWarning: true, reason: SettingsPage.Reason(label: failed, text: ModelStatusView.shortMessage(for: error)),
                            actions: [SettingsPage.Action(title: s(.init("Try Again", comment: "In Settings, Search: the button that downloads a model again after its download failed."))) { _ in store.download() }]
                        )
                    } else {
                        SettingsPage.State(value: download, actions: [SettingsPage.Action(title: ModelStatusView.downloadTitle) { _ in store.download() }])
                    }
                case .downloading(0):
                    // Before the first byte: a spinner where the ring will be, and Cancel already.
                    SettingsPage.State(progress: .spinning(label: s(.init("settings.model.starting", defaultValue: "Starting Download", comment: "In Settings, Search: what VoiceOver reads for the spinner beside a model while its download starts and nothing has arrived yet."))), actions: [cancel])
                case .downloading(let fraction):
                    SettingsPage.State(progress: .circle(fraction), actions: [cancel])
                case .waiting(let fraction, let wait):
                    SettingsPage.State(
                        progress: .paused(fraction),
                        reason: SettingsPage.Reason(label: paused, text: {
                            switch wait {
                            case .constrainedNetwork: s(.init("Paused for Low Data Mode.", comment: "In Settings, Search: in the popover of a model’s grey circle, while its download waits because the network is in Low Data Mode. Write Low Data Mode as System Settings, Network, names the switch in your language, in that form."))
                            case .expensiveNetwork: s(.init("Paused to save cellular data.", comment: "In Settings, Search: in the popover of a model’s grey circle, while its download waits because the network is a cellular one."))
                            case .network, .retry: s(.init("Waiting for the network.", comment: "In Settings, Search: in the popover of a model’s grey circle, while its download waits for the network."))
                            }
                        }()),
                        actions: (wait == .constrainedNetwork || wait == .expensiveNetwork ? [SettingsPage.Action(title: ModelStatusView.resumeTitle) { _ in store.resume() }] : []) + [cancel]
                    )
                case .installing:
                    // The spinner, and the button the ready model will have, dimmed: nothing moves when it is ready.
                    SettingsPage.State(
                        progress: .spinning(label: s(.init("settings.model.preparing", defaultValue: "Preparing", comment: "In Settings, Search: what VoiceOver reads for the spinner beside a model while the downloaded model is made ready."))),
                        actions: [delete(store, wording: wording, ask: ask, strings: s, isEnabled: false)]
                    )
                case .installed:
                    SettingsPage.State(value: installed, actions: [delete(store, wording: wording, ask: ask, strings: s, isEnabled: true)])
                }
            }
        )
        return row
    }

    /// The button that asks whether to delete a model.
    private static func delete(_ store: ModelStore, wording: ModelStatusView.Wording, ask: @escaping SettingsSystem.Ask, strings s: SettingsStrings, isEnabled: Bool) -> SettingsPage.Action {
        SettingsPage.Action(title: s(deleteTitle), isDestructive: true, isEnabled: isEnabled) { view in
            delete(store, wording: wording, ask: ask, strings: s, from: view)
        }
    }

    private static func delete(_ store: ModelStore, wording: ModelStatusView.Wording, ask: @escaping SettingsSystem.Ask, strings s: SettingsStrings, from view: NSView) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = wording.deleteQuestion
        alert.informativeText = s(.init("You can download it again later.", comment: "In Settings, Search: the text of the alert shown before a downloaded model is deleted."))
        alert.addButton(withTitle: wording.deleteTitle)
        alert.addButton(withTitle: s(.cancel))
        alert.buttons.first?.hasDestructiveAction = true
        Task { if await ask(alert, window) == .alertFirstButtonReturn { store.delete() } }
    }
}
