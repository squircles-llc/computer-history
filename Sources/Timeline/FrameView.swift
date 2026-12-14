import AppKit
import VisionKit

/// Shows a recorded frame, lets its text be selected, and highlights search matches.
final class FrameView: NSView, ImageAnalysisOverlayViewDelegate {
    private let imageLayer = CALayer()
    private let theater = Theater()
    private let dimmingLayer = CAShapeLayer()
    private let outlineLayer = CAShapeLayer()
    /// The text layers, one for each part of the picture whose text is read alone
    /// (`textParts`), each as large as the view and centred on its part (`overlayFrame(ofPart:)`).
    private var textOverlays: [ImageAnalysisOverlayView] = []
    /// The parts of the picture shown whose text is read and selected alone, as unit
    /// rectangles with a top-left origin: the zones of `RecognitionTiles`. The system's
    /// analyzer misreads much of the text of a picture larger than it reads whole, as Vision
    /// does, so a frame of a 5K display is read in six parts.
    private var textParts: [CGRect] = []
    /// Reads the text of a picture for selecting: `nil` when it holds none, an error when it
    /// could not be read. The app's is `systemReader()`.
    private let readText: @MainActor (CGImage) async throws -> ImageAnalysis?
    private var analysisTask: Task<Void, Never>?

    /// What the reading of a picture's text came to.
    enum ReadingResult: Equatable {
        /// Text was found, and can be selected.
        case text
        /// Every part was read, and none held text.
        case noText
        /// No part could be read.
        case failed
        /// Some parts could not be read; the text of the others can be selected.
        case partlyFailed
    }

    /// The image whose reading ended, and what it came to.
    private var reading: (image: CGImage, result: ReadingResult)? {
        didSet {
            readingNumber += 1
            setAccessibilityValue(readingResult.map(Self.spokenResult))
        }
    }
    /// Counts the readings that ended, so that one can be told apart from the next without
    /// holding its image.
    private(set) var readingNumber = 0
    /// What the reading of the text of the image shown came to; `nil` until it ends.
    var readingResult: ReadingResult? { reading.flatMap { $0.image === image ? $0.result : nil } }
    /// Whether the text of the image shown is read: only while someone can look at it.
    private var readsText = false
    /// Called when `isTextPending` changes.
    var onTextPendingChange: (() -> Void)?
    /// `isTextPending` as it was last told through `onTextPendingChange`.
    private var wasTextPending = false

    private(set) var image: CGImage?
    /// The live picture of the display at "Now", in the place of a recorded image. Its text
    /// is not read, and Copy Image and Save Image never take it.
    private var liveImage: ScreenImage?
    /// What the view draws: the recorded image, or the live picture.
    private var shownImage: CGImage? { image ?? liveImage?.image }
    /// Whether the live picture is held as large as the view, where the desktop it shows
    /// is, until `releaseLive(animated:)` lets it move back into the room.
    private var isLiveHeld = false
    /// Pixels per point of the display the image was recorded on, where that is known.
    private var scale: Double?
    /// Unit rectangles (top-left origin) of the text to call out, typically search matches.
    var highlights: [CGRect] = [] {
        didSet {
            updateHighlights()
            if highlights.isEmpty != oldValue.isEmpty { onDimmingChange?() }
        }
    }
    /// Called when the view starts or stops dimming the picture around `highlights`, which
    /// changes `brightness(behind:)` everywhere.
    var onDimmingChange: (() -> Void)?
    /// How dark the veil over everything but the highlights is.
    private static let dimmingOpacity = 0.35
    /// Whether all the selectable text in the frame is highlighted, to show what can be
    /// selected. It stays on from frame to frame until turned off.
    var isSelectableTextHighlighted = false {
        didSet {
            // Without an analysis VisionKit has no picture size to place the highlight
            // by. Each part takes the current choice when it receives text.
            for overlay in textOverlays where overlay.analysis != nil {
                overlay.selectableItemsHighlighted = isSelectableTextHighlighted
            }
        }
    }

    /// How long a picture is shown before its text is read: a picture passed over while the
    /// timeline moves is not read.
    static let readingDelay: Duration = .milliseconds(350)
    /// What `readingDelay` is measured on.
    private let clock: any Clock<Duration>

    /// - Parameters:
    ///   - clock: What `readingDelay` is measured on.
    ///   - readText: Reads the text of a picture: the system's image analysis in the app.
    init(frame frameRect: NSRect = .zero, clock: any Clock<Duration>, readText: @escaping @MainActor (CGImage) async throws -> ImageAnalysis?) {
        self.clock = clock
        self.readText = readText
        super.init(frame: frameRect)
        // To VoiceOver the picture is one image, whose value says what reading its text came to.
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(String(localized: "Picture of the screen", comment: "What VoiceOver says of the picture of the screen the timeline shows."))
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        dimmingLayer.fillRule = .evenOdd
        dimmingLayer.fillColor = NSColor(white: 0, alpha: Self.dimmingOpacity).cgColor
        outlineLayer.fillColor = nil
        outlineLayer.strokeColor = NSColor(srgbRed: 1, green: 0.84, blue: 0.3, alpha: 1).cgColor
        outlineLayer.lineWidth = 2
        for sublayer in [imageLayer, dimmingLayer, outlineLayer] { layer?.addSublayer(sublayer) }
    }

    /// Has one text layer for each part of the picture.
    private func makeTextOverlays(count: Int) {
        while textOverlays.count > count { textOverlays.removeLast().removeFromSuperview() }
        while textOverlays.count < count {
            let overlay = ImageAnalysisOverlayView()
            overlay.preferredInteractionTypes = .textSelection
            // No Live Text button in the corner, where it would sit under the timeline controls.
            // The overlay has its own button for what it does (`isSelectableTextHighlighted`).
            overlay.isSupplementaryInterfaceHidden = true
            // Placed and told where its part lies in `layout()`.
            overlay.delegate = self
            addSubview(overlay)
            textOverlays.append(overlay)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The system's analyzer, asked for text as the frames' text is read, the same for every
    /// user: with Chinese first (`TextRecognizer.firstLanguages`), and where that finds no
    /// text or a letter outside the Latin script, again with English first
    /// (`TextRecognizer.secondLanguages`). An analysis cannot be joined from two, so of the two
    /// the one is kept whose model reads the script found: the second where it holds more
    /// hangul, else the first where it holds more Chinese characters and kana, else the second.
    /// Without languages the analyzer reads a line of English that holds a Chinese phrase as
    /// Latin letters.
    /// The first reading's failure is the reading's. A second reading that fails or finds
    /// no text leaves the first.
    static func systemReader() -> @MainActor (CGImage) async throws -> ImageAnalysis? {
        let analyzer = ImageAnalyzer()
        return { image in
            let first = try await analyzer.analyze(image, orientation: .up, configuration: textConfiguration(languages: TextRecognizer.firstLanguages))
            let second: ImageAnalysis?
            if first.transcript.isEmpty || first.transcript.unicodeScalars.contains(where: Script.isLetterOutsideLatin) {
                second = try? await analyzer.analyze(image, orientation: .up, configuration: textConfiguration(languages: TextRecognizer.secondLanguages))
            } else {
                second = nil
            }
            return selectableReading(first: first, second: second) { $0.hasResults(for: .text) ? $0.transcript : nil }
        }
    }

    /// Keep the whole analysis, including the placement of the text. Compare scripts only
    /// when both have text. A missing transcript means the analysis has no selectable text.
    nonisolated static func selectableReading<Analysis>(first: Analysis, second: Analysis?, transcript: (Analysis) -> String?) -> Analysis? {
        let text = transcript(first)
        guard let second, let other = transcript(second) else { return text == nil ? nil : first }
        guard let text else { return second }
        if other.isEmpty && !text.isEmpty { return first }
        func count(_ string: String, _ script: (Unicode.Scalar) -> Bool) -> Int { string.unicodeScalars.filter(script).count }
        return count(other, Script.isHangul) > count(text, Script.isHangul) || count(text, Script.isHanOrKana) <= count(other, Script.isHanOrKana) ? second : first
    }

    /// What the analyzer is asked for: text, with those of `languages` it reads, in their order.
    nonisolated static func textConfiguration(languages: [Locale.Language]) -> ImageAnalyzer.Configuration {
        let supported = ImageAnalyzer.supportedTextRecognitionLanguages
        var configuration = ImageAnalyzer.Configuration(.text)
        configuration.locales = languages.compactMap { language in supported.first { Locale.Language(identifier: $0) == language } }
        return configuration
    }

    /// Shows an image. Text selection becomes available shortly after the image settles,
    /// so that scrubbing does not analyze every frame passing by.
    func show(_ image: CGImage?, scale: Double? = nil) {
        releaseLive(animated: false)
        liveImage = nil
        self.image = image
        self.scale = scale
        imageLayer.contents = image
        theater.light?.show(image)
        for overlay in textOverlays { overlay.analysis = nil }
        textParts = image.map { RecognitionTiles(pixelWidth: $0.width, pixelHeight: $0.height).tiles.map(\.zone) } ?? []
        makeTextOverlays(count: textParts.count)
        reading = nil
        needsLayout = true
        if readsText { analyzeShownImage() }
        textPendingMayHaveChanged()
    }

    /// Shows the live picture of the display, or takes it away. A recorded image shown
    /// gives way to it. Holding the picture keeps its pixels readable while it is drawn.
    /// - Parameters:
    ///   - receding: Whether the picture starts as large as the view, where the desktop it
    ///     shows was, and moves back to its place in Cinema Mode.
    ///   - held: Whether the picture stays as large as the view until `releaseLive(animated:)`.
    func showLive(_ picture: ScreenImage?, receding: Bool = false, held: Bool = false) {
        guard picture != nil || liveImage != nil else { return }
        if image != nil { show(nil) }
        if picture == nil { releaseLive(animated: false) }
        let resized = picture?.width != liveImage?.width || picture?.height != liveImage?.height
        liveImage = picture
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = picture?.image
        theater.light?.show(picture?.image)
        CATransaction.commit()
        if resized {
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
        guard picture != nil, theater.isEnabled, let layer else { return }
        if held {
            layoutSubtreeIfNeeded()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "theater")
            layer.sublayerTransform = Theater.transform(of: layer, placing: imageRect, at: bounds)
            CATransaction.commit()
            theater.light?.fade(visible: false, animated: false)
            isLiveHeld = true
        } else if receding {
            theater.light?.fade(visible: false, animated: false)
            theater.light?.fade(visible: true, animated: true)
            Theater.transition(on: self, from: bounds, to: imageRect)
        }
    }

    /// Lets a held live picture go to its place in the room.
    func releaseLive(animated: Bool) {
        guard isLiveHeld else { return }
        isLiveHeld = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.sublayerTransform = CATransform3DIdentity
        CATransaction.commit()
        theater.light?.fade(visible: theater.isEnabled, animated: animated)
        if animated { Theater.transition(on: self, from: bounds, to: imageRect) }
    }

    /// Stops reading the text of the images shown, while nobody can look at them.
    func stopAnalysis() {
        readsText = false
        analysisTask?.cancel()
        analysisTask = nil
        textPendingMayHaveChanged()
    }

    /// Reads the text of the images shown, each once it has settled; the one shown now
    /// unless that was done.
    func resumeAnalysis() {
        readsText = true
        analyzeShownImage()
        textPendingMayHaveChanged()
    }

    /// The text of the image's parts that hold any, read once, for the overlay; none until it is read.
    var analyses: [ImageAnalysis] { textOverlays.compactMap(\.analysis) }
    /// Whether the text of the image shown was read, whether or not it held any.
    var isTextRead: Bool { readingResult != nil }
    /// Whether the text of the image shown is on its way: an image is shown, its text is
    /// being read or waits for the image to settle, and the reading has not ended. Another
    /// image shown in that time keeps it so. It ends when the text can be selected, and when
    /// the reading found none or failed.
    var isTextPending: Bool { readsText && image != nil && readingResult == nil }

    private func textPendingMayHaveChanged() {
        guard isTextPending != wasTextPending else { return }
        wasTextPending = isTextPending
        onTextPendingChange?()
    }

    /// Returns once the reading of the text begun last has ended: read, or given up because
    /// another image was shown or reading stopped. Returns at once when none was begun.
    func settled() async {
        await analysisTask?.value
    }

    private func analyzeShownImage() {
        analysisTask?.cancel()
        guard let image, readingResult == nil else { return }
        analysisTask = Task { [readText, clock, weak self] in
            try? await clock.sleep(for: Self.readingDelay)
            guard !Task.isCancelled else { return }
            guard let parts = self?.textParts else { return }
            // The parts are read one after another: the system's analysis service reads one
            // picture at a time, so parts asked for together take as long in all.
            var analyses: [ImageAnalysis?] = []
            var failures = 0
            for part in parts {
                let pixels = CGRect(
                    x: part.minX * CGFloat(image.width), y: part.minY * CGFloat(image.height),
                    width: part.width * CGFloat(image.width), height: part.height * CGFloat(image.height)
                ).integral
                let piece = parts.count == 1 ? image : image.cropping(to: pixels)
                do {
                    guard let piece else { throw CocoaError(.featureUnsupported) }
                    analyses.append(try await readText(piece))
                } catch {
                    analyses.append(nil)
                    failures += 1
                }
                guard !Task.isCancelled, self?.image === image else { return }
            }
            guard let self, self.image === image, textOverlays.count == analyses.count else { return }
            // The text of the whole picture can be selected at once, not part by part.
            var hasText = false
            for (overlay, analysis) in zip(textOverlays, analyses) {
                // The overlay is given only an analysis with text in it: one without has nothing
                // to select, and the overlay's own checks of it (whether it can be translated,
                // what it holds) fail on it and say so in the log.
                guard let analysis, analysis.hasResults(for: .text) else { continue }
                overlay.analysis = analysis
                // A new analysis starts without the highlight; put it back if it is switched on.
                overlay.selectableItemsHighlighted = isSelectableTextHighlighted
                hasText = true
            }
            // Read once, whether or not it worked: a picture the system could not read is not
            // asked about again while it is shown.
            let result: ReadingResult = failures == parts.count ? .failed : failures > 0 ? .partlyFailed : hasText ? .text : .noText
            reading = (image, result)
            textPendingMayHaveChanged()
        }
    }

    /// What VoiceOver says of a reading's result, as the picture's value.
    private static func spokenResult(_ result: ReadingResult) -> String {
        shortfall(of: result) ?? String(localized: "Text can be selected", comment: "What VoiceOver says of the picture of the screen once its text was read and can be selected.")
    }

    /// What a reading that did not make all the picture's text selectable came to, in the
    /// words both VoiceOver and the overlay say it in; `nil` when it did.
    static func shortfall(of result: ReadingResult) -> String? {
        switch result {
        case .text: nil
        case .noText: String(localized: "No Text Found", comment: "Said by VoiceOver of the picture of the screen, and shown briefly over it while Highlight Text is on, once its text was read and none was found.")
        case .failed: String(localized: "Couldn’t Read Text", comment: "Said by VoiceOver of the picture of the screen, and shown briefly over it while Highlight Text is on, when reading its text failed.")
        case .partlyFailed: String(localized: "Couldn’t Read Some Text", comment: "Said by VoiceOver of the picture of the screen, and shown briefly over it while Highlight Text is on, when reading part of its text failed; the text of the rest can be selected.")
        }
    }

    /// Switch the display without reloading the picture or dropping a selection.
    func configureTheater(enabled: Bool, controlsInset: CGFloat, animated: Bool) {
        theater.configure(on: self, enabled: enabled, controlsInset: controlsInset,
                          animated: animated && shownImage != nil, screen: { imageRect })
        theater.light?.show(shownImage)
    }

    /// The part of the view covered by the image.
    private var imageRect: CGRect {
        guard let image = shownImage else { return bounds }
        let available = theater.available(in: bounds)
        let size = Self.fittedSize(
            pixelWidth: image.width, pixelHeight: image.height,
            scale: scale ?? Double(window?.backingScaleFactor ?? 1), in: available.size
        )
        return CGRect(x: available.midX - size.width / 2, y: available.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// The average brightness, from 0 to 1, of what the view draws behind a rectangle of
    /// it: the picture where the picture lies, the view's black around it, and over both
    /// the veil that dims everything but the highlights. The openings in the veil are
    /// small beside anything that floats over the view and are counted as veiled.
    /// In Cinema Mode the controls lie outside the picture. Treat the floor
    /// as black so its reflection alone cannot change the controls’ appearance.
    func brightness(behind rect: CGRect) -> Double? {
        guard let brightness = BackdropTone.brightness(behind: rect, of: shownImage, drawnIn: imageRect, onGround: 0) else { return nil }
        return highlights.isEmpty ? brightness : brightness * (1 - Self.dimmingOpacity)
    }

    /// The size at which an image is shown: the size it had on its display, in points,
    /// made smaller in proportion where that does not fit. It is never enlarged.
    nonisolated static func fittedSize(pixelWidth: Int, pixelHeight: Int, scale: Double, in available: CGSize) -> CGSize {
        guard pixelWidth > 0, pixelHeight > 0, scale > 0 else { return available }
        let natural = CGSize(width: CGFloat(pixelWidth) / scale, height: CGFloat(pixelHeight) / scale)
        let factor = min(1, available.width / natural.width, available.height / natural.height)
        return CGSize(width: natural.width * factor, height: natural.height * factor)
    }

    override func layout() {
        super.layout()
        imageLayer.frame = imageRect
        theater.light?.layout(screen: imageRect, bounds: bounds)
        dimmingLayer.frame = bounds
        outlineLayer.frame = bounds
        for (index, overlay) in textOverlays.enumerated() {
            overlay.frame = overlayFrame(ofPart: index)
            overlay.setContentsRectNeedsUpdate()
        }
        updateHighlights()
    }

    /// Where a part's text layer lies: as large as the view, centred on the part. VisionKit
    /// places the highlights of the text where `contentsRect(for:)` says, with the origin at
    /// the top left, but the selection as if that rectangle were centred in the layer: in a
    /// layer that covered the view, the selection of a part off its centre lay beside the
    /// part's text and highlights. A layer as small as its part would be centred too, but it
    /// shrinks past the views VisionKit places inside it and their constraints conflict.
    private func overlayFrame(ofPart index: Int) -> CGRect {
        let part = viewRect(ofPart: index)
        return CGRect(x: part.midX - bounds.width / 2, y: part.midY - bounds.height / 2, width: bounds.width, height: bounds.height)
    }

    /// Where the overlay's part of the picture lies in it, in unit coordinates of the overlay:
    /// in its middle (`overlayFrame(ofPart:)`).
    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        guard let index = textOverlays.firstIndex(of: overlayView), overlayView.bounds.width > 0, overlayView.bounds.height > 0 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let part = viewRect(ofPart: index)
        let width = part.width / overlayView.bounds.width, height = part.height / overlayView.bounds.height
        return CGRect(x: (1 - width) / 2, y: (1 - height) / 2, width: width, height: height)
    }

    /// The part of the view a part of the picture covers; the whole picture's without one.
    private func viewRect(ofPart index: Int?) -> CGRect {
        let rect = imageRect
        guard let index, textParts.indices.contains(index) else { return rect }
        let part = textParts[index]
        // The view's origin is at the bottom, the part's at the top.
        return CGRect(
            x: rect.minX + part.minX * rect.width, y: rect.maxY - part.maxY * rect.height,
            width: part.width * rect.width, height: part.height * rect.height
        )
    }

    /// A press goes to the text layer of the part of the picture it is on: each layer covers
    /// the whole view and would otherwise take every press. A selection stays within the part
    /// it began in.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        if theater.isEnabled, bounds.contains(local), !imageRect.contains(local) { return self }
        guard textOverlays.count > 1 else { return super.hitTest(point) }
        guard bounds.contains(local) else { return nil }
        let index = textParts.indices.first { viewRect(ofPart: $0).contains(local) }
            ?? textParts.indices.min { abs(viewRect(ofPart: $0).midX - local.x) < abs(viewRect(ofPart: $1).midX - local.x) }
        guard let index else { return super.hitTest(point) }
        return textOverlays[index].hitTest(local) ?? self
    }

    private func updateHighlights() {
        guard !highlights.isEmpty else {
            dimmingLayer.path = nil
            outlineLayer.path = nil
            return
        }
        let imageRect = imageRect
        let dimming = CGMutablePath()
        dimming.addRect(bounds)
        let outline = CGMutablePath()
        for highlight in highlights {
            // Unit rectangles have a top-left origin; the layer's origin is bottom-left.
            let rect = CGRect(
                x: imageRect.minX + highlight.minX * imageRect.width,
                y: imageRect.maxY - highlight.maxY * imageRect.height,
                width: highlight.width * imageRect.width,
                height: highlight.height * imageRect.height
            ).insetBy(dx: -4, dy: -3)
            dimming.addRoundedRect(in: rect, cornerWidth: 4, cornerHeight: 4)
            outline.addRoundedRect(in: rect, cornerWidth: 4, cornerHeight: 4)
        }
        dimmingLayer.path = dimming
        outlineLayer.path = outline
    }
}
