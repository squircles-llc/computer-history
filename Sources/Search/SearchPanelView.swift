import AppKit
import OSLog
import QuartzCore

/// The floating search panel of the timeline: a field, filters, and a grid of results.
///
/// The panel is compact while the query is empty and grows when there are results. It can
/// be dragged; `anchor` is the point at the middle of its top edge, in the superview.
final class SearchPanelView: NSView, NSTextFieldDelegate, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
    nonisolated private static var appsTitle: String {
        String(localized: "Apps", comment: "A button of the search panel that keeps the search to chosen apps, and a heading of the suggestions under the search field.")
    }

    var onSelectResult: ((SearchResult) -> Void)?
    /// Called when the user presses the collapse button: the panel should shrink to its pill.
    var onCollapse: (() -> Void)?
    /// Called when the user presses Escape in the field.
    var onCancel: (() -> Void)?
    /// Called for a left (`false`) or right (`true`) arrow key pressed in the empty search
    /// field, where there is no text for the key to move through.
    var onArrowKey: ((_ isRight: Bool) -> Void)?
    var onAnchorChange: ((CGPoint) -> Void)?
    /// Called with `queryTitle` whenever the search changes, as typed or not: a person token
    /// goes when the contacts are refused, whether the panel is shown or put away.
    var onTitleChange: ((String) -> Void)?

    private(set) var query = SearchQuery()
    /// The tokens in the field, in their order: the apps, sites and period the search is kept
    /// to. The Apps popover adds and removes app tokens; the field removes any.
    private(set) var tokens: [SearchToken] = []
    /// What the field offers as tokens while a query is typed, read from the library each time
    /// the field gets the keyboard.
    private var catalog = SearchSuggestions()
    /// The registrations for the notifications the panel follows, removed with it.
    private var observers: [any NSObjectProtocol] = []
    /// The reading of `catalog` in progress. A new one replaces it, so that an older reading
    /// that ends later is never kept.
    private var catalogTask: Task<Void, Never>?
    /// The people of `catalog`, by each of their handles.
    private var peopleByHandle: [PersonHandle: Person] = [:]
    /// The icons the library holds of the sites in `catalog`, by host.
    private var siteIcons: [String: NSImage] = [:]
    var anchor = CGPoint.zero { didSet { updateFrame() } }
    /// Space kept free at the bottom of the superview, where other glass controls live.
    var bottomInset: CGFloat = 0

    /// The compact panel's width, and its height before the first layout; after that the
    /// height is measured from the rows (see `compactHeight`).
    private static let compactSize = NSSize(width: 340, height: 92)
    private static let expandedSize = NSSize(width: 900, height: 500)
    static let padding: CGFloat = 16
    private static let rowSpacing: CGFloat = 12
    /// The symbols of the search field's row are drawn at one size and weight, each on a
    /// canvas whose middle is at the height of its optical centre: the row centres its
    /// views, so what the eye sees of each glyph stands on the line through the middle of
    /// the field. Across, each keeps its image's sides, which the row's spacing counts from.
    static func fieldRowSymbol(_ name: String, accessibilityDescription: String?) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription)!
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 17, weight: .medium))!
            .opticallyCentred(horizontally: false)
    }
    private static let cornerRadius: CGFloat = 22

    private let library: Library
    private let spelling: SearchSpelling
    private let people: PeopleDirectory
    private let imageProvider: FrameImageProvider
    private let semanticIndex: SemanticIndex
    private let pictureSearch: PictureSearch
    private let reranker: Reranker
    private let searchModel: ModelStore
    private let recentIndexing: RecentIndexing
    /// Shown among the filters until the search model is installed: search is limited to
    /// matching words, and this is where to change that.
    private let modelButton = TitledButton(title: "", target: nil, action: nil)
    private let modelPopover = PopoverPlace()
    /// Made by AppKit's text field initializer, which sets the natural alignment: a field made
    /// by `init(frame:)` keeps the cell's left alignment and stays left in a language written
    /// from right to left.
    private let field = SearchPanelView.makeField()

    /// The field shared with the read-only example of a person search in Settings.
    static func makeField() -> NSTextField {
        let field = NSTextField(string: "")
        field.placeholderString = SystemString.search.text
        field.font = .systemFont(ofSize: 20, weight: .regular)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        // AppKit caps a token’s width even in an empty field. Its title inherits
        // the field’s line break mode, which otherwise cuts through a letter.
        field.lineBreakMode = .byTruncatingTail
        return field
    }
    private let glass = NSGlassEffectView()
    private let content = NSView()
    private let appsButton = TitledButton(title: SearchPanelView.appsTitle, target: nil, action: nil)
    private let appFilterPopover = PopoverPlace()
    /// Where the panel shows popovers, for the overlay to close them with itself.
    var popoverPlaces: [PopoverPlace] { [modelPopover, appFilterPopover] }
    private let markedButton = NSButton(title: String(localized: "Marked", comment: "A button of the search panel that keeps the results to moments the user added markers at."), target: nil, action: nil)
    private let collectionView = SearchResultsGrid()
    private let scrollView = NSScrollView()
    /// What the panel says when a search found nothing: a title, a line under it, and Clear
    /// Filters while filters keep the search to part of what was recorded.
    private let emptyView = NSStackView()
    private let emptyTitle = NSTextField(wrappingLabelWithString: "")
    private let emptyDetail = NSTextField(wrappingLabelWithString: "")
    /// Takes the words, the tokens and Marked away, as a search field's own clear button takes
    /// its text; shown while there is any of them.
    private let clearButton = NSButton()
    private let clearFiltersButton = NSButton(title: String(localized: "Clear Filters", comment: "A button of the search panel under No Results: removes the apps, websites, days, people and Marked that keep the search to part of what was recorded, and keeps the words typed."), target: nil, action: nil)
    /// Spins from the moment the query changes until the results shown are final.
    private let searchIndicator = NSProgressIndicator()
    /// Shown along the panel's bottom edge while a search is answered without part of what
    /// was recorded: the index of words lacks entries, or frames of the last minutes wait.
    private let indexingRow = NSStackView()
    private let indexingProgress = NSProgressIndicator()
    private let indexingLabel = NSTextField(wrappingLabelWithString: "")
    private var indexingTask: Task<Void, Never>?
    /// Whether the indexing row shows or is on its way in; it is hidden once it has faded out.
    private var isIndexingShown = false
    /// The results end at the panel's bottom edge, or above the indexing row while it shows.
    private var resultsBottom: NSLayoutConstraint?
    private var resultsBottomAboveIndexing: NSLayoutConstraint?
    private let fieldRow = NSStackView()
    private let filterRow = NSStackView()
    /// The lines along the results' top and bottom edges. Results scroll out of sight under
    /// a line wherever a row of the panel stands beyond their edge: the field and the filters
    /// above, always, and the indexing row below, while it shows. Where no row stands beyond
    /// an edge, that edge is the panel's own.
    private let resultsTopEdge = NSBox()
    private let resultsBottomEdge = NSBox()
    /// The results shown, in their order.
    private var results: [SearchResult] = [] {
        didSet { sharedApps = Self.sharedApps(in: results) }
    }
    /// The apps that more than one recorded result is of, whose results the window's title
    /// tells apart.
    private var sharedApps: Set<String> = []
    /// The results shown, in their order.
    var resultIDs: [SearchResult.ID] { results.map(\.id) }
    /// A new order of the results shown, held while the pointer is over them.
    private var showsNextResultsAtOnce = false
    private var heldResults: (results: [SearchResult], query: SearchQuery, closeCount: Int?)?
    /// How many of the results, from the first, a model judged to answer the query, once the
    /// second stage has judged them; `nil` before. The results after them stand under a
    /// heading (`SearchResultsHeading`), in the grid's second section.
    private var closeCount: Int?
    /// The query the results shown were found for.
    private var resultsQuery: SearchQuery?
    private var searchTask: Task<Void, Never>?
    /// Whether the results shown may still change: a search is waiting for typing to pause,
    /// running, or has passes still to come.
    private(set) var isSearching = false
    private static let signposter = OSSignposter(subsystem: "Search", category: .pointsOfInterest)
    private var dragOffset: CGPoint?
    /// The guide lines, in the superview under the panel while it is being dragged.
    private var guideView: SearchPanelGuideView?
    /// Within this distance of a guide line, the dragged panel sits on the line.
    private static let snapDistance: CGFloat = 10

    /// Where the panel's anchor is until the user moves it, and where the guide lines cross.
    static func defaultAnchor(in bounds: NSRect) -> CGPoint {
        CGPoint(x: bounds.midX, y: bounds.maxY * 0.78)
    }
    /// Whether the field takes tokens (`TextFieldTokens.isAvailable`). Without them nothing
    /// that makes a token is offered: no suggestions and no Apps filter, whose apps are tokens.
    private let offersTokens: Bool
    /// How the panel shows its changes.
    private let motion: Motion
    /// The clock of the pause for typing and of the indexing line's turns.
    private let clock: any Clock<Duration>
    /// True while the panel is growing out of or shrinking into the search button.
    private(set) var isTransitioning = false
    private var transitionGeneration = 0

    init(
        library: Library, spelling: SearchSpelling, people: PeopleDirectory, imageProvider: FrameImageProvider, semanticIndex: SemanticIndex, pictureSearch: PictureSearch,
        reranker: Reranker, searchModel: ModelStore, recentIndexing: RecentIndexing, offersTokens: Bool, motion: Motion, clock: any Clock<Duration>
    ) {
        self.offersTokens = offersTokens
        self.motion = motion
        self.clock = clock
        self.library = library
        self.spelling = spelling
        self.people = people
        self.imageProvider = imageProvider
        self.semanticIndex = semanticIndex
        self.pictureSearch = pictureSearch
        self.reranker = reranker
        self.searchModel = searchModel
        self.recentIndexing = recentIndexing
        super.init(frame: NSRect(origin: .zero, size: Self.compactSize))
        // The glass resizes by taking a new frame on every step of an animation, not by
        // having its layer animated. The panel must change the same way, or the two run on
        // separate clocks and the glass slides about inside the panel while it resizes.
        // This policy is what makes AppKit step a view's frame.
        layerContentsRedrawPolicy = .duringViewResize
        glass.cornerRadius = Self.cornerRadius
        glass.contentView = content
        glass.frame = bounds
        addSubview(glass)
        buildSubviews()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .modelStateDidChange, object: searchModel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.searchModelDidChange() }
        })
        // The names and icons of apps known only to Apple's lookup arrive after the tokens
        // that show them.
        observers.append(center.addObserver(forName: AppCatalog.didChangeNotification, object: AppCatalog.shared, queue: .main) { [weak self] notification in
            let changed = notification.userInfo?[AppCatalog.bundleIDsKey] as? [String] ?? []
            MainActor.assumeIsolated { self?.appsDidChange(Set(changed)) }
        })
        // People are offered only while the app may read the contacts; the field follows a
        // change of the permission at once.
        observers.append(center.addObserver(forName: .permissionsDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.peopleAccessDidChange() }
        })
        // What was said in the last minutes, transcribed after the search was answered.
        recentIndexing.speechDidIndex = { [weak self] in
            guard let self, !query.isEmpty else { return }
            queryDidChange(debounced: false)
        }
        searchModelDidChange()
    }

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildSubviews() {
        let searchIcon = NSImageView(image: Self.fieldRowSymbol("magnifyingglass", accessibilityDescription: nil))
        searchIcon.contentTintColor = .secondaryLabelColor
        searchIcon.setContentHuggingPriority(.required, for: .horizontal)

        field.delegate = self
        if offersTokens { field.suggestionsDelegate = self }

        let collapseTitle = String(localized: "Collapse", comment: "What VoiceOver says of the button that makes the search panel small again.")
        let collapseButton = NSButton(
            image: Self.fieldRowSymbol("arrow.down.right.and.arrow.up.left", accessibilityDescription: collapseTitle),
            target: self, action: #selector(collapseButtonPressed)
        )
        // Its name as its help tag, as the glass buttons beside the panel have.
        collapseButton.toolTip = collapseTitle
        collapseButton.isBordered = false
        collapseButton.imagePosition = .imageOnly
        collapseButton.contentTintColor = .secondaryLabelColor
        collapseButton.setContentHuggingPriority(.required, for: .horizontal)

        for (button, symbol, action) in [
            (appsButton, NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil), #selector(showAppFilter)),
            (markedButton, MarkerSymbol.marker, #selector(toggleMarked)),
        ] {
            button.bezelStyle = .push
            button.borderShape = .capsule
            button.controlSize = .small
            button.image = symbol
            button.imagePosition = .imageLeading
            button.target = self
            button.action = action
        }
        markedButton.setButtonType(.pushOnPushOff)
        // The model's state is information, not a filter: plain secondary text with a symbol
        // at the row's end, as a status in a window's bottom bar, which shows the download's
        // details when clicked.
        modelButton.isBordered = false
        modelButton.controlSize = .small
        modelButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        modelButton.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
        modelButton.imagePosition = .imageLeading
        modelButton.contentTintColor = .secondaryLabelColor
        modelButton.target = self
        modelButton.action = #selector(showSearchModel)
        appsButton.isHidden = !offersTokens

        // The system search field's clear button: a filled circle with a cross, in the
        // tertiary colour, at the end of the text.
        let clearTitle = String(localized: "Clear", comment: "What VoiceOver says of the button at the end of the search field that takes away the words, the tokens and Marked, and its help tag.")
        clearButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: clearTitle)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))
        clearButton.toolTip = clearTitle
        clearButton.isBordered = false
        clearButton.imagePosition = .imageOnly
        clearButton.contentTintColor = .tertiaryLabelColor
        clearButton.setContentHuggingPriority(.required, for: .horizontal)
        clearButton.target = self
        clearButton.action = #selector(clearPressed)
        clearButton.isHidden = true

        searchIndicator.style = .spinning
        searchIndicator.controlSize = .small
        searchIndicator.isIndeterminate = true
        searchIndicator.isDisplayedWhenStopped = false
        searchIndicator.setAccessibilityLabel(String(localized: "Searching…", comment: "What VoiceOver says of the indicator shown while a search runs."))
        searchIndicator.setContentHuggingPriority(.required, for: .horizontal)

        fieldRow.setViews([searchIcon, field], in: .leading)
        // The collapse button ends the row whether the indicator shows or not.
        fieldRow.setViews([clearButton, searchIndicator, collapseButton], in: .trailing)
        fieldRow.spacing = 8
        filterRow.setViews([appsButton, markedButton], in: .leading)
        filterRow.setViews([modelButton], in: .trailing)
        filterRow.spacing = 8
        compactHeight = Self.padding + fieldRow.fittingSize.height + Self.rowSpacing + filterRow.fittingSize.height + Self.padding
        measureCompactWidth()

        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = SearchResultTile.size
        layout.minimumInteritemSpacing = 20
        layout.minimumLineSpacing = 20
        collectionView.collectionViewLayout = layout
        collectionView.register(SearchResultItem.self, forItemWithIdentifier: SearchResultItem.identifier)
        collectionView.register(
            SearchResultsHeading.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader, withIdentifier: SearchResultsHeading.identifier
        )
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.setAccessibilityIdentifier("search.results")
        collectionView.isSelectable = true
        collectionView.onOpen = { [weak self] indexPath in self?.openResult(at: indexPath) }
        collectionView.onLeaveUpward = { [weak self] in self?.returnToField() }
        collectionView.onPointerExit = { [weak self] in
            guard let self, let held = heldResults else { return }
            show(held.results, of: held.query, closeCount: held.closeCount)
        }
        collectionView.backgroundColors = [.clear]
        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        // Results are content, not controls: they sit on an opaque surface, so they scroll
        // out of sight at the panel's own edges or under a line (`resultsTopEdge`), never at
        // an invisible one.
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .controlBackgroundColor
        scrollView.isHidden = true
        for edge in [resultsTopEdge, resultsBottomEdge] {
            edge.boxType = .separator
            edge.isHidden = true
        }
        // The bottom line comes and goes with the indexing row.
        resultsBottomEdge.alphaValue = 0
        emptyTitle.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        emptyDetail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        for label in [emptyTitle, emptyDetail] {
            label.textColor = .secondaryLabelColor
            label.alignment = .center
            label.preferredMaxLayoutWidth = 0
        }
        clearFiltersButton.controlSize = .small
        clearFiltersButton.target = self
        clearFiltersButton.action = #selector(clearFilters)
        emptyView.orientation = .vertical
        emptyView.alignment = .centerX
        emptyView.spacing = 4
        emptyView.setViews([emptyTitle, emptyDetail, clearFiltersButton], in: .top)
        emptyView.setCustomSpacing(Self.rowSpacing, after: emptyDetail)
        emptyView.isHidden = true

        indexingLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        indexingLabel.textColor = .secondaryLabelColor
        // The sentence takes the room beside the bar and goes on in more lines where a
        // language needs them; it is never cut short.
        indexingLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        indexingLabel.preferredMaxLayoutWidth = 0
        indexingProgress.style = .bar
        indexingProgress.controlSize = .small
        indexingProgress.isIndeterminate = false
        indexingProgress.minValue = 0
        indexingProgress.maxValue = 1
        indexingRow.orientation = .horizontal
        indexingRow.alignment = .centerY
        indexingRow.spacing = Self.rowSpacing
        // The words start at the panel's left padding like the rows above, and the bar ends
        // at its right padding: a status row with both ends on the panel's own margins.
        indexingRow.setViews([indexingLabel], in: .leading)
        // The indexing's progress in detail is in Settings, Search, which the link opens.
        let detailsButton = NSButton(title: String(localized: "Details…", comment: "A link beside the search panel's note on indexing: opens Settings at Search, which shows how far indexing has come."), target: self, action: #selector(openSearchSettings))
        detailsButton.isBordered = false
        detailsButton.controlSize = .small
        detailsButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detailsButton.contentTintColor = .linkColor
        detailsButton.setContentHuggingPriority(.required, for: .horizontal)
        detailsButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        indexingRow.setViews([detailsButton, indexingProgress], in: .trailing)
        indexingRow.isHidden = true
        indexingRow.alphaValue = 0
        for subview in [fieldRow, filterRow, scrollView, resultsTopEdge, resultsBottomEdge, emptyView, indexingRow] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(subview)
        }
        // Trailing and bottom edges give way only to required constraints, so the layout
        // stays valid while the panel is briefly as small as the search button during the
        // transition, and holds against everything else the rest of the time.
        func yielding(_ constraint: NSLayoutConstraint) -> NSLayoutConstraint {
            constraint.priority = NSLayoutConstraint.Priority(999)
            return constraint
        }
        for edge in [resultsTopEdge, resultsBottomEdge] {
            NSLayoutConstraint.activate([
                edge.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                yielding(edge.trailingAnchor.constraint(equalTo: content.trailingAnchor)),
                edge.heightAnchor.constraint(equalToConstant: 1),
            ])
        }
        NSLayoutConstraint.activate([
            fieldRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.padding),
            // The row ends at the panel's padding as it begins at it: its last glyph is as
            // far from the right edge as its first is from the left.
            yielding(fieldRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.padding)),
            fieldRow.topAnchor.constraint(equalTo: content.topAnchor, constant: Self.padding),
            filterRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.padding),
            filterRow.topAnchor.constraint(equalTo: fieldRow.bottomAnchor, constant: Self.rowSpacing),
            yielding(filterRow.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -Self.padding)),
            // Results begin one padding below the filters: the same space the filters keep
            // from the panel's left edge, and from its bottom edge when the panel is compact.
            scrollView.topAnchor.constraint(equalTo: filterRow.bottomAnchor, constant: Self.padding),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            yielding(scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor)),
            indexingRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.padding),
            yielding(indexingRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.padding)),
            yielding(indexingRow.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Self.rowSpacing)),
            indexingProgress.widthAnchor.constraint(equalToConstant: 120),
            resultsTopEdge.topAnchor.constraint(equalTo: scrollView.topAnchor),
            resultsBottomEdge.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
            emptyView.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            emptyView.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: Self.padding),
            emptyView.topAnchor.constraint(equalTo: filterRow.bottomAnchor, constant: Self.padding + 48),
        ])
        let bottom = yielding(scrollView.bottomAnchor.constraint(equalTo: content.bottomAnchor))
        resultsBottom = bottom
        resultsBottomAboveIndexing = yielding(scrollView.bottomAnchor.constraint(equalTo: indexingRow.topAnchor, constant: -Self.rowSpacing))
        bottom.isActive = true
    }

    // MARK: Layout

    private var isExpanded: Bool { !query.isEmpty }

    /// The compact panel's height: just tall enough for the field and the filters, with the
    /// same padding below the filters as beside them.
    ///
    /// Measured once, when the rows are built. Measuring a view lays it out, and this height
    /// is asked for at any time, also in the middle of a layout pass, where AppKit does not
    /// allow another one to start.
    private var compactHeight: CGFloat = 0

    /// The compact panel's width: its own, or wider where the filters need more in a language
    /// with longer words or while the model button says more. Measured, as the height is,
    /// when the rows are built and when the model button's title changes, never during a
    /// layout pass.
    private var compactWidth = SearchPanelView.compactSize.width

    private func measureCompactWidth() {
        compactWidth = max(Self.compactSize.width, (Self.padding + filterRow.fittingSize.width + Self.padding).rounded(.up))
    }

    /// The frame the panel should have at rest, given its anchor, its contents and the room available.
    var restingFrame: NSRect {
        // Before the first layout the superview has no size, and insetting an empty
        // rectangle gives the null rectangle, whose origin is infinite.
        guard let superview, superview.bounds.width > 40, superview.bounds.height > 40 else { return frame }
        var available = superview.bounds.insetBy(dx: 20, dy: 20)
        available.origin.y += bottomInset
        available.size.height -= bottomInset
        var size = isExpanded ? Self.expandedSize : NSSize(width: compactWidth, height: compactHeight)
        size.width = min(size.width, available.width)
        size.height = min(size.height, available.height)
        // Keep the top edge where the user put it, as far as the panel still fits on screen.
        let top = min(max(anchor.y, available.minY + size.height), available.maxY)
        let x = min(max(anchor.x - size.width / 2, available.minX), available.maxX - size.width)
        return NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
    }

    private func updateFrame(animated: Bool = false) {
        guard superview != nil, !isTransitioning else { return }
        let target = restingFrame
        guard animated, target.size != frame.size else {
            frame = target
            return
        }
        animate(duration: 0.22) { self.frame = target }
    }

    /// Animates changes to the panel's frame and content. The panel, its glass and the
    /// content inside take each step of the animation together (see the redraw policy set
    /// in `init`), so they cannot drift apart.
    private func animate(duration: TimeInterval, _ changes: () -> Void, completion: @escaping @MainActor () -> Void = {}) {
        runningAnimationCount += 1
        motion.animate(duration, {
            changes()
            layoutSubtreeIfNeeded()
        }, {
            completion()
            self.runningAnimationCount -= 1
            guard self.runningAnimationCount == 0 else { return }
            let waiting = self.waitingForRest.values
            self.waitingForRest = [:]
            waiting.forEach { $0.resume() }
        })
    }

    /// The animations under way, and what waits for them all to end.
    private var runningAnimationCount = 0
    private var waitingForRest: [UUID: CheckedContinuation<Void, Never>] = [:]

    // The glass always fills the panel. It keeps a capsule shape while the panel is small
    // and settles at the panel's radius as it grows, so it can start and end as the
    // search button's shape.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        glass.frame = bounds
        glass.cornerRadius = min(Self.cornerRadius, newSize.height / 2)
    }

    // MARK: Transition

    /// Puts the panel on screen in its resting state at once, abandoning any transition
    /// still under way. Used whenever the panel must be shown from a clean slate.
    func showAtRest() {
        transitionGeneration += 1
        isTransitioning = false
        isHidden = false
        settle(frame: restingFrame, contentAlpha: 1)
    }

    /// Shows the panel by growing it out of `sourceFrame`, the frame of the search button
    /// in the superview's coordinates, so the button appears to become the panel.
    func expand(from sourceFrame: NSRect) {
        let generation = beginTransition()
        isHidden = false
        settle(frame: sourceFrame, contentAlpha: 0)
        // The starting frame must reach the screen before the animation is set up, or the
        // animation would start from wherever the panel was shown last.
        CATransaction.flush()
        let target = restingFrame
        animate(duration: 0.3) {
            self.frame = target
            self.content.alphaValue = 1
        } completion: {
            guard generation == self.transitionGeneration else { return }
            self.isTransitioning = false
            self.updateFrame()
        }
    }

    /// Hides the panel by shrinking it into `destinationFrame`, the frame of the search
    /// button, then calls `completion` so the button can take its place.
    func collapse(to destinationFrame: NSRect, completion: @escaping () -> Void) {
        collectionView.cancelPress()
        recentIndexing.end()
        let generation = beginTransition()
        animate(duration: 0.26) {
            self.frame = destinationFrame
            self.content.alphaValue = 0
        } completion: {
            // A newer transition, or `showAtRest()`, owns the panel now; leave it alone.
            if generation == self.transitionGeneration {
                self.isTransitioning = false
                self.isHidden = true
                self.settle(frame: self.restingFrame, contentAlpha: 1)
            }
            completion()
        }
    }

    /// Starts a transition and returns its number. A transition's completion applies only
    /// if no other transition has started since.
    private func beginTransition() -> Int {
        transitionGeneration += 1
        isTransitioning = true
        return transitionGeneration
    }

    /// Sets the frame and the content's opacity immediately, without animation.
    private func settle(frame: NSRect, contentAlpha: CGFloat) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            self.frame = frame
            content.alphaValue = contentAlpha
            layoutSubtreeIfNeeded()
        }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        updateFrame()
    }

    override func mouseDown(with event: NSEvent) {
        let location = superview?.convert(event.locationInWindow, from: nil) ?? .zero
        dragOffset = CGPoint(x: anchor.x - location.x, y: anchor.y - location.y)
    }

    // While dragged, the panel shows where its home position is and snaps to it, one
    // axis at a time: centered horizontally, and at the default height.
    override func mouseDragged(with event: NSEvent) {
        guard let dragOffset, let superview else { return }
        let location = superview.convert(event.locationInWindow, from: nil)
        let guidePoint = Self.defaultAnchor(in: superview.bounds)
        var point = CGPoint(x: location.x + dragOffset.x, y: location.y + dragOffset.y)
        var snappedAxes: Set<NSEvent.GestureAxis> = []
        if abs(point.x - guidePoint.x) <= Self.snapDistance {
            point.x = guidePoint.x
            snappedAxes.insert(.horizontal)
        }
        if abs(point.y - guidePoint.y) <= Self.snapDistance {
            point.y = guidePoint.y
            snappedAxes.insert(.vertical)
        }
        let guideView = guideView ?? {
            let view = SearchPanelGuideView(motion: motion)
            view.fadeIn(in: superview, below: self)
            self.guideView = view
            return view
        }()
        // A tap on the trackpad each time the panel catches on a line.
        if !snappedAxes.subtracting(guideView.snappedAxes).isEmpty {
            TrackpadHaptics.performAlignment()
        }
        guideView.homeFrame = NSRect(x: guidePoint.x - frame.width / 2, y: guidePoint.y - frame.height, width: frame.width, height: frame.height)
        guideView.snappedAxes = snappedAxes
        anchor = point
        // The anchor is kept where the panel can stand, so that a drag past the edge of the
        // room is not saved, and the next drag moves the panel from where it is seen.
        anchor = CGPoint(x: restingFrame.midX, y: restingFrame.maxY)
    }

    override func mouseUp(with event: NSEvent) {
        guard dragOffset != nil else { return }
        dragOffset = nil
        guideView?.fadeOut()
        guideView = nil
        onAnchorChange?(anchor)
    }

    // MARK: Query

    func focusQuery() {
        window?.makeFirstResponder(field)
        loadCatalog()
        // The models for queries and the ranking model are loaded before a query is typed, so
        // that the first search does not wait for them, and kept while the panel is open,
        // however long it is before a search.
        Task(priority: .userInitiated) { [semanticIndex] in await semanticIndex.holdModelForQueries() }
        Task(priority: .userInitiated) { [pictureSearch] in await pictureSearch.holdModel() }
        Task(priority: .userInitiated) { [reranker] in await reranker.hold() }
        // Whatever was recorded since the last pass should be findable by the time a query is typed.
        Task(priority: .utility) { [semanticIndex] in await semanticIndex.indexRecent() }
        Task(priority: .userInitiated) { [library] in try? await library.indexWords() }
        // The frames of the last minutes that wait are done now, not when the Mac is idle.
        if !isHidden { recentIndexing.begin() }
    }

    /// The overlay closes: what the panel has done only while it is open ends.
    func willClose() {
        collectionView.cancelPress()
        recentIndexing.end()
        // The models go a minute after the last search.
        Task(priority: .userInitiated) { [semanticIndex] in await semanticIndex.letGoOfModelForQueries() }
        Task(priority: .userInitiated) { [pictureSearch] in await pictureSearch.letGoOfModel() }
        Task(priority: .userInitiated) { [reranker] in await reranker.letGo() }
    }

    /// Runs the current query again, after something it may match has changed.
    func refresh() {
        guard !query.isEmpty else { return }
        queryDidChange(debounced: false)
    }

    /// Runs the current query again and shows its answer at once, also under the pointer: what
    /// was deleted stays neither in the results nor among the suggestions.
    func recordingsWereDeleted() {
        heldResults = nil
        collectionView.cancelPress()
        loadCatalog()
        guard !query.isEmpty else { return }
        showsNextResultsAtOnce = true
        refresh()
    }

    func clear() {
        markedButton.state = .off
        setTokens([], text: "")
    }

    func controlTextDidChange(_ notification: Notification) {
        // The field removes tokens; it never adds one.
        let keys = Set(TextFieldTokens.keys(in: field))
        tokens.removeAll { !keys.contains($0.key) }
        updateQuery()
        queryDidChange(debounced: true)
    }

    /// The query of what the field and the Marked button hold.
    private func updateQuery() {
        query = SearchToken.query(text: TextFieldTokens.text(in: field), tokens: tokens, isLimitedToMarked: markedButton.state == .on)
        clearButton.isHidden = query.isEmpty && TextFieldTokens.text(in: field).isEmpty
        onTitleChange?(queryTitle)
    }

    /// The search in one line, as the search button says it while the panel is put away: the
    /// tokens' words and the words typed, in the order the field shows them, and Marked while
    /// the results are kept to marked moments. Empty while nothing is searched for.
    var queryTitle: String {
        let formatter = MomentFormatter()
        var parts = tokens.map { $0.title(formatter: formatter, appName: appName) }
        let text = TextFieldTokens.text(in: field).trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { parts.append(text) }
        if markedButton.state == .on { parts.append(markedButton.title) }
        return LocalizedText.names(parts)
    }

    /// Puts these tokens in the field, and the text after them when given, with the insertion
    /// point at the end, and searches.
    private func setTokens(_ newTokens: [SearchToken], text: String? = nil) {
        // A person is kept to only while the contacts may be read, whatever offered them.
        tokens = people.mayReadContacts() ? newTokens : newTokens.filter { $0.kind != .person }
        showTokens()
        if let text { TextFieldTokens.setText(text, in: field) }
        if let editor = field.currentEditor() { editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0) }
        updateQuery()
        queryDidChange(debounced: false)
    }

    /// Reads what the field offers as tokens: the apps and sites recorded, and the people the
    /// user had interactions with, while the app may read the contacts. Without them a person
    /// is only a handle, which the search does not offer. Only the latest reading is kept.
    private func loadCatalog() {
        catalogTask?.cancel()
        catalogTask = Task { await readCatalog() }
    }

    private func readCatalog() async {
        let apps = ((try? await library.applications()) ?? []).filter { !$0.bundleID.isEmpty }
            .map { (bundleID: $0.bundleID, name: AppCatalog.shared.name(for: $0.bundleID)) }
        let sites = (try? await library.sites()) ?? []
        let people = self.people.mayReadContacts() ? ((try? await self.people.people()) ?? []) : []
        guard !Task.isCancelled else { return }
        catalog = SearchSuggestions(apps: apps, sites: sites.map(\.host), people: people)
        peopleByHandle = Dictionary(people.flatMap { person in person.personHandles.map { ($0, person) } }) { first, _ in first }
        siteIcons = Dictionary(uniqueKeysWithValues: sites.compactMap { site in site.icon.flatMap(NSImage.init(data:)).map { (site.host, $0) } })
    }

    /// The contacts were allowed or refused: people are offered again or no more, and a person
    /// in the field goes with the permission.
    private func peopleAccessDidChange() {
        if !people.mayReadContacts() {
            // At once, not when the catalog is read again: no person is offered from here on.
            catalog.people = []
            peopleByHandle = [:]
            if tokens.contains(where: { $0.kind == .person }) { setTokens(tokens) }
        }
        loadCatalog()
    }

    /// Shows `tokens` in the field, with the text typed after them kept.
    private func showTokens() {
        let formatter = MomentFormatter()
        TextFieldTokens.set(
            tokens.map { token in
                let title = token.title(formatter: formatter, appName: appName)
                return TextFieldTokens.Token(key: token.key, title: title, image: image(for: token), accessibilityLabel: Self.accessibilityLabel(of: token.kind, title: title))
            },
            in: field
        )
    }

    /// What VoiceOver says of a token: its words and what kind of thing it keeps the search to.
    nonisolated static func accessibilityLabel(of kind: SearchToken.Kind, title: String) -> String {
        switch kind {
        case .app: String(localized: "App: \(title)", comment: "What VoiceOver says of a token in the search field that keeps the search to an app. The placeholder is the app's name.")
        case .site: String(localized: "Website: \(title)", comment: "What VoiceOver says of a token in the search field that keeps the search to a website. The placeholder is the site's address.")
        case .period: String(localized: "Date: \(title)", comment: "What VoiceOver says of a token in the search field that keeps the search to a day or days. The placeholder is the day or the range of days.")
        case .person: String(localized: "Person: \(title)", comment: "What VoiceOver says of a token in the search field that keeps the search to a person. The placeholder is the person's name.")
        }
    }

    /// Shows the tokens again when an app they show changed its name or icon, with the text
    /// typed after them and the insertion point kept.
    /// - Parameter changed: The apps that changed, by bundle identifier in lower case.
    private func appsDidChange(_ changed: Set<String>) {
        // The apps offered are found by their names, so a name known late is offered by it.
        catalog.apps = catalog.apps.map { app in
            changed.contains(app.bundleID.lowercased()) ? (app.bundleID, appName(app.bundleID)) : app
        }
        let shown = tokens.contains { token in
            switch token {
            case .app(let bundleID, _): changed.contains(bundleID.lowercased())
            case .person(let person): person.handles.contains { $0.handle.app.map(changed.contains) ?? false }
            case .site, .period: false
            }
        }
        guard shown else { return }
        let selection = field.currentEditor()?.selectedRange
        showTokens()
        if let selection, let editor = field.currentEditor(), NSMaxRange(selection) <= (editor.string as NSString).length {
            editor.selectedRange = selection
        }
    }

    private func appName(_ bundleID: String) -> String { AppCatalog.shared.name(for: bundleID) }

    /// The one person a message or call was with; `nil` with several or none known.
    private func person(in interaction: InteractionRecord) -> Person? {
        let people = Set(interaction.value.counterpartHandles.compactMap { peopleByHandle[$0] })
        return people.count == 1 ? people.first : nil
    }

    /// The picture of a token and of its suggestion: the app's icon, the site's icon, a
    /// calendar for days, or a person as Contacts draws one (`PersonAvatar`), badged with the
    /// app of the latest interaction with them.
    private func image(for token: SearchToken) -> NSImage? {
        let image: NSImage? = switch token {
        case .app(let bundleID, _): AppCatalog.shared.icon(for: bundleID)
        case .site(let host): siteIcons[host] ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        case .period: NSImage(systemSymbolName: "calendar", accessibilityDescription: nil)
        case .person(let person):
            PersonAvatar.image(
                picture: person.card?.picture, name: person.name,
                badge: person.handles[0].bundleID.map { AppCatalog.shared.icon(for: $0) }, side: Self.tokenImageSize.width
            )
        }
        guard let image, !image.isTemplate else { return image }
        // A picture is drawn at the size of the text, as a symbol is.
        let sized = image.copy() as? NSImage
        sized?.size = Self.tokenImageSize
        return sized
    }

    private static let tokenImageSize = NSSize(width: 16, height: 16)

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onCancel?()
            return true
        }
        let isLeft = commandSelector == #selector(NSResponder.moveLeft(_:))
        if isLeft || commandSelector == #selector(NSResponder.moveRight(_:)), control.stringValue.isEmpty {
            onArrowKey?(!isLeft)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            queryDidChange(debounced: false)
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            return enterResults()
        }
        return false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // A popover is a window of its own; it takes the panel's light or dark side.
        for place in popoverPlaces { place.setAppearance(effectiveAppearance) }
        matchSuggestionsAppearance()
    }

    @objc private func collapseButtonPressed() {
        onCollapse?()
    }

    /// The clear button: the words, the tokens and Marked go, and the field keeps the keyboard.
    @objc private func clearPressed() {
        clear()
        window?.makeFirstResponder(field)
    }

    @objc private func toggleMarked() {
        updateQuery()
        queryDidChange(debounced: false)
    }

    @objc private func showSearchModel() {
        guard !modelPopover.isShown else { return modelPopover.close() }
        let controller = NSViewController()
        let status = ModelStatusView(store: searchModel, wording: .search, width: 260)
        status.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(status)
        NSLayoutConstraint.activate([
            status.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            status.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14),
            status.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            status.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
        ])
        controller.view = container
        modelPopover.show(controller, relativeTo: modelButton.bounds, of: modelButton, preferredEdge: .minY)
    }

    /// The note stands at the end of the filters' row while there is something to say: the model is
    /// missing or on its way. Once installed, search simply finds more and the button goes.
    private func searchModelDidChange() {
        switch searchModel.state {
        case .notDownloaded:
            modelButton.title = String(localized: "Search Model Not Downloaded", comment: "The search panel's note, apart from the filters, while the search model, which finds text by meaning, is not downloaded. A click shows how to download it.")
            modelButton.isHidden = false
        case .waiting(_, .constrainedNetwork), .waiting(_, .expensiveNetwork):
            modelButton.title = String(localized: "Download Paused", comment: "The search panel's model button while the download of the search model is paused.")
            modelButton.isHidden = false
        case .downloading(let fraction), .waiting(let fraction, _):
            modelButton.title = String(localized: "Downloading \(fraction.formatted(.percent.precision(.fractionLength(0))))", comment: "The search panel's model button while the search model downloads: how much is done, as a percentage.")
            modelButton.isHidden = false
        case .installing:
            modelButton.title = String(localized: "Preparing…", comment: "The search panel's model button while the downloaded search model is made ready.")
            modelButton.isHidden = false
        case .installed:
            modelButton.isHidden = true
            if !query.isEmpty { queryDidChange(debounced: false) }
        }
        measureCompactWidth()
        updateFrame()
    }

    /// Called to open Settings at a place.
    var onOpenSettings: ((SettingsDestination) -> Void)?

    @objc private func openSearchSettings() {
        onOpenSettings?(SettingsDestination(.search))
    }

    @objc private func showAppFilter() {
        Task { [weak self] in
            guard let self else { return }
            let applications = ((try? await library.applications()) ?? []).filter { !$0.bundleID.isEmpty }
                .map { (bundleID: $0.bundleID, name: AppCatalog.shared.name(for: $0.bundleID)) }
            let controller = AppFilterViewController(applications: applications, selection: query.bundleIDs, catalog: .shared)
            controller.onChange = { [weak self] chosen in
                guard let self else { return }
                // The apps ticked are the app tokens: those unticked go, those ticked are added after the rest.
                var next = tokens.filter { token in
                    guard case .app(let bundleID, _) = token else { return true }
                    return chosen.contains(bundleID)
                }
                for application in applications where chosen.contains(application.bundleID) {
                    next = SearchToken.adding(.app(bundleID: application.bundleID, name: application.name), to: next)
                }
                setTokens(next)
            }
            appFilterPopover.show(controller, relativeTo: appsButton.bounds, of: appsButton, preferredEdge: .minY)
        }
    }

    private func queryDidChange(debounced: Bool) {
        searchTask?.cancel()
        let query = query
        setSearching(!query.isEmpty)
        searchTask = Task {
            if debounced { try? await clock.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled else { return }
            // What is indexed while the search runs may be missing from its answer.
            let lacksRecentFrames = !query.isEmpty && recentIndexing.isLacking
            let signpost = Self.signposter.beginInterval("Search")
            defer { Self.signposter.endInterval("Search", signpost) }
            // A search that failed is not a search that found nothing, and must not read as one.
            let found: SearchResults?
            do {
                let chosen = try await library.queryForSearch(query, spelling: spelling, asTyped: false, withPictures: true)
                found = try await SearchResults.find(query, using: chosen, in: library, semanticIndex: semanticIndex, pictureSearch: pictureSearch)
            } catch {
                found = nil
            }
            guard !Task.isCancelled else { return }
            show(found?.ordered ?? [], of: query, closeCount: nil)
            if let ranked = try? await found?.reranked(by: reranker, in: library) {
                guard !Task.isCancelled else { return }
                let results = ranked.ordered
                show(results, of: query, closeCount: Self.closeCount(in: results))
            }
            guard !Task.isCancelled else { return }
            setSearching(false)
            showEmpty(failed: found == nil, of: query)
            followIndexing(wasIncomplete: lacksRecentFrames)
        }
    }

    /// One heading can divide the list only when all close matches come first.
    /// A close match for the words typed can follow a less certain correction.
    nonisolated static func closeCount(in results: [SearchResult]) -> Int? {
        let count = results.prefix(while: \.isJudgedClose).count
        return results.dropFirst(count).contains(where: \.isJudgedClose) ? nil : count
    }

    /// Says that the search found nothing, or failed, while the list is empty. With filters it
    /// names the ones that keep the search to part of what was recorded and offers Clear
    /// Filters; without, it names the words searched for and what to try.
    private func showEmpty(failed: Bool, of query: SearchQuery) {
        emptyView.isHidden = !results.isEmpty || query.isEmpty
        guard !emptyView.isHidden else { return }
        let filters = filterNames
        clearFiltersButton.isHidden = failed || filters.isEmpty
        emptyDetail.isHidden = failed
        if failed {
            emptyTitle.stringValue = String(localized: "Search isn’t available right now.", comment: "Shown in the search panel when the search failed.")
        } else if !filters.isEmpty {
            emptyTitle.stringValue = String(localized: "search.noResults", defaultValue: "No Results", comment: "The title the search panel shows when nothing was found with filters.")
            emptyDetail.stringValue = String(localized: "Filtered by \(filters.formatted(.list(type: .and)))", comment: "Under No Results in the search panel: what keeps the search to part of what was recorded. The placeholder is a list of apps, websites, days, people and “Marked”, written as the language writes a list.")
        } else {
            emptyTitle.stringValue = String(localized: "search.noResultsFor", defaultValue: "No Results for “\(query.text)”", comment: "The title the search panel shows when the words typed found nothing. The placeholder is the words; use the quotation marks of your language.")
            emptyDetail.stringValue = String(localized: "search.checkSpelling", defaultValue: "Check the spelling or try a new search.", comment: "Under the title that says the search panel found nothing for the words typed.")
        }
    }

    /// The names of the filters that keep the search to part of what was recorded: the
    /// tokens in the field's order, then Marked.
    private var filterNames: [String] {
        let formatter = MomentFormatter()
        return tokens.map { $0.title(formatter: formatter, appName: appName) } + (markedButton.state == .on ? [markedButton.title] : [])
    }

    /// Clear Filters: the tokens and Marked go, the words stay, and the field has the keyboard.
    @objc private func clearFilters() {
        markedButton.state = .off
        setTokens([])
        window?.makeFirstResponder(field)
    }

    /// Starts or stops the indicator. "No results" is an answer, so it stands only once the
    /// search has given its last.
    private func setSearching(_ searching: Bool) {
        isSearching = searching
        if searching {
            searchIndicator.startAnimation(nil)
            emptyView.isHidden = true
        } else {
            searchIndicator.stopAnimation(nil)
        }
    }

    /// Shows results in place of those shown. Results of another query replace the list.
    /// Results of the query already shown, from a later pass or a search run again, move the
    /// results that stay to their new places in one animation, so that a change of order is
    /// seen as one rather than as a jump; the heading comes and goes in the same animation.
    /// - Parameter closeCount: How many of the results, from the first, a model judged to
    ///   answer the query. A missing count means there is no single boundary to show.
    func show(_ newResults: [SearchResult], of query: SearchQuery, closeCount newCloseCount: Int?) {
        let oldResults = results
        let oldSplit = split
        let isSameQuery = resultsQuery == query && !oldResults.isEmpty && !newResults.isEmpty
        let newSplit = newCloseCount.map { min($0, newResults.count) } ?? newResults.count
        // A new list of the same results waits while the pointer is over them, so that no
        // result moves under it; it is shown once the pointer leaves. Only results added after
        // the last, with the heading where it was, move nothing.
        let movesNothing = newResults.starts(with: oldResults, by: { $0.id == $1.id }) && newSplit == oldSplit && oldSplit == oldResults.count
            && (newCloseCount == nil) == (closeCount == nil)
        if isSameQuery, collectionView.isPointerInside, !movesNothing, !showsNextResultsAtOnce {
            heldResults = (newResults, query, newCloseCount)
            return
        }
        showsNextResultsAtOnce = false
        heldResults = nil
        resultsQuery = query
        scrollView.isHidden = newResults.isEmpty
        for edge in [resultsTopEdge, resultsBottomEdge] { edge.isHidden = newResults.isEmpty }
        guard isSameQuery else {
            results = newResults
            closeCount = newCloseCount
            updateFrame(animated: true)
            collectionView.reloadData()
            return
        }
        let changes = Self.changes(from: oldResults.map(\.id), to: newResults.map(\.id))
        animate(duration: 0.3) {
            // The list the view counts from is the old one until the changes are made, so
            // the new one takes its place inside them.
            collectionView.animator().performBatchUpdates {
                self.results = newResults
                self.closeCount = newCloseCount
                self.collectionView.deleteItems(at: Set(changes.deleted.map { Self.indexPath(ofPlace: $0, split: oldSplit) }))
                self.collectionView.insertItems(at: Set(changes.inserted.map { Self.indexPath(ofPlace: $0, split: newSplit) }))
                for move in changes.moved {
                    self.collectionView.moveItem(
                        at: Self.indexPath(ofPlace: move.from, split: oldSplit), to: Self.indexPath(ofPlace: move.to, split: newSplit)
                    )
                }
            }
        }
        // A result already shown keeps its item, which is given the result anew: its marks,
        // its reasons and whether its app is shared may have changed.
        for indexPath in collectionView.indexPathsForVisibleItems() {
            guard let item = collectionView.item(at: indexPath) as? SearchResultItem else { continue }
            configure(item, with: results[place(of: indexPath)])
        }
        // A heading already shown keeps its view too; whether any result is close may have changed.
        for view in collectionView.visibleSupplementaryViews(ofKind: NSCollectionView.elementKindSectionHeader) {
            (view as? SearchResultsHeading)?.show(noneClose: split == 0)
        }
    }

    /// The apps that more than one recorded result is of.
    nonisolated static func sharedApps(in results: [SearchResult]) -> Set<String> {
        var counts: [String: Int] = [:]
        for result in results where result.interaction == nil {
            if let bundleID = result.frame?.bundleID, !bundleID.isEmpty { counts[bundleID, default: 0] += 1 }
        }
        return Set(counts.filter { $0.value > 1 }.keys)
    }

    /// The display the overlay is on, which the results recorded on another one name.
    var shownDisplayID: UInt32? {
        didSet {
            guard shownDisplayID != oldValue else { return }
            for indexPath in collectionView.indexPathsForVisibleItems() {
                (collectionView.item(at: indexPath) as? SearchResultItem)?.displayName = displayName(of: results[place(of: indexPath)])
            }
        }
    }

    /// The name of the display a result's moment was recorded on, when it is not the overlay's:
    /// the name the system gives it while it is connected, or its number.
    private func displayName(of result: SearchResult) -> String? {
        guard let displayID = result.frame?.displayID, let shownDisplayID, displayID != shownDisplayID else { return nil }
        return Self.name(ofDisplay: displayID, among: NSScreen.screens.compactMap { screen in screen.displayID.map { ($0, screen.localizedName) } })
    }

    /// A display's name among the displays connected, by identifier, or its number.
    nonisolated static func name(ofDisplay displayID: UInt32, among connected: [(id: UInt32, name: String)]) -> String {
        connected.first { $0.id == displayID }?.name
            ?? String(localized: "Display \(String(displayID))", comment: "A display the system no longer names, by the number the system gave it.")
    }

    /// Whether a result's name line gives its window's title rather than its app's name.
    private func namesWindow(_ result: SearchResult) -> Bool {
        result.frame.map { sharedApps.contains($0.bundleID) } ?? false
    }

    /// The place in `results` where the results under the heading begin: the end of the list
    /// while no heading is shown.
    private var split: Int { closeCount.map { min($0, results.count) } ?? results.count }

    /// Where the grid shows the result at `place` of the list: the results judged close, or
    /// every result before the second stage, in the first section; the rest in the second.
    nonisolated static func indexPath(ofPlace place: Int, split: Int) -> IndexPath {
        place < split ? IndexPath(item: place, section: 0) : IndexPath(item: place - split, section: 1)
    }

    /// The place in `results` of the result the grid shows at `indexPath`.
    private func place(of indexPath: IndexPath) -> Int {
        indexPath.section == 0 ? indexPath.item : split + indexPath.item
    }

    /// How one list of results becomes another: the places of the old list that go, the
    /// places of the new list that come, and for each result in both, its old place and its
    /// new one. Every result in both is named, also one whose place number stays: a batch
    /// update would otherwise take it to have shifted with the items removed and added before it.
    nonisolated static func changes<ID: Hashable>(from old: [ID], to new: [ID]) -> (deleted: [Int], inserted: [Int], moved: [(from: Int, to: Int)]) {
        let newPlaces = Dictionary(new.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let oldPlaces = Dictionary(old.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let deleted = old.indices.filter { newPlaces[old[$0]] == nil }
        let inserted = new.indices.filter { oldPlaces[new[$0]] == nil }
        let moved = old.indices.compactMap { place in newPlaces[old[place]].map { (from: place, to: $0) } }
        return (deleted, inserted, moved)
    }

    /// Returns once the panel is at rest: what the field offers as tokens is read, the search
    /// in progress has shown its results, the line about the index of words has caught up with
    /// it, and every animation has ended; or once the task that waits is cancelled.
    func settled() async {
        // A newer reading of the catalog cancels the one awaited, which then sets nothing, so
        // the wait goes on to the newest.
        while let task = catalogTask {
            await task.value
            if catalogTask == task { break }
        }
        await searchTask?.value
        await indexingTask?.value
        guard runningAnimationCount > 0 else { return }
        // An animation of the system's motion ends with the displays' frames: while they
        // sleep it does not end, so a wait that is cancelled stops waiting.
        let waiter = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { waitingForRest[waiter] = $0 }
        } onCancel: {
            Task { @MainActor in self.waitingForRest.removeValue(forKey: waiter)?.resume() }
        }
    }

    /// Shows how far indexing has come while a search is answered without part of what was
    /// recorded, and runs the query again once nothing is lacking.
    /// - Parameter wasIncomplete: Whether the search just answered began while part was lacking.
    private func followIndexing(wasIncomplete: Bool) {
        indexingTask?.cancel()
        indexingTask = Task {
            var wasIncomplete = wasIncomplete
            while !Task.isCancelled {
                let indexing = query.isEmpty ? nil : await indexingState()
                guard !Task.isCancelled else { return }
                showIndexing(indexing)
                guard indexing != nil else { break }
                wasIncomplete = true
                try? await clock.sleep(for: .milliseconds(500))
            }
            if wasIncomplete, !Task.isCancelled, !query.isEmpty { queryDidChange(debounced: false) }
        }
    }

    /// What searches are answered without while indexing goes on.
    enum IndexingNote: Equatable {
        /// The index of words lacks entries, or frames of the last minutes wait for their text:
        /// recordings in general are still being prepared for search, whatever else waits too.
        case indexing
        /// Only the pictures of the last minutes wait to be looked at, as they do for some
        /// seconds after search opens.
        case recentPictures
    }

    /// How far the indexing has come that searches are answered without, and what it is: the
    /// index of words while it lacks entries, or else the frames of the last minutes while
    /// they wait. `nil` when searches lack nothing of the two.
    private func indexingState() async -> (fraction: Double, note: IndexingNote)? {
        if let words = await library.wordIndexProgress() {
            return (words.totalCount > 0 ? Double(words.addedCount) / Double(words.totalCount) : 0, .indexing)
        }
        guard let recent = await recentIndexing.progress() else { return nil }
        return (recent.fraction, recent.isPicturesOnly ? .recentPictures : .indexing)
    }

    /// Shows the indexing row with its bar and its note, or hides it when `nil`. The row
    /// fades while the results make room for it or take its room, and the line along the
    /// results' bottom edge fades with it.
    func showIndexing(_ state: (fraction: Double, note: IndexingNote)?) {
        let isShown = state != nil
        if let state {
            indexingProgress.doubleValue = state.fraction
            indexingLabel.stringValue = switch state.note {
            case .indexing:
                String(localized: "Some search results may not be available while \(LocalizedText.appName) is indexing.", comment: "A note at the foot of the search panel while recordings are still being prepared for search. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")
            case .recentPictures:
                String(localized: "Some search results from the last few minutes may not be available yet.", comment: "A note at the foot of the search panel for some seconds after it opens, while what the pictures of the screen show in the last minutes is still being looked at: a search by what a picture shows may miss those minutes. Their text is already searched.")
            }
        }
        guard isIndexingShown != isShown else { return }
        isIndexingShown = isShown
        if isShown { indexingRow.isHidden = false }
        animate(duration: 0.22) {
            for view in [indexingRow, resultsBottomEdge] { view.alphaValue = isShown ? 1 : 0 }
            // Deactivated first, so that the two are never both in force.
            (isShown ? resultsBottom : resultsBottomAboveIndexing)?.isActive = false
            (isShown ? resultsBottomAboveIndexing : resultsBottom)?.isActive = true
        } completion: {
            // Shown again since: the row stays.
            if !self.isIndexingShown { self.indexingRow.isHidden = true }
        }
    }

    // MARK: Results

    // The grid has two sections: the results judged close, or every result before the second
    // stage, and the results under the heading. A section with no results takes no room.

    func numberOfSections(in collectionView: NSCollectionView) -> Int { 2 }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        section == 0 ? split : results.count - split
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: SearchResultItem.identifier, for: indexPath) as! SearchResultItem
        item.isEmphasized = self.collectionView.isEmphasized
        configure(item, with: results[place(of: indexPath)])
        return item
    }

    /// Gives an item its result and what the panel knows of it: the one way an item is set,
    /// made or kept.
    private func configure(_ item: SearchResultItem, with result: SearchResult) {
        item.configure(
            with: result, person: result.interaction.flatMap(person(in:)), namesWindow: namesWindow(result), displayName: displayName(of: result),
            image: { [imageProvider] in try await imageProvider.image(for: $0) }
        )
    }

    func collectionView(
        _ collectionView: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind, at indexPath: IndexPath
    ) -> NSView {
        let view = collectionView.makeSupplementaryView(ofKind: kind, withIdentifier: SearchResultsHeading.identifier, for: indexPath)
        (view as? SearchResultsHeading)?.show(noneClose: split == 0)
        return view
    }

    func collectionView(_ collectionView: NSCollectionView, layout: NSCollectionViewLayout, referenceSizeForHeaderInSection section: Int) -> NSSize {
        section == 1 && closeCount != nil && split < results.count
            ? NSSize(width: collectionView.bounds.width, height: SearchResultsHeading.height(noneClose: split == 0)) : .zero
    }

    func collectionView(_ collectionView: NSCollectionView, layout: NSCollectionViewLayout, insetForSectionAt section: Int) -> NSEdgeInsets {
        guard self.collectionView(collectionView, numberOfItemsInSection: section) > 0 else { return NSEdgeInsetsZero }
        // Under the heading, the results begin closer to it than a result to the row above,
        // so the heading reads as theirs.
        let top = section == 1 && closeCount != nil ? Self.padding / 2 : Self.padding
        return NSEdgeInsets(top: top, left: Self.padding, bottom: Self.padding, right: Self.padding)
    }

    /// A result opens the timeline at its moment, which an interaction this Mac did not
    /// record does not have: it can be selected, so that the keyboard moves past it, but
    /// not opened.
    private func openResult(at indexPath: IndexPath) {
        let result = results[place(of: indexPath)]
        guard result.frame != nil || result.interaction == nil else { return }
        onSelectResult?(result)
    }

    /// Down Arrow in the field: the keyboard goes to the results, with the first selected.
    /// Returns whether there was one.
    private func enterResults() -> Bool {
        guard !results.isEmpty, !scrollView.isHidden else { return false }
        let first = Self.indexPath(ofPlace: 0, split: split)
        guard window?.makeFirstResponder(collectionView) == true else { return false }
        collectionView.selectionIndexPaths = [first]
        collectionView.scrollToItems(at: [first], scrollPosition: .nearestHorizontalEdge)
        return true
    }

    /// Up Arrow from the first row of results: the keyboard goes back to the field, with the
    /// insertion point at the end of its text.
    private func returnToField() {
        collectionView.selectionIndexPaths = []
        guard window?.makeFirstResponder(field) == true, let editor = field.currentEditor() else { return }
        editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
    }
}

// MARK: - Suggestions

extension SearchPanelView: NSTextSuggestionsDelegate {
    typealias SuggestionItemType = SearchSuggestions.Suggestion

    func textField(_ textField: NSTextField, provideUpdatedSuggestions responseHandler: @escaping (ItemResponse) -> Void) {
        let formatter = MomentFormatter()
        let sections = catalog.suggestions(for: TextFieldTokens.text(in: field), excluding: tokens, formatter: formatter)
        responseHandler(ItemResponse(itemSections: sections.map { section in
            ItemSection(title: Self.title(of: section.kind), items: section.suggestions.map { suggestion in
                var item: Item
                if case .person(let person) = suggestion.token {
                    // A person's row says what identifies them under their name, as Messages
                    // and Mail show the address of a name they suggest.
                    item = Item(representedValue: suggestion, title: person.title(appName: appName))
                    item.secondaryTitle = person.detail(appName: appName)
                } else {
                    item = Item(representedValue: suggestion, title: suggestion.token.title(formatter: formatter, appName: appName))
                }
                item.image = image(for: suggestion.token)
                return item
            })
        }))
        matchSuggestionsAppearance()
    }

    /// The system's list of suggestions is a child window of the field's window, there as soon
    /// as the response is given, and it takes the app's light or dark side. It takes the
    /// panel's instead, as the field it belongs to has.
    private func matchSuggestionsAppearance() {
        for child in window?.childWindows ?? [] where child.className.hasSuffix("_NSSuggestionsMenuWindow") {
            child.appearance = effectiveAppearance
        }
    }

    /// The words typed stay as typed while the suggestions are gone through: a suggestion
    /// becomes a token only once chosen.
    func textField(_ textField: NSTextField, textCompletionFor item: Item) -> String? { nil }

    /// A suggestion chosen becomes a token in place of the words that began it.
    func textField(_ textField: NSTextField, didSelect item: Item) {
        let suggestion = item.representedValue
        // A person offered before the contacts were refused is not taken, and the words stay.
        guard suggestion.token.kind != .person || people.mayReadContacts() else { return }
        let text = String(TextFieldTokens.text(in: field).dropLast(suggestion.replacedCount))
        setTokens(SearchToken.adding(suggestion.token, to: tokens), text: String(text.reversed().drop(while: \.isWhitespace).reversed()))
    }

    /// The heading of the suggestions of a kind.
    nonisolated static func title(of kind: SearchToken.Kind) -> String {
        switch kind {
        case .period: String(localized: "Dates", comment: "A heading of the suggestions under the search field: days to keep the search to.")
        case .app: Self.appsTitle
        case .site: String(localized: "Websites", comment: "A heading of the suggestions under the search field: websites to keep the search to.")
        case .person: String(localized: "People", comment: "A heading of the suggestions under the search field: people to keep the search to.")
        }
    }
}
