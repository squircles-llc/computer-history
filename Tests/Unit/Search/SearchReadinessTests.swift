import AppKit
import Testing
@testable import App

/// How far indexing has come: the counts read from a library, and what Settings says
/// about them. Images go to the preview folder when one is given
/// (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite(.temporaryFolder) struct SearchReadinessTests {
    @Test(.timeLimit(.minutes(1))) func theCountsComeFromTheLibrary() async throws {
        let directory = TemporaryFolder.current.appending(path: "SearchReadinessTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        for id in 1...3 {
            try await library.insert(FrameRecord(id: Int64(id), date: start.addingTimeInterval(Double(id)), chunkID: 1, chunkIndex: id - 1, windowSpanID: nil))
        }
        try await library.sealChunk(id: 1, frameCount: 3, byteCount: 10)
        for id in 1...2 {
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "Frame \(id)")]), forFrame: Int64(id))
            try await library.setTextState(.read, forFrame: Int64(id))
        }
        try await library.indexWords()

        let services = await AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "SearchReadinessTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: .test()
        )
        let progress = try await services.indexingProgress()
        #expect(progress.text == .init(done: 2, total: 3))
        #expect(progress.words == .init(done: 2, total: 2))
        // Without the models, nothing is indexed by meaning or for pictures, and that is said.
        #expect(progress.meaning == .checking && progress.pictures == .checking && progress.speech == .checking)
        #expect(services.missingSearchModels == [.meaning, .speech, .pictures, .ranking])

        // The pane in Settings shows them once it has read them itself: the whole, then each kind of work.
        let (pane, window) = settingsPane(.search, services: services)
        defer { window.close() }
        pane.viewWillAppear()
        // Two groups, each under a heading of what it holds.
        #expect(pane.groupViews.map(\.group.title) == ["Models", "Indexing", "People"])
        let status = try #require(pane.rowView("search.status.overall"))
        let group = try #require(pane.groupViews.first { $0.group.id == "search.status" })
        while status.progress?.isHidden != false, !Task.isCancelled { await Task.yield() }
        #expect(status.valueText == "Preparing recordings for search…" && !group.isHidden)
        #expect(pane.rowView("search.status.ranking")?.valueText == "Model Not Downloaded")
        let kinds = ["text", "speech", "words", "meaning", "pictures"].compactMap { pane.rowView("search.status.\($0)") }
        #expect(kinds.map(\.row.title) == ["Text on Screen", "Speech", "Search Index", "Similar Wording", "Picture Contents"])
        #expect(kinds.map(\.valueText) == ["1 picture left", "Model Not Downloaded", "Up to Date", "Model Not Downloaded", "Model Not Downloaded"])
        // The state in place of a title, and the bar under it across the row; no time is guessed.
        #expect(status.titleText == "Preparing recordings for search…" && status.controls == nil)
        #expect(status.progress?.isHidden == false && status.progress?.style == .bar && status.progress?.doubleValue == 2.0 / 3)
        pane.view.layoutSubtreeIfNeeded()
        let bar = try #require(status.progress)
        let barFrame = status.convert(bar.frame, from: bar.superview)
        // What is being done over the bar, and nothing under it: the kinds' rows say how much is left.
        #expect(barFrame.maxY <= status.titleFrame.minY && abs(barFrame.width - (status.bounds.width - 2 * SettingsRowView.inset)) <= 1)
        #expect(status.noteText.isEmpty)
        // Search finds the group, whether or not the row is there, and not the kinds' rows.
        let entries = SettingsCatalog(services: services).entries
        #expect(entries.contains { $0.destination.row == "search.status" } && !entries.contains { $0.destination.row?.hasPrefix("search.status.") == true })
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(pane.view, appearance: appearance, name: "settings-search-\(name)")
        }
        pane.viewDidDisappear()
    }

    @Test func rankingAloneKeepsTheStatusVisibleWithoutAProgressBar() async throws {
        let directory = TemporaryFolder.current.appending(path: "SearchReadinessTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let services = await AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "SearchReadinessTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: .test()
        )
        let controller = SettingsWindowController(services: services, apps: AppCatalog())
        defer { controller.close() }
        let pane = controller.pageController(.search)
        await pane.loaded()
        let group = try #require(pane.groupViews.first { $0.group.id == "search.status" })
        let count = IndexingProgress.Count(done: 1, total: 1)
        let progress = IndexingProgress(
            text: count, speech: .counted(count), words: count, meaning: .counted(count), pictures: .counted(count)
        )
        controller.catalog.readiness.take(progress, missing: [.ranking])
        let status = try #require(pane.rowView("search.status.overall"))
        #expect(!group.isHidden && !status.isHidden && status.progress == nil)
        #expect(status.valueText == "Model Not Downloaded")
        #expect(pane.rowView("search.status.ranking")?.valueText == status.valueText)
        controller.catalog.readiness.take(progress, missing: [])
        #expect(group.isHidden)
    }

    @Test(.timeLimit(.minutes(1))) func availabilityChangesBeforeASuspendedReadCanPublish() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let services = await AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: UUID().uuidString))),
            library: library, seeds: try await library.identifierSeeds(), system: .test()
        )
        let held = TestSuspension()
        defer { held.release() }
        let count = IndexingProgress.Count(done: 1, total: 1)
        let done = IndexingProgress(text: count, speech: .counted(count), words: count, meaning: .counted(count), pictures: .counted(count))
        var missing = Set<SearchReadiness.Kind>()
        let reader = SearchReadinessReader(clock: TestClock(), models: [services.rerankerModel], missingModels: { missing }) {
            await held.suspendOnce()
            return done
        }
        let reading = reader.start()
        try await held.waitForArrival(during: reading)
        reader.stop()
        reader.take(done)
        #expect(!reader.readiness.showsStatus)
        missing = [.ranking]
        NotificationCenter.default.post(name: .modelStateDidChange, object: services.rerankerModel)
        #expect(reader.readiness.value(of: .ranking) == "Model Not Downloaded")
        missing = []
        NotificationCenter.default.post(name: .modelStateDidChange, object: services.rerankerModel)
        #expect(reader.readiness == .checking)
        held.release()
        await reading.value
        #expect(reader.readiness == .checking)
        reader.take(done)
        reader.take(nil)
        #expect(reader.readiness == .checking)
        try await library.close()
    }

    @Test func onlyCountedWorkHasABarAndRefreshingDoesNotRestartIt() throws {
        var fraction: Double?
        let row = SettingsRowView(row: .init("progress", "Indexing", control: .progress { ("Preparing", fraction) }))
        #expect(row.progress == nil)
        fraction = 0.83
        row.refresh()
        let bar = try #require(row.progress)
        #expect(bar.doubleValue == 0.83)
        let column = try #require(bar.superview as? NSStackView)
        #expect(column.arrangedSubviews.last === bar)
        row.frame = NSRect(x: 0, y: 0, width: 400, height: row.fittingSize.height)
        row.layoutSubtreeIfNeeded()
        #expect(bar.frame.width == column.bounds.width && bar.frame.width > 0)
        fraction = 0.9
        row.refresh()
        #expect(row.progress === bar && bar.doubleValue == 0.9)
        fraction = nil
        row.refresh()
        #expect(row.progress == nil && bar.superview == nil)
        fraction = 0.72
        row.refresh()
        #expect(row.progress !== bar && row.progress?.doubleValue == 0.72)
    }

    @Test func openingTheSameIndexesAgainKeepsTheirLastCountUntilTheNextReading() {
        let count = IndexingProgress.Count(done: 7, total: 10)
        let working = IndexingProgress(text: count, speech: .checking, words: count, meaning: .checking, pictures: .checking)
        var missing = Set<SearchReadiness.Kind>()
        let reader = SearchReadinessReader(clock: TestClock(), missingModels: { missing }) { working }
        reader.take(working)
        reader.stop()
        reader.start()
        #expect(reader.readiness.fraction == 0.7)
        reader.stop()
        missing.insert(.pictures)
        reader.start()
        #expect(reader.readiness == SearchReadiness(nil, missing: missing))
        reader.stop()
    }

    @Test func theStatusSaysWhatTheUserCanSearch() throws {
        let working = IndexingProgress(
            text: .init(done: 25_100, total: 26_576), speech: .counted(.init(done: 12, total: 14)), words: .init(done: 9_812, total: 9_812),
            meaning: .counted(.init(done: 9_000, total: 9_812)), pictures: .checking
        )
        let readiness = SearchReadiness(working, missing: [.pictures, .ranking])
        #expect(readiness.value == "Preparing recordings for search…" && readiness.fraction != nil)
        #expect(SearchReadiness.Kind.allCases.map(readiness.value(of:)) == ["1,476 pictures left", "2 recordings left", "Up to Date", "812 passages left", "Model Not Downloaded", "Model Not Downloaded"])
        let done = IndexingProgress(
            text: .init(done: 26_576, total: 26_576), speech: .counted(.init(done: 14, total: 14)), words: .init(done: 9_812, total: 9_812),
            meaning: .counted(.init(done: 9_812, total: 9_812)), pictures: .counted(.init(done: 26_576, total: 26_576))
        )
        // Nothing left: the whole has no bar, and its row is not shown.
        #expect(SearchReadiness(done).fraction == nil)
        #expect(SearchReadiness.Kind.allCases.map(SearchReadiness(done).value(of:)) == Array(repeating: "Up to Date", count: 6))
        // What waits for a model is said in its own row.
        let lacking = SearchReadiness(done, missing: [.pictures])
        #expect(lacking.fraction == nil && lacking.value(of: .pictures) == "Model Not Downloaded")
        #expect(lacking.showsStatus && lacking.value == "Model Not Downloaded")
        let ranking = SearchReadiness(done, missing: [.ranking])
        #expect(ranking.showsStatus && ranking.value == "Model Not Downloaded" && ranking.value(of: .ranking) == ranking.value)
        #expect(!SearchReadiness(done).showsStatus && SearchReadiness(done).value == nil)
        // The index of words being made again, and a kind not counted yet.
        var rebuilding = done
        rebuilding.words = .init(done: 4_906, total: 9_812)
        rebuilding.meaning = .checking
        #expect(SearchReadiness(rebuilding).value(of: .words) == "50%" && SearchReadiness(rebuilding).value(of: .meaning) == "Checking…" && SearchReadiness(rebuilding).fraction != nil)
        // Before the first reading nothing is counted.
        #expect(SearchReadiness.checking.fraction == nil && SearchReadiness.checking.value(of: .text) == "Checking…")

        // The reader says a change once.
        let reader = SearchReadinessReader(clock: ContinuousClock()) { nil }
        @MainActor final class Count { var value = 0 }
        let count = Count()
        let observer = NotificationCenter.default.addObserver(forName: .searchReadinessDidChange, object: reader, queue: nil) { _ in MainActor.assumeIsolated { count.value += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }
        reader.take(working)
        reader.take(working)
        #expect(count.value == 1)
        reader.take(done)
        #expect(count.value == 2 && reader.readiness.fraction == nil)
    }
}
