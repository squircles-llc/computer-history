import AppKit
import Testing
@testable import App

/// Every symbol whose design has layers is drawn with them where it is shown: each image is
/// taken from its place as that place configures it and drawn as the place draws it, tinted
/// as a template, and must show more than one opacity or colour. A symbol drawn in its
/// default rendering, which is monochrome for the app's symbols and most of the system's,
/// is one solid shape and fails.
@MainActor @Suite(.temporaryFolder) struct LayeredSymbolTests {
    /// The number of distinct colours in the flat parts of a drawing: pixels whose neighbours
    /// all have nearly their colour, so that the soft edges of a shape, which pass through
    /// every opacity, do not count. A level counts with at least 1% of the drawn pixels.
    private func levels(of view: NSView, appearance: NSAppearance.Name = .aqua) throws -> Int {
        view.appearance = NSAppearance(named: appearance)
        let scale = 8
        let size = view.bounds.size
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        let data = try #require(rep.bitmapData)
        let width = rep.pixelsWide, height = rep.pixelsHigh, row = rep.bytesPerRow
        // The image has four bytes per pixel. Compare the eight neighbours directly in
        // the bitmap so each comparison needs no arrays. The outer pixels are skipped.
        let neighbours = [-row - 4, -row, -row + 4, -4, 4, row - 4, row, row + 4]
        func isFlat(_ centre: Int) -> Bool {
            for offset in neighbours {
                for channel in 0..<4 {
                    let i = centre + channel
                    if abs(Int(data[i]) - Int(data[i + offset])) > 6 { return false }
                }
            }
            return true
        }

        var counts: [SIMD4<Int>: Int] = [:]
        var drawn = 0
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let centre = y * row + x * 4
                guard data[centre + 3] > 25 else { continue }
                drawn += 1
                guard isFlat(centre) else { continue }
                var colour = SIMD4<Int>()
                for channel in 0..<4 {
                    colour[channel] = (Int(data[centre + channel]) + 8) / 16
                }
                counts[colour, default: 0] += 1
            }
        }
        withExtendedLifetime(rep) {} // The bitmap owns the bytes read above.

        // Neighbouring steps of 16 are one level that the rounding split; levels a layer's
        // opacity or colour sets apart differ by far more.
        var levels: [SIMD4<Int>] = []
        for colour in counts.filter({ $0.value * 100 >= drawn }).keys
        where !levels.contains(where: { level in (0..<4).allSatisfy { abs(level[$0] - colour[$0]) <= 2 } }) {
            levels.append(colour)
        }
        return levels.count
    }

    /// The image drawn as a menu or a button draws a template symbol: in its view's tint.
    private func tinted(_ image: NSImage?, size pointSize: CGFloat = 32) throws -> NSImageView {
        let image = try #require(image).adding(.init(pointSize: pointSize, weight: .regular))
        let view = NSImageView(image: image)
        view.imageScaling = .scaleNone
        view.contentTintColor = .labelColor
        view.frame = NSRect(origin: .zero, size: NSSize(width: image.size.width.rounded(.up), height: image.size.height.rounded(.up)))
        return view
    }

    private func expectLayers(_ view: NSView, _ place: Comment, sourceLocation: SourceLocation = #_sourceLocation) throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            #expect(try levels(of: view, appearance: appearance) > 1, "\(place) in \(appearance.rawValue)", sourceLocation: sourceLocation)
        }
    }

    /// A symbol in its default rendering is one level, so the measure tells the two apart.
    @Test func aSymbolInItsDefaultRenderingIsOneLevel() throws {
        let plain = try #require(NSImage(named: "marker")?.copy() as? NSImage)
        #expect(try levels(of: tinted(plain)) == 1)
        #expect(try levels(of: tinted(MarkerSymbol.marker)) > 1)
    }

    @Test func theMarkerSymbolsKeepTheirLayersInMenusAndToasts() async throws {
        // The menu bar menu's Add Marker; the overlay's "…" menu shows the same two images.
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library-\(UUID().uuidString)")))
        let services = await AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "LayeredSymbolTests-\(UUID().uuidString)"))),
            library: library, seeds: IdentifierSeeds(chunk: 1, frame: 1), system: .test()
        )
        let controller = StatusItemController(services: services, statusBar: nil)
        let addMarker = try #require(controller.menu.items.first { $0.action == NSSelectorFromString("toggleMarker") })
        try expectLayers(tinted(addMarker.image), "the menu's Add Marker")
        // While highlighted the item shows the symbol as a template, which the menu tints as its title.
        let highlighted = try #require(addMarker.value(forKey: "highlightedImage") as? NSImage)
        #expect(highlighted.isTemplate)
        try expectLayers(tinted(highlighted), "the menu's Add Marker, highlighted")
        let settings = try #require(controller.menu.items.first { $0.action == NSSelectorFromString("openSettings") })
        #expect(settings.image != nil)
        #expect((settings.value(forKey: "highlightedImage") as? NSImage)?.isTemplate == true)
        try expectLayers(tinted(MarkerSymbol.delete), "Delete Marker")
        for symbol in [MarkerSymbol.marker, MarkerSymbol.delete] {
            let view = ToastPresenter.symbolView(symbol)
            view.frame = NSRect(origin: .zero, size: try #require(view.image?.size))
            try expectLayers(view, "a marker's toast")
        }
    }

    /// The menu's sources: each symbol as its circle draws it, on and off, with its layers.
    @Test func theMenusSourceSymbolsKeepTheirLayers() throws {
        for source in StatusItemController.Source.all {
            for isOn in [true, false] {
                let image = CircleSymbol.symbol(named: source.symbolName, isOn: isOn).adding(.init(pointSize: 32, weight: .regular))
                let view = NSImageView(image: image)
                view.imageScaling = .scaleNone
                view.frame = NSRect(origin: .zero, size: NSSize(width: image.size.width.rounded(.up), height: image.size.height.rounded(.up)))
                for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                    let count = try levels(of: view, appearance: appearance)
                    #expect(count > 1, "\(source.title) (\(source.symbolName)), \(isOn ? "on" : "off"), in \(appearance.rawValue): \(count)")
                }
            }
        }
    }

    /// The moment info's marker: the tall tick in the marker's colour, the others in another.
    @Test func aMarkedMomentsSymbolHasTwoColours() throws {
        let image = MarkerSymbol.marked(font: .systemFont(ofSize: 32), others: .secondaryLabelColor)
        let view = NSImageView(image: image)
        view.imageScaling = .scaleNone
        view.frame = NSRect(origin: .zero, size: image.size)
        try expectLayers(view, "a marked moment's symbol")
    }

    @Test func theSearchPanelsMarkedFilterKeepsItsLayers() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library-\(UUID().uuidString)")))
        let services = await AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "LayeredSymbolTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: .test()
        )
        let panel = SearchPanelView(
            library: library, people: services.people, imageProvider: services.imageProvider, semanticIndex: services.semanticIndex,
            pictureSearch: services.pictureSearch, reranker: services.reranker, searchModel: services.searchModel, recentIndexing: services.recentIndexing,
            offersTokens: true, motion: services.motion, clock: services.clock
        )
        let marked = try #require(panel.descendants(ofType: NSButton.self).first { $0.action == NSSelectorFromString("toggleMarked") })
        try expectLayers(tinted(marked.image), "the Marked filter")
    }

    @Test func theZoomSymbolKeepsItsLayers() throws {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 100))
        let control = TimelineZoomControl(range: -4...5, value: 3, motion: .test)
        host.addSubview(control)
        NSLayoutConstraint.activate([
            control.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -40),
            control.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            control.heightAnchor.constraint(equalToConstant: 28),
        ])
        let button = try #require(control.descendants(ofType: NSButton.self).first { $0.bezelStyle == .glass })
        try expectLayers(tinted(button.image), "the Zoom button")
        // The platter takes the button's image when it is laid out.
        control.setExpanded(true, animated: false)
        host.layoutSubtreeIfNeeded()
        let platterSymbol = try #require(control.descendants(ofType: NSImageView.self).first)
        try expectLayers(tinted(platterSymbol.image), "the zoom platter's symbol")
    }
}
