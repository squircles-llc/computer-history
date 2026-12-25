import AppKit
import Synchronization
import Testing
@testable import App

@Suite(.temporaryFolder) @MainActor struct AppCatalogTests {
    /// A library with windows of the apps in `windows` and a notification of each app in
    /// `reported`, as macOS reports the apps of the user's other devices.
    private func makeLibrary(windows: [String], reported: [String] = []) async throws -> Library {
        let directory = TemporaryFolder.current.appending(path: "LibraryTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        for (index, bundleID) in windows.enumerated() {
            try await library.insert(frontWindow(
                id: Int64(index + 1), bundleID: bundleID, appName: "Recorded \(bundleID)", windowTitle: nil, url: nil, displayID: 1,
                startDate: Date(timeIntervalSince1970: 0), endDate: Date(timeIntervalSince1970: 10)
            ))
        }
        let device = try await library.deviceID(identifier: "PHONE", model: "iPhone1,1")
        for (index, bundleID) in reported.enumerated() {
            try await library.insert(EventRecord(
                kind: EventRecord.notificationKind, deviceID: device, date: Date(timeIntervalSince1970: 5), identifier: "\(index)",
                value: #"{"bundleID":"\#(bundleID)","usageType":1}"#, source: "test"
            ))
        }
        return library
    }

    /// A square of one color, `side` pixels, as PNG data.
    private func square(red: Double, green: Double, blue: Double, side: Int = 8) throws -> Data {
        // Drawn in sRGB like the app's own icons: `NSBitmapImageRep.setColor(_:atX:y:)` with a system
        // color such as `.red` logs "Unrecognized colorspace number -1" for every pixel.
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let image = try #require(context.makeImage())
        return try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }

    /// An app as the system would show it, drawn in one color.
    private func systemApplication(_ name: String, red: Double, green: Double, blue: Double) throws -> AppCatalog.SystemApplication {
        let icon = try #require(NSImage(data: try square(red: red, green: green, blue: blue, side: 64)))
        return AppCatalog.SystemApplication(name: name, icon: icon, defaultIcon: nil)
    }

    private func sources(
        installed: [String: AppCatalog.SystemApplication] = [:], otherDevices: [String: AppCatalog.SystemApplication] = [:],
        store: (@MainActor @Sendable (Library) -> AppStoreLookup?)? = nil
    ) -> AppCatalog.Sources {
        AppCatalog.Sources(
            installed: { installed[$0.lowercased()] }, otherDevices: { otherDevices[$0.lowercased()] }, store: store ?? { _ in nil },
            installedApplications: { [] }, runningApplications: { [] }, applicationAt: { _ in nil }, systemIcon: { _, _ in nil }
        )
    }

    @Test func missingAndEmptyNamesLeaveTheBundleIdentifier() async throws {
        let library = try await makeLibrary(windows: ["com.example.null", "com.example.blank", "com.example.store"])
        try await library.commit()
        let database = try SQLiteDatabase(url: library.location.databaseURL)
        try database.execute("""
            UPDATE span SET value = json_set(value, '$.applicationName', CASE WHEN id = 1 THEN NULL ELSE '' END)
            WHERE kind = 'window';
            INSERT INTO storeApplication (bundleID, storefront, askedDate, expiryDate, name)
            VALUES ('com.example.blank', 'us', 0, 1, ''), ('com.example.store', 'us', 0, 1, 'Store Name');
            """)
        try await library.save(ApplicationAppearance(name: "", icon: square(red: 1, green: 0, blue: 0), red: 1, green: 0, blue: 0), forApplication: "com.example.blank")
        #expect(try await library.applications().allSatisfy { $0.name == nil })
        #expect(try await library.applicationAppearances()["com.example.blank"]?.name == nil)
        let catalog = AppCatalog()
        await catalog.restore(from: library, sources: sources())
        #expect(catalog.name(for: "com.example.null") == "com.example.null")
        #expect(catalog.name(for: "com.example.blank") == "com.example.blank")
        #expect(catalog.name(for: "com.example.store") == "Store Name")
        #expect(await catalog.applications().allSatisfy { !$0.name.isEmpty })
        #expect(AppCatalog.Application(bundleID: "com.example.installed", name: "").name == "com.example.installed")
        #expect(AppCatalog.Sources.name(localized: "", display: "  ", bundle: "Editor", fallback: "File") == "Editor")
        let moment = try await library.moment(at: Date(timeIntervalSince1970: 5))
        #expect(moment.windows.count == 3 && moment.windows.allSatisfy { $0.value.applicationName == $0.value.bundleID })
        let details = MomentDescription(moment)
        // The header names the app by its identifier, so Details gives the identifier once.
        #expect(details.details.contains { $0.label == "App" && $0.isIdentifier && $0.value.hasPrefix("com.example.") && $0.detail == nil })
        let tools = AgentTools(
            library: library, spelling: .none, people: PeopleDirectory(library: library, contacts: .empty, mayReadContacts: { false }),
            semanticIndex: nil, pictureSearch: nil, reranker: nil, imageProvider: FrameImageProvider(location: library.location, clock: TestClock()),
            exclusions: AgentExclusions()
        )
        let timeline = try await tools.timeline([
            "from": .string(LibraryLink.format(Date(timeIntervalSince1970: -1))),
            "to": .string(LibraryLink.format(Date(timeIntervalSince1970: 11))),
        ])
        let items = try #require(timeline["items"]?.array)
        #expect(items.count == 3 && items.allSatisfy { $0["app"]?.string == $0["bundleID"]?.string })
        try await library.deleteAll().requireComplete()
        NotificationCenter.default.post(name: .libraryDidDeleteRecordings, object: library)
        await catalog.settled()
        #expect(catalog.name(for: "com.example.store") == "com.example.store")
        #expect(await catalog.applications().isEmpty)
    }

    /// An illustration is built once, so it has its apps' names at once, also from a slow
    /// answer; an app that does not answer holds it up for a moment, once.
    @Test(.timeLimit(.minutes(1))) func anIllustrationWaitsForItsAppsForAMoment() async throws {
        let library = try await makeLibrary(windows: [], reported: [])
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let shown = try systemApplication("Installed", red: 1, green: 0, blue: 0)
        var given = sources()
        given.installed = { bundleID in
            if bundleID == "com.example.stuck" { release.wait() } else { Thread.sleep(forTimeInterval: 0.02) }
            return shown
        }
        let catalog = AppCatalog()
        await catalog.restore(from: library, sources: given)
        let illustration = catalog.installedOnly()
        #expect(illustration.name(for: "com.example.installed") == "Installed")
        let start = ContinuousClock.now
        #expect(illustration.name(for: "com.example.stuck") == "com.example.stuck")
        #expect(illustration.name(for: "com.example.stuck") == "com.example.stuck")
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    /// An installed app and an app of another device are shown as the system shows them,
    /// and their look ends up in the library with their names, but only for apps that have
    /// records, in the letter case of the records.
    @Test(.timeLimit(.minutes(1))) func theLookOfAnAppTheSystemShowsIsSaved() async throws {
        let library = try await makeLibrary(windows: ["com.example.installed"], reported: ["com.example.Phone"])
        let catalog = AppCatalog()
        await catalog.restore(from: library, sources: sources(
            installed: ["com.example.installed": try systemApplication("Installed", red: 1, green: 0, blue: 0),
                        "com.example.unrecorded": try systemApplication("Unrecorded", red: 0, green: 1, blue: 0)],
            otherDevices: ["com.example.phone": try systemApplication("Phone", red: 0, green: 0, blue: 1)]
        ))
        // The system is asked apart; the names come once it answers.
        _ = catalog.name(for: "com.example.unrecorded")
        await catalog.settled()
        #expect(catalog.name(for: "com.example.phone") == "Phone")
        #expect(catalog.name(for: "com.example.unrecorded") == "Unrecorded")

        let saved = try await library.applicationAppearances()
        #expect(Set(saved.keys) == ["com.example.installed", "com.example.Phone"])
        #expect(saved["com.example.Phone"]?.name == "Phone")
        let installed = try #require(saved["com.example.installed"])
        #expect(installed.name == "Installed")
        #expect(NSBitmapImageRep(data: installed.icon)?.pixelsWide == 128)
        let color = try #require(catalog.color(for: "com.example.installed").usingColorSpace(.sRGB))
        #expect(abs(color.redComponent - installed.red) < 0.001 && abs(color.blueComponent - installed.blue) < 0.001)

        // Once the apps are gone, they are shown as they were last seen.
        let again = AppCatalog()
        await again.restore(from: library, sources: .none)
        #expect(again.name(for: "com.example.phone") == "Phone")
        #expect(again.icon(for: "com.example.installed").representations.first?.pixelsWide == 128)
        await again.settled()
        #expect(try await library.applicationAppearances() == saved)
    }

    /// An app the system does not know is shown by the look saved for it; else by the name
    /// this Mac recorded; else as Apple's lookup lists it; else by its identifier, with the
    /// generic app icon.
    @Test(.timeLimit(.minutes(1))) func anAppTheSystemDoesNotKnowIsShownByWhatTheLibraryHolds() async throws {
        let library = try await makeLibrary(windows: ["com.example.gone", "com.example.window"], reported: ["com.example.listed", "com.example.unknown"])
        try await library.save(
            ApplicationAppearance(icon: try square(red: 1, green: 0, blue: 0), red: 0.9, green: 0.2, blue: 0.1), forApplication: "com.example.gone"
        )
        let artwork = try square(red: 0, green: 0, blue: 1, side: 512)
        let future = Date().addingTimeInterval(3600)
        try await library.save([
            StoreApplicationRecord(
                bundleID: "com.example.listed", storefront: "us", askedDate: Date(), expiryDate: future,
                listing: .init(storeID: 1, name: "Listed", seller: "Seller", artworkURL: nil, artwork: artwork)
            ),
            StoreApplicationRecord(
                bundleID: "com.example.window", storefront: "us", askedDate: Date(), expiryDate: future,
                listing: .init(storeID: 2, name: "Window: The App", seller: nil, artworkURL: nil, artwork: nil)
            ),
        ])
        let catalog = AppCatalog()
        await catalog.restore(from: library, sources: .none)

        let color = try #require(catalog.color(for: "com.example.gone").usingColorSpace(.sRGB))
        #expect(abs(color.redComponent - 0.9) < 0.001 && abs(color.greenComponent - 0.2) < 0.001)
        #expect(catalog.icon(for: "com.example.gone").representations.first?.pixelsWide == 8)
        // A look saved before names were has the name its windows were recorded under.
        #expect(catalog.name(for: "com.example.gone") == "Recorded com.example.gone")
        #expect(catalog.name(for: "com.example.window") == "Recorded com.example.window")

        #expect(catalog.name(for: "com.example.listed") == "Listed")
        let icon = try #require(catalog.icon(for: "com.example.listed").cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(icon.width == 128)
        // The artwork has the icon shape: its corners are clear, its middle is the artwork.
        let pixels = try #require(NSBitmapImageRep(cgImage: icon).colorAt(x: 2, y: 2))
        #expect(pixels.alphaComponent == 0)
        #expect(try #require(NSBitmapImageRep(cgImage: icon).colorAt(x: 64, y: 64)?.usingColorSpace(.sRGB)).blueComponent > 0.99)

        #expect(catalog.name(for: "com.example.unknown") == "com.example.unknown")
        #expect(catalog.icon(for: "com.example.unknown").representations.count > 1)
    }

    /// Apple's lookup is asked about every recorded app that nothing else knows, all in one
    /// request, and the apps it lists change their look, which is announced.
    @Test(.timeLimit(.minutes(1))) func appleIsAskedAboutAppsNothingElseKnows() async throws {
        let server = try await TestHTTPServer()
        defer { server.stop() }
        server.setFile(
            AppStoreLookupTests.answer([("com.example.Listed", "Listed", "art/listed.jpg")], server: server), at: "lookup",
            headers: ["Cache-Control": "max-age=86400"]
        )
        server.setFile(try square(red: 0, green: 1, blue: 0, side: 512), at: "art/listed.jpg")
        let library = try await makeLibrary(
            windows: ["com.example.installed"], reported: ["com.example.listed", "com.example.unknown", "com.example.phone"]
        )
        let catalog = AppCatalog()
        let announced = NotificationCenter.default.notifications(named: AppCatalog.didChangeNotification, object: catalog).map {
            $0.userInfo?[AppCatalog.bundleIDsKey] as? [String] ?? []
        }
        await catalog.restore(from: library, sources: sources(
            installed: ["com.example.installed": try systemApplication("Installed", red: 1, green: 0, blue: 0)],
            otherDevices: ["com.example.phone": try systemApplication("Phone", red: 0, green: 0, blue: 1)],
            store: { AppStoreLookup(library: $0, service: AppStoreLookupTests.service(server, now: { Date() })) }
        ))

        // The apps the system knows are announced as it answers; then Apple's.
        var iterator = announced.makeAsyncIterator()
        var changed: [String]?
        repeat { changed = await iterator.next() } while changed.map({ !$0.contains("com.example.listed") }) ?? false
        #expect(changed == ["com.example.listed"])
        #expect(server.requests.first?.path == "lookup?bundleId=com.example.listed,com.example.unknown&country=us")
        #expect(catalog.name(for: "com.example.listed") == "Listed")
        #expect(catalog.name(for: "com.example.unknown") == "com.example.unknown")
        #expect(Set(try await library.storeApplications().keys) == ["com.example.listed", "com.example.unknown"])
        let green = try #require(catalog.color(for: "com.example.listed").usingColorSpace(.sRGB))
        #expect(green.greenComponent > green.redComponent && green.greenComponent > green.blueComponent)
    }

    /// A look is kept for as long as the app has records, and a changed one replaces it; so
    /// is what Apple's lookup said of it.
    @Test(.timeLimit(.minutes(1))) func whatIsKeptOfAnAppFollowsTheRecords() async throws {
        let library = try await makeLibrary(windows: ["com.example.gone"], reported: ["com.example.Phone"])
        let first = ApplicationAppearance(name: "Gone", icon: try square(red: 1, green: 0, blue: 0), red: 0.9, green: 0.2, blue: 0.1)
        try await library.save(first, forApplication: "com.example.gone")
        try await library.save(first, forApplication: "com.example.Phone")
        try await library.save(first, forApplication: "com.example.never-recorded")
        #expect(try await library.applicationAppearances() == ["com.example.gone": first, "com.example.Phone": first])

        let second = ApplicationAppearance(name: "Gone", icon: try square(red: 1, green: 0, blue: 0), red: 0.1, green: 0.2, blue: 0.9)
        try await library.save(second, forApplication: "com.example.gone")
        #expect(try await library.applicationAppearances()["com.example.gone"] == second)
        try await library.save([StoreApplicationRecord(
            bundleID: "com.example.phone", storefront: "us", askedDate: Date(), expiryDate: Date(), listing: nil
        )])

        // Once the records are older than what is kept, they go, and the looks with them.
        let deletion = await library.purge(before: Date(timeIntervalSince1970: 100))
        try deletion.requireComplete()
        #expect(try await library.applicationAppearances().isEmpty)
        #expect(try await library.storeApplications().isEmpty)
    }
    /// The system's look up of an app can wait without end, for a bundle on a volume that
    /// waits for the user's answer. Nothing waits for it: the catalog restores, shows the app
    /// as the library knows it, draws its icon, and shows the other apps as the system does;
    /// the app is asked once, and shown as the system does when the answer comes at last.
    @Test(.timeLimit(.minutes(1))) func anAppTheSystemNeverAnswersAboutHoldsNothingUp() async throws {
        let library = try await makeLibrary(windows: ["com.example.stuck", "com.example.installed"])
        let gate = Gate()
        defer { gate.open() }
        let installed = try systemApplication("Installed", red: 1, green: 0, blue: 0)
        let stuck = try systemApplication("Stuck", red: 0, green: 1, blue: 0)
        let catalog = AppCatalog()
        let start = ContinuousClock.now
        await catalog.restore(from: library, sources: AppCatalog.Sources(
            installed: { bundleID in
                guard bundleID.lowercased() == "com.example.stuck" else { return bundleID.lowercased() == "com.example.installed" ? installed : nil }
                gate.wait()
                return stuck
            },
            otherDevices: { _ in nil }, store: { _ in nil }, installedApplications: { [] }, runningApplications: { [] }, applicationAt: { _ in nil },
            systemIcon: { bundleID, _ in
                guard bundleID.lowercased() == "com.example.stuck" else { return nil }
                gate.wait()
                return nil
            }
        ))
        #expect(catalog.name(for: "com.example.stuck") == "Recorded com.example.stuck")
        #expect(catalog.icon(for: "com.example.stuck").representations.count > 1)
        #expect(ContinuousClock.now - start < .seconds(2))

        let style = AppCatalog.IconStyle(points: 16, scale: 2, appearance: .aqua)
        await catalog.iconsDrawn(for: ["com.example.stuck"], style: style, within: .seconds(30))
        #expect(catalog.drawnIcon(for: "com.example.stuck", style: style) != nil)
        await catalog.settled()
        #expect(catalog.name(for: "com.example.installed") == "Installed")
        #expect(catalog.name(for: "com.example.stuck") == "Recorded com.example.stuck")
        // Asked once for its look and once for its icon, however often it was shown.
        #expect(gate.waiting == 2)

        // A deletion during the look up reloads the catalog: the new look up shares the old
        // call and is handed its late answer.
        NotificationCenter.default.post(name: .libraryDidDeleteRecordings, object: library)
        await catalog.settled()
        #expect(catalog.name(for: "com.example.stuck") == "Recorded com.example.stuck")
        #expect(gate.waiting == 2)

        // Once the system answers, the app is shown as it shows it.
        let announced = NotificationCenter.default.notifications(named: AppCatalog.didChangeNotification, object: catalog).map {
            $0.userInfo?[AppCatalog.bundleIDsKey] as? [String] ?? []
        }
        var iterator = announced.makeAsyncIterator()
        gate.open()
        #expect(await iterator.next() == ["com.example.stuck"])
        #expect(catalog.name(for: "com.example.stuck") == "Stuck")
    }

    /// Holds the system's calls until opened, counting those it holds.
    private nonisolated final class Gate: Sendable {
        private let opened = DispatchSemaphore(value: 0)
        private let count = Mutex(0)

        var waiting: Int { count.withLock { $0 } }

        func wait() {
            count.withLock { $0 += 1 }
            opened.wait()
            opened.signal()
        }

        func open() { opened.signal() }
    }
}
