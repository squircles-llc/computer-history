import AppKit
import os

/// The contents of the timeline overlay: the recorded frame, the timeline strip with its
/// controls, and the search panel.
final class TimelineViewController: NSViewController {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Timeline", category: "Timeline")

    // Words used in more than one place of the timeline.
    private static var searchTitle: String { SystemString.search.text }
    static var nowTitle: String { String(localized: "Now", comment: "The timeline's time button while the present moment is shown.") }
    private static var playTitle: String { String(localized: "Play", comment: "A button of the timeline that plays the recording from the moment shown.") }
    private static var getInfoTitle: String { String(localized: "Get Info", comment: "A button and command of the timeline that shows the info of the moment shown.") }
    private static var unableToLoadRecording: String {
        String(localized: "Unable to Load Recording", comment: "Shown over the timeline when the recording of the moment shown cannot be read.")
    }
    static var markerAdded: String { String(localized: "Marker Added", comment: "Shown briefly after the user added a marker.") }
    static var markerDeleted: String { String(localized: "Marker Deleted", comment: "Shown briefly after the user deleted a marker.") }
    static var addMarkerTitle: String { String(localized: "Add Marker", comment: "A command that adds a marker at the moment shown, to find it again.") }
    static var deleteMarkerTitle: String { String(localized: "Delete Marker", comment: "A command that deletes the marker at the moment shown.") }

    /// Called when the overlay should close.
    var onClose: (() -> Void)?
    /// Called to open Settings, at a place or where it was left.
    var onOpenSettings: ((SettingsDestination?) -> Void)?
    /// Shows a save panel in front and calls back with the answer.
    var beginSavePanel: ((NSSavePanel, @escaping (NSApplication.ModalResponse) -> Void) -> Void)?
    /// Shows an error in an alert in front.
    var presentError: ((any Error) -> Void)?
    /// Called to ask the user something over the overlay.
    var ask: ((NSAlert) async -> NSApplication.ModalResponse)?
    /// Recordings were deleted while the overlay was closed: what it kept can be of them.
    private var keepsDeletedRecordings = false

    private let services: AppServices
    /// Confirms what an action did, on the screen the user is at.
    private let toasts: ToastPresenter
    /// The reading whose shortfall was last shown (`FrameView.readingNumber`), so that each is
    /// shown once.
    private var toldReading: Int?
    /// Whether the picture shown is the one of the moment under the playhead: not from the
    /// playhead's move until that moment's picture is shown, so that nothing is told of a
    /// picture about to be replaced.
    private var isPictureOfPlayhead = false
    private let frameView: FrameView
    /// The space reserved below a recorded picture at the last layout, or nil in the ordinary view.
    private var theaterInset: CGFloat?
    private lazy var pauseView = PauseView(motion: services.motion)
    /// Stands in for the frame when it cannot be read, and for the timeline when it
    /// cannot be loaded.
    private lazy var noticeView = PauseView(motion: services.motion)
    /// The frame that was found unreadable, so that it is not tried again at every movement.
    private var unreadableFrame: FrameReference?
    /// Whether the last attempt to load the timeline failed.
    private var hasLoadFailed = false
    /// A break in screen recording, by the pictures at its two ends.
    private struct Pause: Hashable {
        let start: Date
        /// A pause still in progress has no second picture yet.
        let end: Date?
    }
    /// The pause whose pictures `pauseView` holds.
    private var shownPause: Pause?
    /// What the cover of a pause shows besides its caption: the blurred pictures of its two
    /// ends, and the pictures on either side of its middle, which its buttons go to.
    private enum PausePictures {
        case loading(Task<Void, Never>)
        case ready(before: CGImage?, after: CGImage?, recordings: Library.ScreenRecordings?)
    }
    /// The pictures of the pauses the playhead can be in next (`TimelineLayout.pictureGaps(nearest:)`),
    /// read before it is in one: a pause is shown whole from the moment the playhead enters it.
    private var pausePictures: [Pause: PausePictures] = [:]
    /// The pause that holds the moment the overlay is about to go to, whose pictures are
    /// read like those of the pauses beside the playhead.
    private var destinationPause: Pause?
    private var isPauseShown = false
    private lazy var stripView = TimelineStripView(motion: services.motion)
    /// The soft edge at the bottom of the screen that the timeline's ticks stand on.
    private let edgeEffect = TimelineEdgeEffectView()
    /// The display the overlay covers.
    private var displayID: CGDirectDisplayID?
    /// The size the overlay was last laid out at.
    private var laidOutSize = CGSize.zero
    /// Drives the live picture at "Now" in Cinema Mode, while it runs.
    private var liveLink: CADisplayLink?
    /// Takes the live picture's images; capture gives it while the screen is recorded.
    private var liveSource: (@Sendable () async throws -> ScreenImage)?
    /// Counts the runs of the live picture, so that an image of an earlier run is not shown.
    private var liveRun = 0
    /// The images asked for and not yet answered: one being composed, one being prepared.
    private var liveRequestsInFlight = 0
    private var liveRequestNumber = 0
    private var liveShownNumber = 0
    /// Images in a row that could not be taken.
    private var liveFailures = 0
    private var isLiveShown = false
    /// Whether Cinema Mode was switched off at "Now" and the live picture is on its way
    /// back to the size of the desktop.
    private var isLiveExiting = false
    /// While the picture moves into the room or back out of it, it stays as it is, like a
    /// recorded frame: a new picture of the whole display in every frame of the move
    /// makes the move uneven.
    private var liveHeldUntil = ContinuousClock.now
    /// The glass controls in the row above the timeline.
    private var glassControls: [NSView] { [searchPill, playbackControls.play, playbackControls.time, playbackControls.now, zoomControl, textButton, infoButton, moreButton] }
    /// Everything of glass that floats over the picture, in groups of neighbours. Each
    /// group is light or dark by what is really under it (see `toneViews`). Neighbours
    /// turn together, as grouped glass does in the system, and the window server reports
    /// the brightness in time only for a handful of places at once.
    private var floatingGlass: [[NSView]] {
        [[searchPill], [playbackControls.play, playbackControls.time, playbackControls.now], [zoomControl, textButton, infoButton, moreButton], [pictureLabel], [recordingNotice], [searchPanel]]
    }
    /// Under each group of `floatingGlass`, in its place, a view that says whether what is
    /// under it is light or dark: a recorded picture, the black around it, the dimmed
    /// picture of a pause, or the live desktop at "Now".
    private var toneViews: [(glass: [NSView], tone: BackdropToneView)] = []
    /// Has the brightness under the edge and under each of `toneViews` measured again
    /// and again while the overlay is shown.
    private var brightnessTimer: Timer?
    /// Says, over the picture, why it is older than the moment shown, in a stretch without
    /// recording too short to be a pause, or why the search result opened was found.
    private let pictureLabel = PictureLabel()
    /// The search result opened, while the frame shown is still its frame: its lines are
    /// marked on the picture, and the label says why it was found where they cannot.
    private var openedResult: SearchResult? {
        didSet {
            frameView.highlights = openedResult?.matches ?? []
            updatePictureLabel()
        }
    }
    /// Says at "Now" why the screen is not being recorded, with the action that changes it.
    private let recordingNotice = RecordingNotice()
    /// Observers of what decides whether the screen is being recorded.
    private var recordingObservers: [any NSObjectProtocol] = []
    private let controlsContainer = NSGlassEffectContainerView()
    private lazy var searchPill = NSButton.glass(title: Self.searchTitle, symbol: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil), target: self, action: #selector(expandSearch))
    private lazy var playbackControls = Self.makeTransport(in: self)
    private lazy var textButton = ProgressButton.glass(symbol: NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: nil), label: String(localized: "Highlight Text", comment: "A button of the timeline: marks the text in the picture of the screen that can be selected."), shape: .circle, target: self, action: #selector(toggleTextHighlight))
    /// Whether the recording plays: its sound is heard and the timeline moves with it,
    /// except while the user moves or zooms the timeline.
    private var isPlaying = false
    /// Places the timeline where the sound is at each refresh of the display, while sound
    /// moves the timeline (`updatePlaybackFollowing`).
    private var playbackLink: CADisplayLink?
    /// Whether the timeline is being moved by the sound.
    var isFollowingPlayback: Bool { playbackLink != nil }
    /// Where the sound asked for last ends; `nil` while none is asked for that moves the
    /// timeline: nothing plays, or the sound has come to its end.
    private var playbackEnd: Date?
    /// Which steps of the recording as it plays show another moment.
    private var playbackMoments = PlaybackMoments()
    private var displaySleepObservers: [any NSObjectProtocol] = []
    private var appCatalogObserver: (any NSObjectProtocol)?
    /// Whether the user is moving or zooming the timeline while the recording plays:
    /// nothing is heard until the timeline rests.
    private var isHoldingSound = false
    /// Counts the times the player was asked to play from a moment, so that what it says
    /// is heard can be told from what was heard before the last time.
    private var playbackTurn = 0
    /// Takes the timeline as come to rest after a movement whose end nothing announces.
    private var unannouncedRest: Task<Void, Never>?
    /// How long after the last movement of a kind whose end the system does not announce
    /// (a wheel that turns in steps, input without the phases of a gesture, the zoom
    /// slider) the timeline is taken to rest.
    private static let unannouncedRestDelay: Duration = .milliseconds(150)
    /// Opens what was recorded about the moment shown.
    private lazy var infoButton = NSButton.glass(symbol: NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil), label: Self.getInfoTitle, shape: .circle, target: self, action: #selector(showMomentInfo))
    private lazy var moreButton = NSButton.glass(symbol: NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil), label: String(localized: "More", comment: "A button of the timeline that opens a menu of more commands."), shape: .circle, target: self, action: #selector(showMoreMenu))
    /// Holds the zoom as the base-2 logarithm of points per second.
    private lazy var zoomControl = TimelineZoomControl(range: -4...5, value: 3, motion: services.motion)
    private lazy var searchPanel = SearchPanelView(
        library: services.library, spelling: services.spelling, people: services.people, imageProvider: services.imageProvider,
        semanticIndex: services.semanticIndex, pictureSearch: services.pictureSearch, reranker: services.reranker,
        searchModel: services.searchModel, recentIndexing: services.recentIndexing, offersTokens: TextFieldTokens.isAvailable, motion: services.motion, clock: services.clock
    )

    private var layout = TimelineLayout()
    private var now: Date { layout.end }
    private let wallTime: () -> Date
    private var presentDate: () -> Date
    /// The present follows the wall clock while the overlay is visible and the display awake.
    private var presentUpdates: Task<Void, Never>?
    var isFollowingPresent: Bool { presentUpdates != nil }
    private var isOpen = false
    private var isVisible = false
    private var isZooming = false
    /// The scale of the pinch on a touch screen at its latest step, 1 as it begins.
    private var touchPinchScale: CGFloat = 1
    /// Start of the range whose recordings are loaded. Earlier ones load as the playhead nears them.
    private var loadedStart = Date()
    /// The times of the markers within the loaded range.
    private var markerDates: [Date] = []
    private var hasLoadedEverything = false
    /// The loading of an earlier stretch that runs, which a destination before the loaded
    /// range waits for before it loads further.
    private var earlierLoad: Task<Void, Never>?
    private var playheadOffset: TimeInterval = 0
    /// The frame whose picture the frame view holds.
    private(set) var currentFrame: FrameReference?

    /// What the overlay is to show for a position of the playhead.
    private struct MomentRequest {
        /// The moment: the time under the playhead.
        var date: Date
        /// The ruler includes the timestamp of a final picture at an exclusive end.
        var pictureDate: Date
        /// The frame to show, when it is known, as a search result's.
        var frame: FrameReference?
        /// The search result whose frame it is: its outlines are drawn on that frame and its
        /// reason said. `nil` keeps those of a frame that stays.
        var result: SearchResult?
        /// The search result whose moment it is, when that has no picture. One of another
        /// moment does not stand in for it.
        var resultWithNoPicture: SearchResult.ID?
        /// Whether the timeline came there by itself, following the recording as it plays.
        var isStepOfPlayback = false
    }

    /// The moments the playhead was moved to. Each is shown whole, in one step, once its
    /// picture is read: the picture, its outlines, the time button, the label and the info,
    /// so that nothing says one moment while the picture is of another. Only the newest
    /// waits: decoding a frame takes several times longer than the interval between scroll
    /// events, so what is shown follows a scroll at the rate frames can be decoded, and a
    /// position scrolled past before its turn is never decoded.
    private lazy var momentRequests = LatestRequests<MomentRequest> { [weak self] in
        await self?.show($0)
    }
    /// The places the overlay is sent to by a search result, a link, the date chooser or
    /// Return to Now, one after the other: each waits for the stretch it needs to be loaded,
    /// and one that a newer place has replaced while it waited is not gone to.
    private lazy var destinations = LatestRequests<Destination> { [weak self] in await self?.go(to: $0) }
    /// One seek covers a whole stretch between pictures, including all the
    /// intermediate markers and changes of recording state.
    private var recordings: Library.ScreenRecordings?
    private var recordingLookup: Task<Void, Never>?
    private var jumpedToPicture = false
    private var positionChange = 0
    /// The moment the timeline shows, which its info is about; `nil` at "Now".
    private var momentDate: Date?
    /// The info of the moments the playhead was moved to while the info is shown.
    private lazy var infoRequests = LatestRequests<Date> { [weak self] in await self?.updateMomentInfo(at: $0) }
    /// Which of the moments shown the open info is read for.
    private var infoReadings = MomentInfoReadings()
    /// The first read follows the same queue as changes to an open inspector.
    private var openingInfo = false
    /// A slow site cannot hold up the next moment. Keep only the latest icon waiting.
    private lazy var infoIcons = LatestRequests<(host: String, app: String)> { [weak self] site in
        await self?.fetchSiteIcon(for: site.host, app: site.app)
    }
    private let datePopover = PopoverPlace()
    private let infoPopover = PopoverPlace()
    /// Whether search is shown as the panel (true) or as the search button (false).
    private var isSearchExpanded = true

    private static let loadingInterval: TimeInterval = 14 * 24 * 3600
    /// How far one press of an arrow key moves the timeline, in points.
    private static let arrowKeyDistance: CGFloat = 24
    private static let stripHeight: CGFloat = 44
    /// The height of the soft edge: it covers the scale of ticks at the bottom of the
    /// timeline and has faded out a little above the glass bars.
    private static let edgeHeight: CGFloat = 32
    private static let margin: CGFloat = 16
    private static let controlSpacing: CGFloat = 8
    /// Height of the band along the bottom that holds the timeline and every floating control.
    private static let controlsHeight: CGFloat = 120

    init(services: AppServices, toasts: ToastPresenter, wallTime: @escaping () -> Date = Date.init) {
        self.wallTime = wallTime
        presentDate = wallTime
        self.services = services
        self.toasts = toasts
        frameView = FrameView(clock: services.clock, readText: services.readPictureText)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        presentUpdates?.cancel()
        playbackLink?.invalidate()
        for observer in displaySleepObservers { services.announcements.workspace.removeObserver(observer) }
        if let appCatalogObserver { NotificationCenter.default.removeObserver(appCatalogObserver) }
        recordingObservers.forEach(NotificationCenter.default.removeObserver)
    }

    /// The three buttons around the playhead. Settings shows the same controls at
    /// regular size, without actions or help tags.
    static func makeTransport(in controller: TimelineViewController?) -> (play: NSButton, time: TitledButton, now: NSButton) {
        let play = NSButton.glass(
            symbol: NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil),
            label: controller == nil ? nil : playTitle, shape: .circle, target: controller,
            action: controller == nil ? nil : #selector(TimelineViewController.togglePlayback)
        )
        let time = TitledButton.glass(
            title: nowTitle, target: controller, action: controller == nil ? nil : #selector(TimelineViewController.showDatePicker)
        )
        let now = NSButton.glass(
            symbol: NSImage(systemSymbolName: "arrow.right", accessibilityDescription: nil),
            label: controller == nil ? nil : String(localized: "Return to Now", comment: "A button of the timeline: goes to the present moment."),
            shape: .circle, target: controller, action: controller == nil ? nil : #selector(TimelineViewController.returnToNow)
        )
        if controller == nil {
            for button in [play, time, now] {
                button.controlSize = .regular
                button.refusesFirstResponder = true
            }
        }
        time.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(.init(scale: .small))
        time.imagePosition = .imageTrailing
        // Digits of one width keep the controls still as the seconds go by.
        time.font = .monospacedDigitSystemFont(ofSize: time.font?.pointSize ?? NSFont.systemFontSize, weight: .regular)
        now.bezelColor = .controlAccentColor
        return (play, time, now)
    }

    override func loadView() {
        let root = OverlayView()
        root.wantsLayer = true
        // Everything but the search panel lies in the timeline's scroll view, which fills the
        // view: a swipe on a touch screen that begins on any of it scrolls the timeline, and
        // a pinch there zooms it. The search panel is beside the scroll view, so touches on it
        // are its own, as scrolls and pinches of a trackpad over it are (`handleGesture(_:)`).
        let scrollView = stripView.scrollView
        root.resizing = { [stripView] in stripView.resizeScrollView($0) }
        scrollView.frame = root.bounds
        scrollView.autoresizingMask = [.width, .height]
        root.addSubview(scrollView)
        let ground = scrollView.ground
        let pinch = NSMagnificationGestureRecognizer(target: self, action: #selector(pinch(_:)))
        // A pinch on a trackpad arrives as events, which the window gives to `handleGesture(_:)`.
        pinch.allowedTouchTypes = .direct
        scrollView.addGestureRecognizer(pinch)
        frameView.autoresizingMask = [.width, .height]
        frameView.alphaValue = 0
        ground.addSubview(frameView)
        pauseView.frame = frameView.frame
        pauseView.autoresizingMask = [.width, .height]
        pauseView.onJump = { [weak self] direction in
            guard let self, let recordings,
                  let date = direction == .backward ? recordings.previous : recordings.next else { return }
            collapseSearchIfIdle()
            destinations.request(.picture(date, from: layout.clockDate(at: playheadOffset), positionChange))
        }
        pauseView.alphaValue = 0
        ground.addSubview(pauseView)
        noticeView.frame = frameView.frame
        noticeView.autoresizingMask = [.width, .height]
        noticeView.alphaValue = 0
        ground.addSubview(noticeView)

        // Under everything that floats over the picture. They show nothing.
        for group in floatingGlass {
            let tone = BackdropToneView()
            tone.onToneChange = { [weak self, weak tone] in
                guard let self, let tone else { return }
                for glass in group { adapt(glass, to: tone.tone) }
            }
            ground.addSubview(tone)
            toneViews.append((group, tone))
            for glass in group {
                adapt(glass, to: tone.tone)
                glass.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(placeToneViews), name: NSView.frameDidChangeNotification, object: glass)
            }
        }

        // The timeline runs along the bottom edge of the screen, from side to side. Its
        // ticks rise from the screen's own edge, on a low soft edge that blurs and tints
        // the frame behind them and fades out just above the glass bars. The edge
        // turns light or dark with what is under it, and the timeline is drawn to match.
        stripView.appearance = edgeEffect.appearance
        edgeEffect.onToneChange = { [weak self] in
            guard let self else { return }
            stripView.appearance = edgeEffect.appearance
        }
        for subview in [edgeEffect, stripView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            ground.addSubview(subview)
        }
        stripView.pointsPerSecond = pointsPerSecond
        stripView.onScroll = { [weak self] offset, movement in
            guard let self else { return }
            openedResult = nil
            collapseSearchIfIdle()
            playheadDidMove(to: offset)
            switch movement {
            case .continuous: timelineIsMoving(restIsAnnounced: stripView.announcesRest)
            case .jump: playheadDidJumpWhilePlaying()
            }
        }
        stripView.onHold = { [weak self] in self?.timelineIsMoving(restIsAnnounced: true) }
        stripView.setAccessibilityLabel(String(localized: "Timeline", comment: "What VoiceOver calls the timeline at the bottom of the screen, whose value is the moment shown."))
        stripView.onAccessibilityStep = { [weak self] in self?.nudgeTimeline(forward: $0) }
        stripView.onRest = { [weak self] in self?.timelineDidRest() }
        // A display link does not fire while the displays sleep; the sound plays on, and
        // the timeline is with it again when they wake.
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            displaySleepObservers.append(services.announcements.workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updatePlaybackFollowing()
                    self?.updatePresentFollowing()
                }
            })
        }
        // The notice at "Now" follows the recording switch and the state of capture.
        // A restart of capture ends the live picture's source while the state stays as it is.
        for (name, object) in [
            (Notification.Name.preferencesDidChange, services.preferences as AnyObject), (.captureStateDidChange, services.capture),
            (.captureDidRestart, services.capture),
        ] {
            recordingObservers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateRecordingNotice()
                    self?.updateLive()
                }
            })
        }
        recordingNotice.onAction = { [weak self] in self?.act(on: $0) }
        // The info names the apps of what macOS reported once their names are known.
        appCatalogObserver = NotificationCenter.default.addObserver(
            forName: AppCatalog.didChangeNotification, object: AppCatalog.shared, queue: .main
        ) { [weak self] notification in
            let changed = Set(notification.userInfo?[AppCatalog.bundleIDsKey] as? [String] ?? [])
            MainActor.assumeIsolated {
                guard let self else { return }
                // VoiceOver says the app in front by its name.
                self.updateStripAccessibility()
                guard self.infoPopover.isShown, let date = self.infoReadings.latest else { return }
                (self.infoPopover.contentViewController as? MomentInfoViewController)?.appsDidChange(changed)
                self.infoRequests.request(date)
            }
        }

        if let zoom = services.preferences.timelineZoom { zoomControl.value = zoom }
        zoomControl.onChange = { [weak self] _ in
            self?.zoomDidChange()
            self?.timelineIsMoving(restIsAnnounced: false)
        }
        zoomControl.onExpansionChange = { [weak self] in self?.placeToneViews() }
        // VoiceOver says the zoom as the stretch of time the timeline shows across the screen.
        zoomControl.valueDescription = { [weak self] value in
            // The strip's width, not the view's: this is first asked for while the view loads.
            let width = Double(self?.stripView.bounds.width ?? 0)
            return Duration.seconds((width / pow(2, value)).rounded())
                .formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .wide, maximumUnitCount: 2))
        }
        // A toggle: it stays pressed while the highlight is on.
        textButton.setButtonType(.pushOnPushOff)
        textButton.toolTip = String(localized: "Highlight Selectable Text", comment: "The help tag of the timeline's Highlight Text button.")
        frameView.onTextPendingChange = { [weak self] in self?.updateTextProgress() }

        // All floating glass shares one container. Each piece takes the light or the dark
        // appearance by what is really under it (see `toneViews`).
        let controls = NSView()
        controlsContainer.contentView = controls
        controlsContainer.translatesAutoresizingMaskIntoConstraints = false
        ground.addSubview(controlsContainer)
        updateSearchPillTitle(Self.searchTitle)
        for subview in glassControls {
            subview.translatesAutoresizingMaskIntoConstraints = false
            controls.addSubview(subview)
        }
        // Over the time it qualifies, where the picture is least likely to hold what is looked
        // for: above the row of controls, under the search panel.
        pictureLabel.translatesAutoresizingMaskIntoConstraints = false
        ground.addSubview(pictureLabel)
        recordingNotice.translatesAutoresizingMaskIntoConstraints = false
        ground.addSubview(recordingNotice)
        // Play, the time and the way back to the present, which stand together in the middle.
        let transport = NSLayoutGuide()
        controls.addLayoutGuide(transport)
        let centeredTime = playbackControls.time.centerXAnchor.constraint(equalTo: controls.centerXAnchor)
        centeredTime.priority = .required - 1
        searchPill.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            stripView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stripView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stripView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stripView.heightAnchor.constraint(equalToConstant: Self.stripHeight),
            edgeEffect.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            edgeEffect.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            edgeEffect.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            edgeEffect.heightAnchor.constraint(equalToConstant: Self.edgeHeight),
            // The glass controls are a row above the timeline.
            controlsContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            controlsContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            controlsContainer.bottomAnchor.constraint(equalTo: stripView.topAnchor),
            controlsContainer.heightAnchor.constraint(equalToConstant: Self.controlsHeight - Self.stripHeight),
            centeredTime,
            playbackControls.time.bottomAnchor.constraint(equalTo: controls.bottomAnchor, constant: -Self.controlSpacing),
            searchPill.leadingAnchor.constraint(equalTo: controls.leadingAnchor, constant: Self.margin),
            searchPill.centerYAnchor.constraint(equalTo: playbackControls.time.centerYAnchor),
            moreButton.trailingAnchor.constraint(equalTo: controls.trailingAnchor, constant: -Self.margin),
            moreButton.centerYAnchor.constraint(equalTo: playbackControls.time.centerYAnchor),
            infoButton.trailingAnchor.constraint(equalTo: moreButton.leadingAnchor, constant: -Self.controlSpacing),
            infoButton.centerYAnchor.constraint(equalTo: playbackControls.time.centerYAnchor),
            textButton.trailingAnchor.constraint(equalTo: infoButton.leadingAnchor, constant: -Self.controlSpacing),
            textButton.centerYAnchor.constraint(equalTo: playbackControls.time.centerYAnchor),
            // First of the group from the middle, so its platter has room to open toward it.
            zoomControl.trailingAnchor.constraint(equalTo: textButton.leadingAnchor, constant: -Self.controlSpacing),
            zoomControl.centerYAnchor.constraint(equalTo: playbackControls.time.centerYAnchor),
            zoomControl.heightAnchor.constraint(equalTo: playbackControls.time.heightAnchor),
            // The time is the middle of the row, whatever stands beside it: Play at its
            // left and the way back to the present at its right, each the same space from it.
            // These are playback controls, so like the timeline they keep left and right in a
            // language written from right to left; the rest of the row is mirrored.
            playbackControls.play.rightAnchor.constraint(equalTo: playbackControls.time.leftAnchor, constant: -Self.controlSpacing),
            playbackControls.play.centerYAnchor.constraint(equalTo: playbackControls.time.centerYAnchor),
            playbackControls.now.leftAnchor.constraint(equalTo: playbackControls.time.rightAnchor, constant: Self.controlSpacing),
            playbackControls.now.centerYAnchor.constraint(equalTo: playbackControls.time.centerYAnchor),
            // The three groups of the row never overlap: the search button gives way first, its
            // title cut short, then the open zoom platter, and only then the time leaves the middle.
            transport.leftAnchor.constraint(equalTo: playbackControls.play.leftAnchor),
            transport.rightAnchor.constraint(equalTo: playbackControls.now.rightAnchor),
            searchPill.trailingAnchor.constraint(lessThanOrEqualTo: transport.leadingAnchor, constant: -Self.controlSpacing),
            zoomControl.leadingAnchor.constraint(greaterThanOrEqualTo: transport.trailingAnchor, constant: Self.controlSpacing),
            pictureLabel.centerXAnchor.constraint(equalTo: playbackControls.time.centerXAnchor),
            pictureLabel.bottomAnchor.constraint(equalTo: playbackControls.time.topAnchor, constant: -2 * Self.controlSpacing),
            // In the label's place, which is empty at "Now".
            recordingNotice.centerXAnchor.constraint(equalTo: playbackControls.time.centerXAnchor),
            recordingNotice.bottomAnchor.constraint(equalTo: playbackControls.time.topAnchor, constant: -2 * Self.controlSpacing),
            recordingNotice.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -4 * Self.controlSpacing),
        ])
        // Round buttons take the height the system gives the titled ones, so the row is even.
        // The zoom control is as tall as its own glass button, which matches these.
        for button in [playbackControls.play, textButton, infoButton, moreButton, playbackControls.now] {
            button.heightAnchor.constraint(equalTo: playbackControls.time.heightAnchor).isActive = true
        }

        searchPanel.onSelectResult = { [weak self] in self?.show($0) }
        searchPanel.onCollapse = { [weak self] in self?.collapseSearch() }
        searchPanel.onCancel = { [weak self] in self?.cancelOperation(nil) }
        searchPanel.onOpenSettings = { [weak self] destination in
            self?.onClose?()
            self?.onOpenSettings?(destination)
        }
        searchPanel.onArrowKey = { [weak self] in self?.nudgeTimeline(forward: $0) }
        searchPanel.onTitleChange = { [weak self] title in
            // While the panel is shown the button is hidden; it takes the title as it is put away.
            guard let self, !isSearchExpanded else { return }
            updateSearchPillTitle(title.isEmpty ? Self.searchTitle : title)
        }
        searchPanel.onAnchorChange = { [weak self] in self?.services.preferences.searchPanelOrigin = $0 }
        searchPanel.bottomInset = Self.controlsHeight
        root.addSubview(searchPanel)
        view = root
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateCinemaMode(animated: false)
        placeToneViews()
        guard view.bounds.size != laidOutSize else { return }
        laidOutSize = view.bounds.size
        // The overlay is prepared for the size it opens at before it opens; this is its
        // display taking another size, or another display, while it is open.
        guard isOpen else { return }
        searchPanel.anchor = services.preferences.searchPanelOrigin ?? SearchPanelView.defaultAnchor(in: view.bounds)
        // The stretch the timeline shows across depends on the width of the screen.
        zoomControl.updateValueDescription()
    }

    /// Keep the same space for the caption even when it disappears, so scrubbing across
    /// a short stretch without recording never changes the size of the picture.
    private func updateCinemaMode(animated: Bool) {
        let enabled = services.preferences.isCinemaModeEnabled
        let inset = max(Self.controlsHeight, pictureLabel.frame.maxY)
        let reserved = enabled ? inset : nil
        guard reserved != theaterInset else { return }
        theaterInset = reserved
        frameView.configureTheater(enabled: enabled, controlsInset: inset, animated: animated && frameView.alphaValue > 0)
        for cover in [pauseView, noticeView] {
            cover.configureTheater(enabled: enabled, controlsInset: inset, animated: animated && cover.alphaValue > 0)
        }
    }

    // MARK: Opening

    /// Where the overlay opens.
    enum Opening: Equatable {
        /// At the present, with an empty search.
        case present
        /// As it was left: the moment shown, the search.
        case resumed
        /// At a moment a link named, with an empty search.
        case moment(Date)
    }

    /// Loads the timeline up to this moment and puts the overlay at the moment it opens on.
    /// Called each time the overlay is about to appear. It returns once the overlay shows
    /// that moment completely, the picture and the controls matched to it, so that it
    /// appears as it is meant to be and nothing changes in front of the user.
    /// - Parameters:
    ///   - displayID: The display the overlay covers.
    ///   - opening: Where the overlay opens.
    ///   - takeScrolls: Transfers the opening swipe to the strip once it has its extent.
    func prepare(on displayID: CGDirectDisplayID?, opening: Opening, takeScrolls: () -> [NSEvent] = { [] }) async {
        // The live picture at "Now" is of this display.
        self.displayID = displayID
        searchPanel.shownDisplayID = displayID
        // The live picture the overlay closed with is of a moment past.
        stopLive(keepingPicture: false)
        let isResuming = opening == .resumed
        searchPanel.anchor = services.preferences.searchPanelOrigin ?? SearchPanelView.defaultAnchor(in: view.bounds)
        zoomControl.setExpanded(false, animated: false)
        // The stretch the timeline shows across depends on the width of the screen it opens on.
        zoomControl.updateValueDescription()
        await services.capture.sealForViewing()
        let resumedDate = isResuming && !isAtNow ? layout.clockDate(at: playheadOffset) : nil
        presentDate = Self.timelineClock(on: services.clock, wallTime: wallTime)
        let openingDate = presentDate()
        await reloadLayout(through: openingDate, loadingBefore: isResuming ? nil : openingDate)
        if case .moment(let date) = opening, date < loadedStart { await loadEarlier(until: date) }
        if keepsDeletedRecordings, isResuming {
            currentFrame = nil
            frameView.show(nil)
            openedResult = nil
            searchPanel.recordingsWereDeleted()
        }
        keepsDeletedRecordings = false
        if !isResuming {
            // The picture held is of the moment the overlay was left on, which it does not
            // come back to.
            currentFrame = nil
            frameView.show(nil)
            openedResult = nil
            searchPanel.clear()
            // Opened at a moment, the overlay shows that moment, not the search.
            if case .moment = opening { isSearchExpanded = false } else { isSearchExpanded = true }
        }
        // The overlay may have been closed in the middle of a search transition.
        if isSearchExpanded { searchPanel.showAtRest() } else { searchPanel.isHidden = true }
        searchPill.isHidden = isSearchExpanded
        // The keyboard goes to the search field when it is showing, to the timeline otherwise.
        if isSearchExpanded { searchPanel.focusQuery() } else { view.window?.makeFirstResponder(self) }
        frameView.resumeAnalysis()
        if let resumedDate {
            setPlayheadOffset(layout.offset(for: resumedDate), showing: currentFrame)
        } else {
            switch opening {
            case .moment(let date):
                setPlayheadOffset(layout.offset(ofMoment: min(date, now)))
            case .present, .resumed:
                setPlayheadOffset(layout.duration)
            }
        }
        await prepareLive()
        stripView.applyOpeningScrolls(takeScrolls())
        await settle()
        // The overlay appears with its bars, whose glass is made from a template once the
        // strip has its size.
        view.layoutSubtreeIfNeeded()
        await stripView.barsMade()
        finishChanges()
    }

    /// The overlay covers another display than the one it opened on, because that one is gone.
    func cover(_ displayID: CGDirectDisplayID?) {
        guard displayID != self.displayID else { return }
        self.displayID = displayID
        searchPanel.shownDisplayID = displayID
        // The live picture is the covered display's.
        stopLive(keepingPicture: false)
        updateLive()
    }

    /// Waits until what the timeline shows is the moment it is at: the frame decoded and
    /// shown, and the picture of a pause it is in.
    func settle() async {
        await destinations.finished()
        await momentRequests.finished()
        while let recordingLookup { await recordingLookup.value }
        while layout.pictureGap(containing: playheadOffset) != nil,
              case .loading(let pictures)? = shownPause.flatMap({ pausePictures[$0] }) { await pictures.value }
    }

    /// Waits until the pictures of the pauses beside the playhead are read.
    func pausePicturesRead() async {
        while let loading = pausePictures.values.lazy.compactMap({ if case .loading(let loading) = $0 { loading } else { nil } }).first {
            await loading.value
        }
    }

    /// Lays the closed overlay out as it will appear and puts every change made to it while
    /// it was closed in its final state. A change can start an animation off screen, ours
    /// (the frame's fade) or one a system view starts of its own accord at its next layout
    /// (the search panel's glass cross-fades its contents for 0.6 s when it turns light or
    /// dark), and that animation would play when the overlay appears. There is nothing on
    /// screen for it to change from, so it is removed; each layer already holds its final
    /// state.
    private func finishChanges() {
        view.layoutSubtreeIfNeeded()
        func finish(_ layer: CALayer) {
            layer.removeAllAnimations()
            layer.sublayers?.forEach(finish)
        }
        if let layer = view.layer { finish(layer) }
    }

    /// The panel has been ordered in. Its view can have appeared before this point.
    func didOpen(isVisible: Bool) {
        isOpen = true
        visibilityChanged(isVisible)
        updateLive()
        holdLive()
        // The picture taken while the overlay was prepared stands where the desktop is. It
        // moves back into the room as the overlay appears.
        frameView.releaseLive(animated: !services.motion.reducesMotion())
    }

    func visibilityChanged(_ visible: Bool) {
        isVisible = visible
        measureBrightness(isOpen && visible)
        updatePresentFollowing()
    }

    private func updatePresentFollowing() {
        presentUpdates?.cancel()
        presentUpdates = nil
        guard isOpen, isVisible, !services.screen.areDisplaysAsleep() else { return }
        followPresent(on: services.clock)
    }

    /// Every way to reach the present uses this clock while the overlay is open. A
    /// forward clock change takes effect at once and becomes the new starting point.
    /// Setting the clock back does not move the end back or stop its advance.
    private static func timelineClock<C: Clock>(on clock: C, wallTime: @escaping () -> Date) -> () -> Date where C.Duration == Duration {
        var instant = clock.now
        var date = wallTime()
        return {
            let latest = clock.now
            date = max(wallTime(), date + instant.duration(to: latest) / .seconds(1))
            instant = latest
            return date
        }
    }

    private func followPresent<C: Clock>(on clock: C) where C.Duration == Duration {
        let start = clock.now
        presentUpdates = Task { [weak self] in
            while !Task.isCancelled {
                // Catch up once if a read crosses a tick. After a second slow
                // read, wait for the next tick to give other work a turn.
                let tick = start.duration(to: clock.now).components.seconds
                guard let date = self?.presentDate() else { return }
                await self?.refreshPresent(at: date)
                if !Task.isCancelled, start.duration(to: clock.now).components.seconds > tick, let latest = self?.presentDate() {
                    await self?.refreshPresent(at: latest)
                }
                let seconds = start.duration(to: clock.now).components.seconds
                let next = start.advanced(by: .seconds(seconds + 1))
                guard (try? await clock.sleep(until: next, tolerance: .milliseconds(100))) != nil else { return }
            }
        }
    }

    /// Let a gesture finish on its own geometry. Read the position after the library
    /// answers, since a scroll, a jump or playback may have moved it in the meantime.
    func refreshPresent(at date: Date) async {
        guard date > now, !stripView.isMoving, !isZooming, earlierLoad == nil else { return }
        await reloadLayout(through: date, advancing: true)
    }

    /// A new stretch reaches back from the last recording before its boundary. Counting
    /// from the boundary itself could leave the whole stretch inside a long pause.
    private func reloadLayout(through date: Date, loadingBefore boundary: Date? = nil, advancing: Bool = false) async {
        let wasOpen = isOpen
        let previousEnd = now
        let previousStart = loadedStart
        var start = previousStart
        var complete = hasLoadedEverything
        var end = date
        var next: TimelineLayout?
        do {
            if let boundary {
                let latest = try await services.library.lastRecordedDate(before: boundary)
                start = (latest ?? boundary).addingTimeInterval(-Self.loadingInterval)
                complete = latest == nil
            }
            // A jump back and a marker at Now can extend opposite ends concurrently.
            // Whichever finishes second must cover both. A clock tick can simply wait.
            repeat {
                if isOpen, !advancing {
                    start = min(start, loadedStart)
                    end = max(end, now)
                    complete = complete || hasLoadedEverything
                }
                next = try await TimelineLayout.load(
                    from: services.library, since: start, through: end, extending: advancing && !hasLoadFailed ? layout : nil
                )
            } while isOpen && !advancing && !Task.isCancelled && (start > loadedStart || end < now)
        } catch {
            next = nil
        }
        guard !Task.isCancelled, wasOpen == isOpen else { return }
        if advancing, previousStart != loadedStart || previousEnd != now || stripView.isMoving || isZooming || earlierLoad != nil { return }
        guard let next else {
            // An empty timeline would say that nothing was recorded.
            hasLoadFailed = true
            noticeView.show(title: String(localized: "Unable to Load Timeline", comment: "Shown in place of the timeline when the recordings cannot be read."), detail: String(localized: "The library can’t be read.", comment: "Under Unable to Load Timeline."), before: nil, after: nil)
            updateNotice()
            return
        }
        hasLoadFailed = false
        updateNotice()
        let followsNow = isAtNow && !isFollowingPlayback
        loadedStart = start
        hasLoadedEverything = complete
        let oldStart = layout.start
        let oldPause = layout.pictureGap(containing: playheadOffset)
        // A newly sealed movie can supply the next picture inside a break
        // without changing either end of it.
        let passedPicture = recordings?.next.map { previousEnd <= $0 && $0 < next.end } ?? false
        let picturesChanged = isPauseShown && (layout.pictureRevision != next.pictureRevision || passedPicture)
        layout = next
        if picturesChanged { clearRecordingJumps() }
        stripView.setLayout(layout, followingPresent: followsNow)
        playheadOffset = followsNow ? layout.duration : stripView.playheadOffset
        // The pauses beside the playhead can be others now, or have other ends.
        if isOpen { preparePauses() }
        if (advancing || isOpen), !isAtNow {
            let pause = layout.pictureGap(containing: playheadOffset)
            if (oldPause == nil) != (pause == nil) || (currentFrame ?? unreadableFrame).map({ !layout.canShow($0, at: layout.clockDate(at: playheadOffset)) }) == true {
                playheadDidMove(to: playheadOffset)
            } else if oldPause != pause || picturesChanged {
                showPause(pause)
            }
        }
        if !advancing || (oldStart != layout.start && !layout.isEmpty) { await reloadMarkers() }
        guard advancing, !isAtNow else { return }
        updateTimeTitle()
        updatePictureLabel()
        updateStripAccessibility()
    }

    private func reloadMarkers() async {
        // A marker from before the loaded recordings has no place on this timeline yet.
        if layout.isEmpty {
            markerDates = []
        } else {
            markerDates = (try? await services.library.markerDates(from: max(loadedStart, layout.start), to: now)) ?? []
        }
        stripView.markerOffsets = markerDates.map { layout.offset(ofMoment: $0) }
    }

    /// The stretch of time in which a marker counts as the one under the playhead: the
    /// moments that share the playhead tick, which is the tick a marker there would color.
    private var markerRange: ClosedRange<Date> { markerRange(at: playheadOffset) }

    /// The stretch of time in which a marker counts as the one at a moment: the moments that
    /// share its tick.
    private func markerRange(at offset: TimeInterval) -> ClosedRange<Date> {
        let scale = TimelineScale(pointsPerSecond: Double(pointsPerSecond))
        guard let step = scale.momentTickStep, let tick = scale.momentTick(for: layout.clockDate(at: offset), on: layout) else {
            let date = layout.date(at: offset)
            return date...date
        }
        // Each midpoint belongs only to the later tick. Map both boundaries
        // back to recorded moments before taking the last instant in the range.
        let lower = tick - step < layout.start ? layout.start : layout.date(at: layout.offset(for: tick - step / 2))
        let upper = tick + step > layout.end ? layout.end : Library.lastMoment(before: layout.date(at: layout.offset(for: tick + step / 2)))
        return lower...upper
    }

    private var hasMarker: Bool {
        guard !isAtNow else { return false }
        let range = markerRange
        return markerDates.contains { range.contains($0) }
    }

    /// Has the timeline say to VoiceOver what it shows: the moment as the time button says
    /// it, with a marker there, and the app in front then or that nothing was recorded.
    private func updateStripAccessibility() {
        var value = Self.nowTitle
        if let momentDate, !isAtNow {
            let offset = layout.offset(ofMoment: momentDate)
            let range = markerRange(at: offset)
            let time = playbackControls.time.title
            var facts = [markerDates.contains { range.contains($0) }
                ? String(localized: "\(time), marker", comment: "What VoiceOver says of a moment's time when the user added a marker at it.")
                : time]
            if layout.pictureGap(containing: offset) != nil {
                facts.append(PauseView.noScreenRecordingTitle)
            } else if let span = layout.spans.last(where: { $0.offset <= offset }), offset <= span.offset + span.duration {
                facts.append(AppCatalog.shared.name(for: span.bundleID))
            }
            value = LocalizedText.names(facts)
        }
        guard stripView.accessibilityValue() as? String != value else { return }
        stripView.setAccessibilityValue(value)
        NSAccessibility.post(element: stripView, notification: .valueChanged)
    }

    /// Loads an earlier stretch of the timeline, keeping the playhead on the same moment.
    /// - Parameter date: A moment the stretch must reach: a load that runs is waited for,
    ///   and the next one goes back to it. Without one, the stretch before the loaded one is
    ///   loaded, unless a load runs already.
    private func loadEarlier(until date: Date? = nil) async {
        while let running = earlierLoad {
            guard date != nil else { return }
            await running.value
        }
        guard !hasLoadedEverything, date.map({ $0 < loadedStart }) ?? true else { return }
        let load = Task {
            let boundary = min(date ?? loadedStart, loadedStart, layout.start)
            await reloadLayout(through: now, loadingBefore: boundary)
            earlierLoad = nil
        }
        earlierLoad = load
        await load.value
    }

    // MARK: Position

    private var pointsPerSecond: CGFloat { CGFloat(pow(2, zoomControl.value)) }
    // A button chooses an exact frame even in the last half second. A
    // scroll or playback still uses the usual tolerance at the live edge.
    private var isAtNow: Bool { !jumpedToPicture && layout.isAtNow(playheadOffset) }

    /// The picture the overlay shows, which Copy Image and Save Image… take: none at "Now",
    /// where the desktop shows, in a pause, where the pause's picture stands in for the
    /// frame at its edge, and where the frame could not be read.
    var shownPicture: (frame: FrameReference, image: CGImage)? {
        guard !isAtNow, layout.pictureGap(containing: playheadOffset) == nil, unreadableFrame == nil,
              let currentFrame, let image = frameView.image else { return nil }
        return (currentFrame, image)
    }

    /// Moves the timeline to an offset and shows what was recorded there.
    /// - Parameters:
    ///   - exactFrame: The frame to show there, when it is known.
    ///   - result: The search result whose frame it is, outlined and explained on it.
    private func setPlayheadOffset(_ offset: TimeInterval, showing exactFrame: FrameReference? = nil, result: SearchResult? = nil) {
        stripView.playheadOffset = min(max(offset, 0), layout.duration)
        playheadDidMove(to: offset, showing: exactFrame, result: result)
        playheadDidJumpWhilePlaying()
    }

    /// Shows what was recorded at an offset the timeline has already been moved to,
    /// by `setPlayheadOffset`, by the user scrolling, or by the recording as it plays.
    /// - Parameter isStepOfPlayback: Whether the timeline came there by itself, following
    ///   the sound.
    private func playheadDidMove(
        to offset: TimeInterval, showing exactFrame: FrameReference? = nil, result: SearchResult? = nil,
        isStepOfPlayback: Bool = false, isPictureJump: Bool = false
    ) {
        if !isStepOfPlayback { positionChange += 1 }
        jumpedToPicture = isPictureJump
        // While the timeline bounces at an end, its position lies outside the recording.
        playheadOffset = min(max(offset, 0), layout.duration)
        isPictureOfPlayhead = false
        playbackControls.now.isHidden = isAtNow
        // Nothing is recorded about a moment that is still going on.
        infoButton.isEnabled = !isAtNow
        if isAtNow {
            // There is no recorded frame, and so no text to highlight, at "Now".
            textButton.isEnabled = false
            dismissInfo()
            momentDate = nil
            momentRequests.dropWaiting()
            updateLive()
            currentFrame = nil
            unreadableFrame = nil
            updateNotice()
            openedResult = nil
            // While the live picture runs, the frame view shows it; until its first image
            // arrives the frame view stays as it is, the last recorded frame or the desktop.
            if liveLink == nil, !isLiveShown { setFrameVisible(false) }
            uncover()
            isPauseShown = false
            preparePauses()
            pictureLabel.show(nil)
            updateRecordingNotice()
            setTimeTitle(Self.nowTitle)
            updateStripAccessibility()
            return
        }
        recordingNotice.show(nil)
        let date = layout.date(at: playheadOffset)
        let pictureDate = layout.clockDate(at: playheadOffset)
        let pause = layout.pictureGap(containing: playheadOffset)
        // The last live picture stays until the recorded frame replaces it.
        stopLive(keepingPicture: pause == nil)
        if playheadOffset < 600, !hasLoadedEverything {
            Task { await loadEarlier() }
        }
        // A move can cross a whole break without stopping in it. The picture of the
        // recording it left is no longer the playhead's, and neither are its actions.
        // Its pixels stay until the frame of the recording it came to is decoded, as
        // they do along one recording; only the cover, which is ready, replaces them.
        let previousPicture = currentFrame ?? unreadableFrame
        if pause != nil || (previousPicture.map { !layout.canShow($0, at: pictureDate) } ?? false) {
            momentRequests.dropWaiting()
            currentFrame = nil
            unreadableFrame = nil
            openedResult = nil
            if pause != nil, frameView.image != nil { frameView.show(nil) }
            pictureLabel.show(nil)
        }
        showPause(pause)
        // An unchanged picture and its details move together. Once cleared, the
        // requested moment owns the details even while its picture is loading.
        if currentFrame == nil {
            momentDate = date
            if noticeView.alphaValue > 0, unreadableFrame == nil || !isStepOfPlayback { updateNotice() }
            if pause == nil, !isStepOfPlayback { updateTimeTitle() }
            // A failed reference stays cached so playback does not try decoding it at
            // every step. Sample its details once it is confirmed for this position.
            if unreadableFrame == nil || !isStepOfPlayback {
                followWithInfo(isStepOfPlayback: isStepOfPlayback)
            }
        }
        if pause != nil {
            updateNotice()
            updateTextProgress()
            updateTimeTitle()
            updatePictureLabel()
            updateStripAccessibility()
            return
        }
        let frame = exactFrame.flatMap { layout.canShow($0, at: pictureDate) ? $0 : nil }
        momentRequests.request(MomentRequest(
            date: date, pictureDate: pictureDate, frame: frame, result: frame == nil ? nil : result,
            resultWithNoPicture: result?.frame == nil ? result?.id : nil, isStepOfPlayback: isStepOfPlayback
        ))
    }

    /// Reads the picture of a moment, the given frame or the one the library has there, and
    /// then shows the moment whole: the picture with its outlines, the time, the label and
    /// the info.
    private func show(_ request: MomentRequest) async {
        await services.capture.sealForViewing(through: request.pictureDate)
        var frame = request.frame
        if let result = request.resultWithNoPicture {
            // The movie that holds the picture can have been completed since the search.
            if case .span(let span) = result {
                frame = try? await services.library.pictureOnScreen(at: request.pictureDate, ofSpan: span)
            } else {
                frame = try? await services.library.pictureOnScreen(at: request.pictureDate)
            }
        } else if frame == nil {
            let offset = layout.offset(for: request.pictureDate)
            if let detached = layout.detachedFrame(at: offset) {
                frame = try? await services.library.frame(id: detached.id)
            } else {
                frame = try? await services.library.frame(at: request.pictureDate, within: layout.recording(at: request.pictureDate))
            }
        }
        var image: CGImage?
        if let frame, frame.id != currentFrame?.id, frame.id != unreadableFrame?.id {
            // Reopening a growing file may recover this sample. An older sample can
            // belong to a different recording even in the same movie.
            image = try? await services.imageProvider.image(for: frame, requireExactSample: true)
        }
        // A decode can finish after the playhead has entered or crossed a
        // break. A queued request will fetch the picture on the other side.
        guard !isAtNow, !isPauseShown else { return }
        let position = layout.clockDate(at: playheadOffset)
        if let frame {
            guard layout.canShow(frame, at: position) else { return }
        } else if layout.crossesInterruption(from: request.pictureDate, to: position) {
            return
        }
        let isAnotherFrame = frame?.id != currentFrame?.id
        momentDate = request.date
        if let frame, let image {
            unreadableFrame = nil
            currentFrame = frame
            updateNotice()
            frameView.show(image, scale: frame.scale)
            setFrameVisible(true)
            uncover()
        } else if frame == nil || (isAnotherFrame && frame?.id != unreadableFrame?.id) {
            showUnreadable(frame, title: request.resultWithNoPicture != nil && frame == nil ? SearchResultTile.pictureNotAvailable : Self.unableToLoadRecording)
        }
        // An earlier load can fail after a later move has enabled the button.
        // The picture now shown determines whether there is text to highlight.
        let canHighlight = currentFrame != nil
        if textButton.isEnabled != canHighlight { textButton.isEnabled = canHighlight }
        // The opened result's marks and reason belong to its own frame only, however the
        // playhead left it: a scroll, playback or a zoom.
        if let result = request.result, currentFrame != nil {
            openedResult = result
        } else if isAnotherFrame {
            openedResult = nil
        }
        // A newer request shows another moment next.
        isPictureOfPlayhead = !momentRequests.hasWaiting
        if currentFrame == nil { updateNotice() }
        updateTextProgress()
        updateTimeTitle()
        updatePictureLabel()
        followWithInfo(isStepOfPlayback: request.isStepOfPlayback)
        updateStripAccessibility()
        await findNextFrame(after: request.date)
    }

    /// Shows at "Now" why the screen is not being recorded, if the user can change it.
    private func updateRecordingNotice() {
        guard isAtNow else { return recordingNotice.show(nil) }
        recordingNotice.show(RecordingNotice.Reason(isRecordingEnabled: services.preferences.isRecordingEnabled, state: services.capture.state))
    }

    /// The notice's action: recording turned on, as the menu's switch turns it on, or the
    /// permission's row in Settings opened.
    /// Settings opens behind the overlay, so the overlay closes first.
    private func act(on reason: RecordingNotice.Reason) {
        switch reason {
        case .paused:
            services.preferences.isRecordingEnabled = true
        case .notAllowed:
            onClose?()
            onOpenSettings?(SettingsCatalog.destination(of: .screenRecording))
        }
    }

    /// Writes the time button's title when it says something else.
    private func setTimeTitle(_ title: String) {
        if playbackControls.time.title != title { playbackControls.time.title = title }
    }

    /// Names the moment shown on the time button, counted from the present: to the second
    /// while the recording plays and while the playhead tick stands for less than a minute,
    /// so the time is as fine as the timeline under it.
    private func updateTimeTitle() {
        guard let momentDate, !isAtNow else { return }
        let step = TimelineScale(pointsPerSecond: Double(pointsPerSecond)).momentTickStep ?? .infinity
        setTimeTitle(MomentFormatter(now: now).string(for: momentDate, toTheSecond: isPlaying || step < 60))
    }

    /// While sound moves the timeline, finds when the frame after a moment shown was
    /// recorded: the recording as it plays shows its next picture then.
    private func findNextFrame(after date: Date) async {
        guard isFollowingPlayback else { return }
        let turn = playbackTurn
        let later = Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.nextUp)
        let next = try? await services.library.firstFrameDate(onOrAfter: later)
        // An answer for a place the recording no longer plays from says nothing of this one.
        if turn == playbackTurn { playbackMoments.nextFrame = next }
    }

    /// Says that a frame cannot be shown, over the blurred frames from before and after
    /// it. The frame view is emptied: the picture it held is of another moment.
    private func showUnreadable(_ frame: FrameReference?, title: String) {
        unreadableFrame = frame
        currentFrame = nil
        frameView.show(nil)
        uncover()
        openedResult = nil
        // "Unable to Load" plus the thing, as in Apple's "Unable to Load Playlist".
        noticeView.show(title: title, before: nil, after: nil)
        guard let frame else { return }
        Task {
            let neighbors = (try? await services.library.neighbors(of: frame)) ?? (before: [], after: [])
            func picture(of candidates: [FrameReference]) async -> CGImage? {
                for candidate in candidates {
                    guard let image = try? await services.imageProvider.image(for: candidate) else { continue }
                    return await Task.detached { PauseView.blurred(image) }.value
                }
                return nil
            }
            let pictures = await (picture(of: neighbors.before), picture(of: neighbors.after))
            guard unreadableFrame?.id == frame.id else { return }
            noticeView.show(title: title, before: pictures.0, after: pictures.1)
        }
    }

    /// Shows the notice while there is something to say.
    private func updateNotice() {
        // A moment with no screen has its own caption. Only a missing picture
        // that should have been there is a load failure.
        let isShown = hasLoadFailed || (isPictureOfPlayhead && momentDate != nil && currentFrame == nil
            && layout.pictureGap(containing: playheadOffset) == nil)
        guard isShown != (noticeView.alphaValue > 0) else { return }
        noticeView.alphaValue = isShown ? 1 : 0
    }

    /// Short interruptions keep their reason. A longer pause has the
    /// cover's own caption. A search result's reason belongs to its picture.
    private func updatePictureLabel(at date: Date? = nil) {
        guard let date = date ?? momentDate, !hasLoadFailed else { return pictureLabel.show(nil) }
        if isPauseShown {
            let line = MomentDescription.notRecordedLine(for: layout.unrecorded(at: date, pictureAt: nil))
            pictureLabel.show(line.map { PictureLabel.Content(symbolName: $0.symbolName, text: $0.text) })
        } else {
            pictureLabel.show(openedResult.flatMap { SearchResultReason.content(of: $0.reasons) })
        }
    }

    private func pause(of gap: ClosedRange<TimeInterval>) -> Pause {
        Pause(start: layout.clockDate(at: gap.lowerBound), end: gap.upperBound == layout.duration ? nil : layout.clockDate(at: gap.upperBound))
    }

    /// Shows the cover throughout the break. Past the break the cover stays as it is until
    /// the picture there is read (`uncover()`), so that nothing black shows between them.
    private func showPause(_ pause: ClosedRange<TimeInterval>?) {
        preparePauses()
        guard let pause else {
            if currentFrame != nil { uncover() }
            textButton.isEnabled = true
            updateTextProgress()
            if isPauseShown {
                recordingLookup?.cancel()
                recordingLookup = nil
                isPauseShown = false
            }
            return
        }
        let shown = self.pause(of: pause)
        let length = pause.upperBound - pause.lowerBound
        if shownPause != shown {
            clearRecordingJumps()
            shownPause = shown
            showPictures(of: shown)
        } else if shown.end == nil {
            pauseView.updateDuration(length)
        }
        showRecordingJumps()
        pauseView.progress = length > 0 ? (playheadOffset - pause.lowerBound) / length : 0
        pauseView.alphaValue = 1
        textButton.isEnabled = false
        isPauseShown = true
    }

    /// Takes the cover away: the picture of a recording, the notice that it cannot be
    /// read, or the present shows in its place.
    private func uncover() {
        guard pauseView.alphaValue > 0 else { return }
        pauseView.alphaValue = 0
        clearRecordingJumps()
    }

    private func clearRecordingJumps() {
        recordingLookup?.cancel()
        recordingLookup = nil
        guard recordings != nil else { return }
        recordings = nil
        pauseView.showJumps(previous: false, next: false)
    }

    private func showRecordingJumps() {
        let date = layout.clockDate(at: playheadOffset)
        guard recordingLookup == nil, recordings?.surround(date) != true else { return }
        clearRecordingJumps()
        // What was read with the pause's pictures shows the buttons at once. The library is
        // still asked: a picture may have come or gone since.
        if let shownPause, case .ready(_, _, let known?) = pausePictures[shownPause], known.surround(date) { showJumps(to: known) }
        recordingLookup = Task { [weak self, library = services.library, capture = services.capture, end = shownPause.map { $0.end ?? $0.start }] in
            // Only a finished movie is found, and the one that ends the break may still be open.
            if let end { await capture.sealForViewing(through: end) }
            guard !Task.isCancelled else { return }
            let neighbors = try? await library.screenRecordings(around: date)
            guard let self, !Task.isCancelled else { return }
            recordingLookup = nil
            guard let neighbors, isPauseShown else { return }
            // A scroll can cross a single isolated picture during the seek.
            guard neighbors.surround(layout.clockDate(at: playheadOffset)) else {
                if let shownPause, case .ready(let before, let after, _) = pausePictures[shownPause] {
                    pausePictures[shownPause] = .ready(before: before, after: after, recordings: nil)
                }
                clearRecordingJumps()
                return showRecordingJumps()
            }
            showJumps(to: neighbors)
        }
    }

    private func showJumps(to neighbors: Library.ScreenRecordings) {
        recordings = neighbors
        func available(_ target: Date?) -> Bool {
            guard let target, target < now else { return false }
            return target < layout.start || layout.pictureGap(containing: layout.offset(for: target)) == nil
        }
        pauseView.showJumps(previous: available(neighbors.previous), next: available(neighbors.next))
    }

    /// Reads the pictures of the pauses the playhead can be in next. Those of the pauses it
    /// has left behind are kept while they are few, for a scroll back and forth, and a
    /// reading that has not finished for one of them is given up.
    private func preparePauses() {
        var near = Set(layout.pictureGaps(nearest: playheadOffset).map(pause(of:)))
        if let destinationPause { near.insert(destinationPause) }
        let isFull = pausePictures.count > Self.keptPauses
        for (pause, pictures) in pausePictures where !near.contains(pause) {
            if case .loading(let loading) = pictures {
                loading.cancel()
            } else if !isFull {
                continue
            }
            pausePictures[pause] = nil
        }
        for pause in near { loadPictures(of: pause) }
    }

    /// How many pauses keep their pictures: each pause's are two of 480 pixels across.
    private static let keptPauses = 12

    /// Loads the frames on either side of a pause and keeps their blurred pictures, unless
    /// that is done or under way.
    /// - Returns: The loading, while it goes on.
    @discardableResult private func loadPictures(of pause: Pause) -> Task<Void, Never>? {
        switch pausePictures[pause] {
        case .loading(let loading): return loading
        case .ready: return nil
        case nil: break
        }
        let loading = Task {
            func picture(at date: Date) async -> CGImage? {
                guard !Task.isCancelled else { return nil }
                await services.capture.sealForViewing(through: date)
                guard !Task.isCancelled, let frame = try? await services.library.frame(at: date),
                      !Task.isCancelled, let image = try? await services.imageProvider.image(for: frame),
                      !Task.isCancelled else { return nil }
                return await Task.detached { PauseView.blurred(image) }.value
            }
            let before = await picture(at: pause.start)
            let after = if let end = pause.end { await picture(at: end) } else { before }
            // The pictures' reading has finished the movies at both ends, so both are found.
            let middle = pause.start.addingTimeInterval((pause.end ?? now).timeIntervalSince(pause.start) / 2)
            let recordings = try? await services.library.screenRecordings(around: middle)
            guard !Task.isCancelled else { return }
            pausePictures[pause] = .ready(before: before ?? after, after: after ?? before, recordings: recordings)
            if shownPause == pause { showPictures(of: pause) }
        }
        pausePictures[pause] = .loading(loading)
        return loading
    }

    /// Gives `pauseView` the pictures of a pause, or none until they are read.
    private func showPictures(of pause: Pause) {
        let duration = (pause.end ?? now).timeIntervalSince(pause.start)
        if case .ready(let before, let after, _) = pausePictures[pause] {
            pauseView.show(before: before, after: after, duration: duration)
        } else {
            pauseView.show(before: nil, after: nil, duration: duration)
        }
    }

    /// Gives a piece of glass the light or the dark appearance. A popover is a window of
    /// its own; it takes the side of the control it opens from.
    private func adapt(_ glass: NSView, to tone: BackdropTone) {
        if glass.appearance?.name != tone.appearanceName { glass.appearance = NSAppearance(named: tone.appearanceName) }
        if glass === playbackControls.time { datePopover.setAppearance(glass.effectiveAppearance) }
        if glass === infoButton { infoPopover.setAppearance(glass.effectiveAppearance) }
    }

    /// Where a piece of glass is, or is going to, in the overlay.
    private func place(of glass: NSView) -> CGRect {
        if glass === zoomControl {
            // Where its platter is going to, also while it grows.
            view.convert(zoomControl.restingBounds, from: zoomControl)
        } else if glass === searchPanel {
            // Where it rests when open, also while it is closed or growing out of its
            // button, so it opens on the right side.
            searchPanel.superview.map { view.convert(searchPanel.restingFrame, from: $0) } ?? .null
        } else {
            view.convert(glass.bounds, from: glass)
        }
    }

    /// Puts each of `toneViews` under its group of glass.
    @objc private func placeToneViews() {
        for (group, tone) in toneViews {
            let frame = group.reduce(CGRect.null) { $0.union(place(of: $1)) }
            if !frame.isNull, tone.frame != frame { tone.frame = frame }
        }
    }

    /// Whether a piece of glass can be seen: neither it nor a view around it is hidden or
    /// fully transparent.
    private func isShown(_ glass: NSView) -> Bool {
        !glass.isHiddenOrHasHiddenAncestor && sequence(first: glass, next: \.superview).allSatisfy { $0.alphaValue > 0 }
    }

    /// Starts or stops the measuring of the brightness under the edge and the glass.
    /// It runs only while the overlay is shown: each measurement is work for the window server.
    private func measureBrightness(_ isMeasuring: Bool) {
        guard isMeasuring != (brightnessTimer != nil) else { return }
        brightnessTimer?.invalidate()
        brightnessTimer = nil
        guard isMeasuring else { return }
        let timer = Timer(timeInterval: BackdropBrightness.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.edgeEffect.measure()
                for (group, tone) in self.toneViews {
                    // The search panel is measured while it is closed too, so that it
                    // opens on the right side.
                    tone.measure(group.contains { $0 === self.searchPanel || self.isShown($0) })
                }
            }
        }
        timer.tolerance = BackdropBrightness.interval / 4
        RunLoop.main.add(timer, forMode: .common)
        brightnessTimer = timer
        timer.fire()
    }

    // MARK: Live picture at "Now"

    /// At "Now" in Cinema Mode the screen in the room shows the desktop as it is, while the
    /// screen is being recorded. The picture is the screen as it is, excluded apps included,
    /// and it is never recorded. In every other case (recording paused, the screen turned
    /// off, not allowed, an image that cannot be taken) the desktop itself shows through
    /// the overlay.
    private var canShowLive: Bool {
        isAtNow && displayID != nil && (services.preferences.isCinemaModeEnabled || isLiveExiting) && services.capture.state == .capturing
    }

    private var wantsLive: Bool { isOpen && canShowLive }

    /// Takes the first live picture before the overlay appears and holds it as large as
    /// the desktop it shows. The controls start dark, as the room is. So the overlay appears
    /// over the desktop with nothing left to change but the picture moving back.
    private func prepareLive() async {
        guard !isOpen, canShowLive, let displayID, let source = await services.capture.liveSource(of: displayID),
              let picture = try? await source(), !isOpen, canShowLive
        else { return }
        isLiveShown = true
        frameView.showLive(picture, held: !services.motion.reducesMotion())
        frameView.alphaValue = 1
    }

    private func updateLive() {
        if wantsLive { startLive() } else { stopLive(keepingPicture: false) }
    }

    private func startLive() {
        guard liveLink == nil, let displayID else { return }
        liveRun += 1
        let run = liveRun
        liveRequestsInFlight = 0
        liveFailures = 0
        liveShownNumber = liveRequestNumber
        let link = view.displayLink(target: self, selector: #selector(liveTick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 30, preferred: 30)
        link.add(to: .main, forMode: .common)
        liveLink = link
        Task {
            let source = await services.capture.liveSource(of: displayID)
            guard run == liveRun else { return }
            if let source {
                liveSource = source
                Self.logger.notice("Live picture: started")
            } else {
                Self.logger.notice("Live picture: no source, the desktop shows")
                stopLive(keepingPicture: false)
            }
        }
    }

    /// - Parameter keepingPicture: Whether the last live picture stays in the frame view,
    ///   for what replaces it there next.
    private func stopLive(keepingPicture: Bool) {
        if liveSource != nil { Self.logger.notice("Live picture: stopped") }
        let wasLive = liveLink != nil || isLiveShown
        liveLink?.invalidate()
        liveLink = nil
        liveSource = nil
        liveRun += 1
        isLiveShown = false
        guard !keepingPicture else { return }
        // Nothing stands in for the desktop at "Now": not a recorded frame either. The
        // view goes before its picture does, or it would show black where the picture was.
        if isAtNow, wasLive {
            frameView.layer?.removeAnimation(forKey: "opacity")
            frameView.alphaValue = 0
        }
        frameView.showLive(nil)
    }

    /// Asks for the next image unless two are on their way: one being composed and one
    /// whose pixels are being made readable. Images are never queued.
    @objc private func liveTick() {
        guard let liveSource, liveRequestsInFlight < 2, ContinuousClock.now >= liveHeldUntil else { return }
        liveRequestsInFlight += 1
        liveRequestNumber += 1
        let run = liveRun, number = liveRequestNumber
        Task {
            let picture = try? await liveSource()
            guard run == liveRun else { return }
            liveRequestsInFlight -= 1
            guard let picture else {
                // The choices of the recording changed, or the window server gave no image.
                liveFailures += 1
                if liveFailures >= 15 {
                    Self.logger.error("Live picture: 15 images in a row could not be taken")
                    stopLive(keepingPicture: false)
                }
                return
            }
            liveFailures = 0
            guard number > liveShownNumber, wantsLive, !isLiveShown || ContinuousClock.now >= liveHeldUntil else { return }
            liveShownNumber = number
            showLive(picture)
        }
    }

    private func showLive(_ picture: ScreenImage) {
        guard isLiveShown else {
            isLiveShown = true
            // Over the desktop the picture starts where the desktop is and moves back
            // into the room; over a recorded frame it takes the frame's place.
            let overDesktop = frameView.alphaValue == 0
            frameView.showLive(picture, receding: overDesktop && !services.motion.reducesMotion())
            if overDesktop {
                holdLive()
                frameView.layer?.removeAnimation(forKey: "opacity")
                frameView.alphaValue = 1
            } else {
                setFrameVisible(true)
            }
            return
        }
        frameView.showLive(picture)
    }

    private func holdLive() {
        guard !services.motion.reducesMotion() else { return }
        liveHeldUntil = .now + .seconds(Theater.duration)
    }

    /// Fades the recorded frame in over the live desktop, or back out at "Now".
    private func setFrameVisible(_ isVisible: Bool) {
        let alpha: CGFloat = isVisible ? 1 : 0
        services.motion.fade(0.15) { frameView.animator().alphaValue = alpha }
    }

    /// A place the overlay is sent to (`destinations`).
    private enum Destination {
        /// A moment, with the frame of a search result and the result.
        case moment(Date, frame: FrameReference? = nil, result: SearchResult? = nil)
        /// A picture on the other side of a screen recording break.
        case picture(Date, from: Date, Int)
        /// The first moment recorded from a time on, as the date chooser names it.
        case firstRecording(from: Date)
        /// The present.
        case present
    }

    /// Goes to a place, once the stretch of the timeline that holds it is loaded, unless a
    /// newer place was asked for meanwhile.
    private func go(to destination: Destination) async {
        switch destination {
        case .present:
            await extendToPresent()
            guard !destinations.hasWaiting else { return }
            stripView.skip(to: layout.duration)
        case .picture(let date, let origin, let change):
            if date < loadedStart { await loadEarlier(until: date) }
            let selected = layout.detachedFrame(at: layout.offset(for: date))
            let frame = try? await services.library.screenRecording(at: date, adjacentTo: origin, selected: selected?.id)
            guard !destinations.hasWaiting, isPauseShown, positionChange == change else { return }
            let offset = layout.offset(for: date)
            guard let frame, date >= layout.start, date < now, layout.pictureGap(containing: offset) == nil,
                  layout.canShow(frame, at: date) else {
                clearRecordingJumps()
                showRecordingJumps()
                return
            }
            openedResult = nil
            stripView.glide(to: offset)
            playheadDidMove(to: offset, showing: frame, isPictureJump: true)
            playheadDidJumpWhilePlaying()
        case .firstRecording(let date):
            // A chosen time may fall in a pause; show the first thing recorded from then on.
            await services.capture.sealForViewing()
            let target = (try? await services.library.firstRecordedDate(onOrAfter: date)) ?? date
            await go(to: .moment(target))
        case .moment(let date, let frame, let result):
            // The timeline reaches the moment: back to it, or on to the present.
            if date > now { await extendToPresent() }
            if date < loadedStart { await loadEarlier(until: date) }
            // A moment in a pause is shown with the pause's pictures, as one in a recording with its frame.
            if let gap = layout.pictureGap(containing: layout.offset(ofMoment: min(date, now))) {
                destinationPause = pause(of: gap)
                await destinationPause.flatMap(loadPictures)?.value
                destinationPause = nil
            }
            guard !destinations.hasWaiting else { return }
            setPlayheadOffset(layout.offset(ofMoment: min(date, now)), showing: frame, result: result)
        }
    }

    /// Shows a moment a link named, while the overlay is open.
    func show(_ date: Date) {
        collapseSearch()
        openedResult = nil
        destinations.request(.moment(date))
    }

    private func jump(to date: Date) {
        openedResult = nil
        destinations.request(.firstRecording(from: date))
    }

    /// Returns to the present, which has moved on since the overlay opened. The timeline is
    /// there at once and its drawing glides over, as when crossing a pause.
    @objc private func returnToNow() {
        destinations.request(.present)
    }

    func isOverSearch(_ event: NSEvent) -> Bool {
        isSearchExpanded && searchPanel.frame.contains(view.convert(event.locationInWindow, from: nil))
    }

    /// Scrubs the timeline with a scroll event, or zooms it with a pinch, from anywhere on
    /// the overlay. Returns `false` for gestures that belong to the search panel.
    func handleGesture(_ event: NSEvent) -> Bool {
        let location = view.convert(event.locationInWindow, from: nil)
        let optionScroll = event.type == .scrollWheel && event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.option]
        let ends = event.phase == .ended || event.phase == .cancelled || event.momentumPhase == .ended || event.momentumPhase == .cancelled
        // A gesture can finish over the search panel, or lose Option before momentum stops.
        if isZooming, event.type != .magnify && !optionScroll {
            isZooming = false
            timelineDidRest()
        }
        if !isZooming, isOverSearch(event) { return false }
        if event.type == .magnify {
            pinch(byMagnification: event.magnification, around: location, hasPhases: !event.phase.isEmpty, ends: ends)
            return true
        }
        // Option-scrolling zooms the timeline. It is the pinch for input that cannot pinch:
        // a mouse, or a remote session that does not forward trackpad gestures.
        if optionScroll {
            let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
            timelineIsMoving(restIsAnnounced: !event.phase.isEmpty || !event.momentumPhase.isEmpty)
            isZooming = !ends && (!event.phase.isEmpty || !event.momentumPhase.isEmpty)
            // One event changes the scale by at most a quarter, whatever the device reports.
            if delta != 0 { zoom(byMagnification: min(max(delta / 100, -0.25), 0.25), around: location) }
            // A trackpad's scroll ends with its momentum, or with the fingers when there is none.
            if ends {
                stripView.settleOutOfPause()
                timelineDidRest()
            }
            return true
        }
        // Everything else is ordinary scrolling, handed to the timeline's scroll view.
        stripView.scroll(with: event)
        return true
    }

    /// One step of a pinch, on a trackpad or on a touch screen.
    /// - Parameters:
    ///   - magnification: The change of scale since the step before.
    ///   - location: The middle of the pinch, in the view.
    ///   - hasPhases: Whether the pinch says when it ends.
    ///   - ends: Whether this step is its end.
    private func pinch(byMagnification magnification: CGFloat, around location: NSPoint, hasPhases: Bool, ends: Bool) {
        isZooming = !ends && hasPhases
        timelineIsMoving(restIsAnnounced: hasPhases)
        zoom(byMagnification: magnification, around: location)
        // Zooming around the pointer can bring a pause under the playhead.
        if ends {
            stripView.settleOutOfPause()
            timelineDidRest()
        }
    }

    /// A pinch of two fingers on a touch screen, anywhere but on the search panel.
    @objc private func pinch(_ recognizer: NSMagnificationGestureRecognizer) {
        // The recognizer tells the scale since the pinch began. A step is the change of it.
        let scale = max(1 + recognizer.magnification, 0.01)
        switch recognizer.state {
        case .began, .changed:
            if recognizer.state == .began { touchPinchScale = 1 }
            pinch(byMagnification: scale / touchPinchScale - 1, around: recognizer.location(in: view), hasPhases: true, ends: false)
            touchPinchScale = scale
        case .ended, .cancelled:
            pinch(byMagnification: 0, around: recognizer.location(in: view), hasPhases: true, ends: true)
        default:
            break
        }
    }

    /// An opening swipe belongs to the strip even when the panel appears under
    /// the pointer or a modifier is released. AppKit tracks it from its first event.
    func scroll(_ events: [NSEvent]) {
        for event in events { stripView.scroll(with: event) }
    }

    /// Zooms the timeline by a relative amount: positive zooms in, negative zooms out.
    /// - Parameter location: A point in the view, the pointer's during a pinch. The moment
    ///   at its horizontal position stays where it is, and the timeline grows or shrinks
    ///   around it. Without one, the moment under the playhead stays put.
    private func zoom(byMagnification magnification: CGFloat, around location: NSPoint? = nil) {
        let distanceFromPlayhead = location.map { stripView.convert($0, from: view).x - stripView.bounds.midX } ?? 0
        let anchorOffset = playheadOffset + TimeInterval(distanceFromPlayhead / pointsPerSecond)
        // The slider holds the base-2 logarithm of the scale, so a relative change in
        // scale is an addition here; the slider's range clamps it.
        zoomControl.value += log2(max(1 + Double(magnification), 0.1))
        zoomDidChange()
        guard distanceFromPlayhead != 0 else { return }
        setPlayheadOffset(anchorOffset - TimeInterval(distanceFromPlayhead / pointsPerSecond))
    }

    private func zoomDidChange() {
        services.preferences.timelineZoom = zoomControl.value
        stripView.pointsPerSecond = pointsPerSecond
        updateTimeTitle()
    }

    @objc private func toggleTextHighlight() {
        let isOn = textButton.state == .on
        frameView.isSelectableTextHighlighted = isOn
        // Turned on again, the toggle tells again what the reading came to.
        if !isOn { toldReading = nil }
        // AppKit fills a glass toggle that is on with the accent colour but, at the automatic
        // prominence, draws its symbol in the label colour of its appearance: dark on the fill
        // in the light appearance. At the primary prominence the symbol is drawn on the fill as
        // on every filled glass button (Return to Now). Off, a primary button would be filled too.
        textButton.tintProminence = isOn ? .primary : .automatic
        updateTextProgress()
    }

    /// The Highlight Text button, on, spins from the moment the picture shown has no
    /// selectable text yet until it has, or until its reading ends without any; then, when the
    /// reading did not make all of it selectable, a toast says so, once for each picture.
    private func updateTextProgress() {
        let isOn = textButton.state == .on
        textButton.showsProgress = isOn && frameView.isTextPending
        // Only over a picture whose text can be selected, once it is the picture of the moment
        // under the playhead: not at Now, in a pause or on the way to another moment, where a
        // reading that ends late is told once its picture shows again.
        guard isOn, textButton.isEnabled, isPictureOfPlayhead, let result = frameView.readingResult, frameView.readingNumber != toldReading else { return }
        toldReading = frameView.readingNumber
        guard let shortfall = FrameView.shortfall(of: result) else { return }
        toasts.show(symbol: NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: nil) ?? NSImage(), title: shortfall, over: view.window)
    }

    // MARK: Playback

    /// Where playing stops: the start of the next pause in recording, or the end of the
    /// timeline. In a pause there is nothing to play.
    private var playbackLimit: Date { layout.playbackLimit(from: playheadOffset) }

    /// Has the recording played from the moment under the playhead on. Where nothing can be
    /// heard from there, in a pause or at the end of the timeline, Play turns off.
    private func play() {
        let start = layout.clockDate(at: playheadOffset), end = playbackLimit
        guard end > start else { return setPlaying(false) }
        playbackTurn += 1
        services.playback.send(.play(from: start, until: end, turn: playbackTurn))
        playbackEnd = end
        playbackMoments = PlaybackMoments()
        updatePlaybackFollowing()
    }

    /// Runs the display link while sound moves the timeline, and only then: the
    /// recording plays, the user does not hold the timeline, the sound has not come to
    /// its end and the displays are awake. The link is the view's, so it follows the
    /// display the overlay is on and its refresh rate.
    ///
    /// When the sound stops moving the timeline, everything shows the moment the timeline
    /// rests at: while it moved, all but its position followed by the second.
    private func updatePlaybackFollowing() {
        let follows = isPlaying && !isHoldingSound && playbackEnd != nil && !services.screen.areDisplaysAsleep()
        if follows, playbackLink == nil {
            let link = view.displayLink(target: self, selector: #selector(playbackLinkDidFire))
            link.add(to: .main, forMode: .common)
            playbackLink = link
        } else if !follows, let link = playbackLink {
            link.invalidate()
            playbackLink = nil
            playheadDidMove(to: playheadOffset)
        }
    }

    @objc private func playbackLinkDidFire(_ link: CADisplayLink) {
        followPlayback(at: link.targetTimestamp)
    }

    /// The user moves or zooms the timeline while the recording plays: nothing is heard
    /// until the timeline rests.
    /// - Parameter restIsAnnounced: Whether the system will say when the movement has
    ///   ended, as it does for a gesture and a drag. A movement of another kind is taken
    ///   as ended when none has followed it for a moment.
    private func timelineIsMoving(restIsAnnounced: Bool) {
        guard isPlaying else { return }
        if !isHoldingSound {
            isHoldingSound = true
            services.playback.send(.pause)
            // From here on the timeline's position is the user's: no refresh writes it.
            updatePlaybackFollowing()
        }
        unannouncedRest?.cancel()
        unannouncedRest = restIsAnnounced ? nil : Task { [weak self, clock = services.clock] in
            // A movement after the sleep ended, before this task ran again, cancels it too.
            guard (try? await clock.sleep(for: Self.unannouncedRestDelay)) != nil, !Task.isCancelled else { return }
            self?.timelineDidRest()
        }
    }

    /// The timeline has come to rest: the recording plays on from the moment under the playhead.
    private func timelineDidRest() {
        unannouncedRest?.cancel()
        unannouncedRest = nil
        guard isPlaying, isHoldingSound else { return }
        isHoldingSound = false
        play()
    }

    /// The playhead went to a moment at once while the recording plays: it plays on from
    /// there, unless the jump is part of a movement that has not come to rest.
    private func playheadDidJumpWhilePlaying() {
        guard isPlaying, !isHoldingSound else { return }
        play()
    }

    @objc private func togglePlayback() {
        setPlaying(!isPlaying)
    }

    /// Plays the recording from the moment shown on, or stops playing it.
    private func setPlaying(_ isPlaying: Bool) {
        guard isPlaying != self.isPlaying else { return }
        self.isPlaying = isPlaying
        // The button names what a click does, as a player's does.
        let title = isPlaying ? String(localized: "Pause", comment: "A button of the timeline that stops playing the recording.") : Self.playTitle
        playbackControls.play.image = NSImage(systemSymbolName: isPlaying ? "pause.fill" : "play.fill", accessibilityDescription: nil)
        playbackControls.play.setAccessibilityLabel(title)
        playbackControls.play.toolTip = title
        updateTimeTitle()
        unannouncedRest?.cancel()
        unannouncedRest = nil
        isHoldingSound = false
        guard isPlaying else {
            // The timeline rests where the sound left it.
            playbackEnd = nil
            updatePlaybackFollowing()
            return services.playback.send(.stop)
        }
        play()
    }

    /// Places the timeline at the moment heard at a time on the host's clock: what the
    /// display link does at each refresh, for the time at which the refresh is shown.
    ///
    /// The timeline's position is a function of the player's clock alone, so the picture
    /// of the timeline and the sound cannot part, and a refresh that comes late or not at
    /// all changes nothing of where the next one puts it. Only the position is written at
    /// each refresh. The time, the info and the picture change when the moment comes to
    /// another second or to the next frame recorded (`PlaybackMoments`). What the player
    /// says of sound it played before it was last asked to play does not move the timeline.
    func followPlayback(at hostTime: TimeInterval) {
        guard isFollowingPlayback, let end = playbackEnd,
              let playing = services.playback.playing(at: hostTime), playing.turn == playbackTurn else { return }
        // The player counts in samples; the end of the sound is the moment asked for.
        let date = playing.hasEnded ? end : playing.date
        let offset = layout.offset(for: date)
        stripView.follow(offset)
        let previous = layout.clockDate(at: playheadOffset)
        playheadOffset = offset
        // A whole interruption can fall between ticks of the second hand.
        let covered = layout.pictureGap(containing: offset) != nil
        if playbackMoments.isDue(at: date) || covered != isPauseShown
            || (!covered && layout.crossesInterruption(from: previous, to: date)) {
            playheadDidMove(to: offset, isStepOfPlayback: true)
        } else if covered {
            updatePictureLabel(at: date)
        }
        // At the end of what can be heard, Play turns off.
        if playing.hasEnded { setPlaying(false) }
    }

    // MARK: Search

    /// The search button's frame in the overlay, where the panel grows from and shrinks to.
    private var searchPillFrame: NSRect {
        view.layoutSubtreeIfNeeded()
        return searchPill.convert(searchPill.bounds, to: view)
    }

    /// Sets the search button's title, followed by the shortcut that opens search, dimmed
    /// the way a menu shows a key equivalent beside its item.
    private func updateSearchPillTitle(_ title: String) {
        let font = searchPill.font ?? .systemFont(ofSize: NSFont.systemFontSize(for: searchPill.controlSize))
        // A long search is cut short at its end where the row has no room for it.
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let text = NSMutableAttributedString(string: title, attributes: [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph])
        text.append(NSAttributedString(
            string: "  " + KeyCommand.find.displayString, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph]
        ))
        searchPill.attributedTitle = text
        // Read out as the title alone; the shortcut is a hint for the eye.
        searchPill.setAccessibilityTitle(title)
    }

    @objc private func expandSearch() {
        guard !isSearchExpanded else { return searchPanel.focusQuery() }
        isSearchExpanded = true
        searchPill.isHidden = true
        searchPanel.expand(from: searchPillFrame)
        searchPanel.focusQuery()
    }

    /// Shrinks the search panel into the search button. Never closes the overlay.
    private func collapseSearch() {
        guard isSearchExpanded else { return }
        isSearchExpanded = false
        let title = searchPanel.queryTitle
        updateSearchPillTitle(title.isEmpty ? Self.searchTitle : title)
        view.window?.makeFirstResponder(self)
        searchPanel.collapse(to: searchPillFrame) { [self] in
            // A quick re-expand may have happened while the panel was shrinking.
            searchPill.isHidden = isSearchExpanded
        }
    }

    /// Scrubbing puts an unused search panel away, as the original does.
    private func collapseSearchIfIdle() {
        guard searchPanel.query.isEmpty else { return }
        collapseSearch()
    }

    /// Goes to a result's moment, and shows its frame with what matched outlined.
    func show(_ result: SearchResult) {
        collapseSearch()
        openedResult = nil
        destinations.request(.moment(result.date, frame: result.frame, result: result))
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    /// The results grid turns Escape into Cancel. It sends the action up the responder
    /// chain instead of forwarding the key to the window. Both routes close the overlay.
    override func cancelOperation(_ sender: Any?) {
        if !isSearchExpanded, !searchPanel.query.isEmpty { searchPanel.clear() }
        onClose?()
    }

    /// Performs the overlay's keys. The window offers every key press no view has used,
    /// so the keys work whether or not anything holds the keyboard focus; a text field
    /// with the focus uses the arrow keys itself.
    func performKey(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch (event.keyCode, modifiers) {
        case (53, _): cancelOperation(nil) // Escape
        // The arrow keys move the timeline a fixed distance on screen, whatever the zoom,
        // like the arrow keys of any scrolling view.
        case (123, []): nudgeTimeline(forward: false) // Left arrow
        case (124, []): nudgeTimeline(forward: true) // Right arrow
        // Space presses the button that has the keyboard focus, as on every Mac, and otherwise
        // plays and pauses, as in every player. A glass button leaves Space to the window.
        case (49, []):
            if let button = view.window?.firstResponder as? NSButton, button.isEnabled { button.performClick(nil) } else { togglePlayback() }
        default: return false
        }
        return true
    }

    private func nudgeTimeline(forward: Bool) {
        stripView.scroll(byPoints: forward ? Self.arrowKeyDistance : -Self.arrowKeyDistance)
    }

    /// Performs the overlay's shortcuts. The window offers them here first, so
    /// they work whatever has keyboard focus, including the search field.
    func performShortcut(with event: NSEvent) -> Bool {
        if KeyCommand.find.matches(event) {
            expandSearch()
        } else if KeyCommand.zoomIn.matches(event) || KeyCommand.zoomInWithoutShift.matches(event) {
            zoom(byMagnification: 0.5)
        } else if KeyCommand.zoomOut.matches(event) {
            zoom(byMagnification: -1.0 / 3) // The inverse step.
        } else if KeyCommand.copyImage.matches(event) {
            copyImage()
        } else if KeyCommand.getInfo.matches(event) {
            showMomentInfo()
        } else if KeyCommand.toggleCinemaMode.matches(event) {
            if !event.isARepeat { toggleCinemaMode() }
        } else if KeyCommand.undo.matches(event) {
            // The overlay has no menu bar with Edit's commands, so it takes their keys itself.
            undoOrBeep(redo: false)
        } else if KeyCommand.redo.matches(event) {
            undoOrBeep(redo: true)
        } else {
            return false
        }
        return true
    }

    /// Undoes or redoes the last change, the window's: a change of markers, or of the search
    /// field's text, which shares the window's undo manager.
    private func undoOrBeep(redo: Bool) {
        guard let undoManager, redo ? undoManager.canRedo : undoManager.canUndo else { return NSSound.beep() }
        if redo { undoManager.redo() } else { undoManager.undo() }
    }

    // MARK: Moment actions

    @objc private func showMoreMenu() {
        guard let holder = moreButton.superview else { return }
        // The menu once stayed open after a tap on a touch screen and took no touch, key or
        // click (2026-12-24). These lines say, if it happens again, what the menu was opened
        // from, which touches were still down, which gestures were going on, what the menu's
        // loop received and where, and how long it ran. A touch still down when the menu opens
        // can become the menu's mouse, so that later taps arrive as drags at its place.
        let opened = ContinuousClock.now
        Self.logger.notice("More menu: opened by event type \(NSApp.currentEvent?.type.rawValue ?? 0, privacy: .public) \(NSApp.currentEvent.map { Self.pointer(of: $0) } ?? "", privacy: .public); gestures going on: \(self.gesturesGoingOn(), privacy: .public)")
        var received = 0
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .any) { event in
            received += 1
            // Enough to see what arrives, and never a stream.
            if received <= 40 {
                Self.logger.notice("More menu: received event type \(event.type.rawValue, privacy: .public) \(Self.pointer(of: event), privacy: .public), \(received, privacy: .public) so far, after \((ContinuousClock.now - opened).formatted(.units(allowed: [.milliseconds])), privacy: .public)")
            }
            return event
        }
        // Opened as a pull-down menu above the button, which AppKit places by the height it
        // draws, taller for a touch than for the pointer. A menu placed at a point was moved
        // over the button, with Close Timeline where More is, so a second tap chose it.
        let menu = moreMenu()
        menu.insertItem(NSMenuItem(), at: 0)  // A pull-down menu's first item is its title, not shown.
        let cell = NSPopUpButtonCell(textCell: "", pullsDown: true)
        cell.menu = menu
        cell.preferredEdge = .maxY
        // AppKit places a pull-down by the view it opens in, so the menu opens in an empty view
        // that reaches a gap above the button, and ends clear of the button's glass, pressed too.
        // The view is there only while the menu is open.
        let gap: CGFloat = 8
        var frame = moreButton.frame
        frame.size.height += gap
        if holder.isFlipped { frame.origin.y -= gap }
        let anchor = NSView(frame: frame)
        holder.addSubview(anchor, positioned: .below, relativeTo: moreButton)
        cell.performClick(withFrame: anchor.bounds, in: anchor)
        anchor.removeFromSuperview()
        if let monitor { NSEvent.removeMonitor(monitor) }
        Self.logger.notice("More menu: closed after \((ContinuousClock.now - opened).formatted(.units(allowed: [.milliseconds])), privacy: .public), \(received, privacy: .public) events received")
    }

    /// Where an event points: for a touch event every touch the device still counts, with its
    /// identity, phase and place in the window; for a mouse event its place and window.
    private static func pointer(of event: NSEvent) -> String {
        switch event.type {
        case .directTouch, .gesture:
            let touches = event.allTouches().map { touch in
                let place = touch.type == .direct ? touch.location(in: nil) : touch.normalizedPosition
                return "\(UInt(bitPattern: touch.identity.hash) % 10_000) \(touch.phase.rawValue) at \(Self.coordinate(place.x)),\(Self.coordinate(place.y))"
            }
            return "touches [\(touches.joined(separator: "; "))]"
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged, .mouseMoved, .otherMouseDown, .otherMouseUp, .otherMouseDragged:
            return "at \(Self.coordinate(event.locationInWindow.x)),\(Self.coordinate(event.locationInWindow.y)) in window \(event.windowNumber)"
        default:
            return ""
        }
    }

    /// A coordinate in whole points, and never a stop on a value that is not a number.
    private static func coordinate(_ value: CGFloat) -> String {
        value.isFinite && abs(value) < 1_000_000_000 ? String(Int(value.rounded())) : "?"
    }

    /// The gesture recognizers of the window that are not waiting for a gesture, by kind and state.
    private func gesturesGoingOn() -> String {
        var found: [String] = []
        func visit(_ view: NSView) {
            for recognizer in view.gestureRecognizers where recognizer.state != .possible {
                found.append("\(type(of: recognizer)) \(recognizer.state.rawValue) on \(type(of: view))")
            }
            view.subviews.forEach(visit)
        }
        if let content = view.window?.contentView { visit(content) }
        return found.isEmpty ? "none" : found.joined(separator: ", ")
    }

    /// Built when opened so checks and available actions follow the displayed moment.
    func moreMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector, key: KeyCommand? = nil, isEnabled: Bool = true, image: NSImage? = nil, checked: Bool = false) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key?.character ?? "")
            if checked { item.state = .on }
            item.image = image
            // AppKit hides an item's image unless the item asks for it.
            if image != nil { item.preferredImageVisibility = .visible }
            item.target = self
            item.isEnabled = isEnabled
            item.keyEquivalentModifierMask = key?.modifiers ?? []
            menu.addItem(item)
        }
        let hasFrame = shownPicture != nil
        // As Final Cut Pro names its items.
        add(hasMarker ? Self.deleteMarkerTitle : Self.addMarkerTitle, #selector(toggleMarker),
            // The global shortcut, which adds or deletes the marker in view while the overlay is open.
            key: GlobalShortcut.marker.shortcut.map(KeyCommand.init), image: hasMarker ? MarkerSymbol.delete : MarkerSymbol.marker)
        add(String(localized: "Save Image…", comment: "A command that saves the picture of the screen shown as a file."), #selector(saveImage), isEnabled: hasFrame)
        add(String(localized: "Copy Image", comment: "A command that copies the picture of the screen shown."), #selector(copyImage), key: .copyImage, isEnabled: hasFrame)
        add(Self.getInfoTitle, #selector(showMomentInfo), key: .getInfo, isEnabled: !isAtNow)
        menu.addItem(.separator())
        add(String(localized: "Delete Recordings…", comment: "A command in the timeline’s More menu. It asks for a period of time and deletes what was recorded then."),
            #selector(deletePeriod), isEnabled: !layout.isEmpty)
        menu.addItem(.separator())
        add(String(localized: "Cinema Mode", comment: "A checkmarked command in the timeline’s More menu. It shows the whole recorded screen above the controls in a dark cinema."),
            #selector(toggleCinemaMode), key: .toggleCinemaMode, checked: services.preferences.isCinemaModeEnabled)
        menu.addItem(.separator())
        add(services.preferences.isRecordingEnabled ? String(localized: "Pause Recording", comment: "A command that stops recording until the user resumes it.") : String(localized: "Resume Recording", comment: "A command that starts recording again after a pause."), #selector(toggleRecording))
        add(SystemString.settings.text, #selector(openSettings))
        menu.addItem(.separator())
        // "Close" plus the name of what closes, as in Apple's "Close Quick Look".
        add(String(localized: "Close Timeline", comment: "A command that closes the timeline."), #selector(closeOverlay), key: .closeOverlay)
        return menu
    }

    /// Asks for a period, about the moment shown at first, and deletes what was recorded then.
    @objc private func deletePeriod() {
        guard let ask else { return }
        let question = PeriodDeletionAlert(around: isAtNow ? nil : layout.date(at: playheadOffset), now: presentDate())
        Task {
            guard await ask(question.alert) == .alertFirstButtonReturn, let period = question.period else { return }
            // Try Again deletes what was recorded until the user confirmed, and nothing after it.
            await delete(from: period.start, to: min(period.end, Date()), ask: ask)
        }
    }

    private func delete(from start: Date, to end: Date, ask: @escaping (NSAlert) async -> NSApplication.ModalResponse) async {
        // The sound playing was read ahead.
        setPlaying(false)
        let deletion = await services.deleteRecordings(from: start, to: end)
        await showDeletion()
        // What is left is told in the alert, and only a deletion that left nothing is confirmed.
        let hasUntold = (try? await services.library.untoldDeletionProblems().isEmpty) != true
        guard hasUntold || deletion.problem != nil else {
            toasts.show(
                symbol: NSImage(systemSymbolName: "trash.fill", accessibilityDescription: nil) ?? NSImage(),
                title: String(localized: "Recordings Deleted", comment: "Shown briefly after the recordings of a period the user chose were deleted."),
                over: isOpen ? view.window : nil
            )
            return
        }
        await SettingsCatalog.tellDeletionProblems(
            after: deletion, retrying: { [services] in await services.deleteRecordings(from: start, to: end) },
            services: services, strings: .app, ask: { await ask($0) }
        )
        await showDeletion()
    }

    /// Takes what was deleted off the timeline and out of the search's results.
    private func showDeletion() async {
        guard isOpen else {
            keepsDeletedRecordings = true
            return
        }
        await reloadLayout(through: now)
        searchPanel.recordingsWereDeleted()
        // Nothing of what was loaded may be left: the timeline is at Now then.
        if isAtNow, currentFrame != nil { playheadDidMove(to: playheadOffset) }
    }

    @objc private func toggleCinemaMode() {
        view.layoutSubtreeIfNeeded()
        services.preferences.isCinemaModeEnabled.toggle()
        let animated = !services.motion.reducesMotion()
        // Switched off at "Now", the live picture grows back to the size of the desktop it
        // shows, and only then gives way to the desktop.
        isLiveExiting = !services.preferences.isCinemaModeEnabled && animated && isLiveShown && liveLink != nil
        updateCinemaMode(animated: animated)
        if isLiveExiting {
            holdLive()
            Task {
                try? await Task.sleep(for: .seconds(Theater.duration))
                guard isLiveExiting else { return }
                isLiveExiting = false
                updateLive()
            }
        }
        updateLive()
    }

    @objc private func closeOverlay() {
        onClose?()
    }

    /// Adds a marker at the moment under the playhead, or deletes the one marker there nearest
    /// to it. A marker belongs to the time itself, so it appears exactly at the playhead. At
    /// "Now" the marker is added at the present moment.
    @objc func toggleMarker() {
        Task {
            let library = services.library
            let change: Library.MarkerChange
            // The toast says what the library did, so it is shown only once it has, and not
            // what this view last read of it: a press made before the markers of an earlier
            // one were read again toggles back.
            do {
                if isAtNow {
                    let date = presentDate()
                    try await library.addMarker(at: date)
                    change = .added(date)
                } else {
                    change = try await library.toggleMarker(at: layout.date(at: playheadOffset), within: markerRange)
                }
            } catch {
                NSSound.beep()
                return
            }
            await applied(change)
        }
    }

    /// Confirms a change of markers that the library made, offers to undo it, and shows the
    /// markers as they now are.
    private func applied(_ change: Library.MarkerChange) async {
        offerUndo(of: change)
        await show(change)
    }

    /// Registers the change's reverse with the window's undo manager, named for the command.
    private func offerUndo(of change: Library.MarkerChange) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { controller in
            MainActor.assumeIsolated { controller.reverse(change) }
        }
        switch change {
        case .added: undoManager.setActionName(Self.addMarkerTitle)
        case .deleted: undoManager.setActionName(Self.deleteMarkerTitle)
        }
    }

    private func show(_ change: Library.MarkerChange) async {
        switch change {
        case .added:
            toasts.show(symbol: MarkerSymbol.marker, title: Self.markerAdded, over: view.window)
        case .deleted:
            toasts.show(symbol: MarkerSymbol.delete, title: Self.markerDeleted, over: view.window)
        }
        // A marker at "Now" must be on the timeline and its picture readable right away.
        if case .added(let date) = change {
            if date > now { await extendToPresent() } else { await services.capture.sealForViewing(through: date) }
        }
        // A lone marker can split a gap in two. Undo and redo change it too.
        let date = switch change {
        case .added(let date), .deleted(let date): date
        }
        if layout.isEmpty || date <= layout.start || layout.pictureGap(containing: layout.offset(for: date)) != nil {
            await reloadLayout(through: now)
            if !isAtNow { showPause(layout.pictureGap(containing: playheadOffset)) }
        } else {
            await reloadMarkers()
        }
        updateStripAccessibility()
        searchPanel.refresh()
    }

    /// Undoes a change of markers, or redoes it, by the marker's own time. The reverse of the
    /// reverse is registered at once, inside the undo manager's undo or redo, so it becomes
    /// the redo or the undo.
    private func reverse(_ change: Library.MarkerChange) {
        let reversed: Library.MarkerChange = switch change {
        case .added(let date): .deleted(date)
        case .deleted(let date): .added(date)
        }
        offerUndo(of: reversed)
        Task {
            do {
                switch reversed {
                case .added(let date): try await services.library.addMarker(at: date)
                case .deleted(let date): try await services.library.deleteMarker(at: date)
                }
            } catch {
                // What is offered to undo next would undo what did not happen.
                undoManager?.removeAllActions(withTarget: self)
                NSSound.beep()
                return
            }
            await show(reversed)
        }
    }

    /// A request for the present makes what was recorded up to it readable at once.
    private func extendToPresent() async {
        await services.capture.sealForViewing()
        await reloadLayout(through: presentDate())
    }

    @objc private func copyImage() {
        guard let image = shownPicture?.image else {
            NSSound.beep()
            return
        }
        NSPasteboard.general.clearContents()
        // Confirmed only once the pasteboard has taken it.
        guard NSPasteboard.general.writeObjects([NSImage(cgImage: image, size: .zero)]) else {
            NSSound.beep()
            return
        }
        toasts.show(symbol: NSImage(systemSymbolName: "doc.on.doc.fill", accessibilityDescription: nil) ?? NSImage(), title: String(localized: "toast.copied", defaultValue: "Copied", comment: "Shown briefly after the user copied the picture of the screen."), over: view.window)
    }

    @objc private func saveImage() {
        guard let (frame, image) = shownPicture else { return NSSound.beep() }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = String(localized: "picture.fileName", defaultValue: "\(LocalizedText.appName) \(frame.date.formatted(.iso8601.dateSeparator(.dash).timeSeparator(.omitted)))", comment: "The name of a picture of the screen saved as a file, without its extension: the first placeholder is the app’s name as translated for the Finder, the second when the picture was taken, as numbers.") + ".png"
        // The save panel takes focus, which closes the overlay; the image is already in hand.
        beginSavePanel?(panel) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            // A picture that was not saved says why, in the system's words for the error.
            do {
                guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: url])
                }
                try data.write(to: url)
            } catch {
                self?.presentError?(error)
            }
        }
    }

    @objc private func toggleRecording() {
        services.preferences.isRecordingEnabled.toggle()
    }

    @objc private func openSettings() {
        onClose?()
        onOpenSettings?(nil)
    }

    /// Stops what the overlay does only for someone looking at it: reading the text of the
    /// picture, the search's raise of the newest frames, playing, and the popovers. A popover's window does not go away with the window it
    /// points into, so the overlay closes its popovers when it closes.
    /// - Parameter animated: Whether the popovers fade, as when the user closes the overlay;
    ///   not when the app quits, where nothing may be left of them when the app's windows are closed.
    func willClose(animated: Bool) {
        isOpen = false
        positionChange += 1
        clearRecordingJumps()
        visibilityChanged(false)
        // The picture stays while the overlay fades out.
        stopLive(keepingPicture: true)
        isZooming = false
        stripView.cancelScroll()
        frameView.stopAnalysis()
        searchPanel.willClose()
        // A recording does not play on with nobody looking, nor start by itself at the next opening.
        setPlaying(false)
        dismissInfo(animated: animated)
        for place in [datePopover] + searchPanel.popoverPlaces {
            place.close(animated: animated)
        }
    }

    // MARK: Moment info

    /// Remember a failed frame for its own moment without associating its text with
    /// another position whose picture is still loading.
    private var failedPictureAtPlayhead: FrameReference? {
        isPictureOfPlayhead ? unreadableFrame : nil
    }

    /// Match the frame details to the visible picture, including a frame stamped at
    /// the start of a pause. The state of the moment still comes from its own date.
    func momentInfo(at date: Date) async throws -> MomentRecord {
        if date == momentDate {
            if let frame = failedPictureAtPlayhead {
                let pictureDate = layout.clockDate(at: playheadOffset)
                return try await services.library.moment(at: date, unreadable: frame, pictureDate: pictureDate)
            }
            return try await services.library.moment(at: date, showing: shownPicture?.frame)
        }
        if layout.pictureGap(containing: layout.offset(ofMoment: date)) != nil, date >= layout.start, date <= layout.end {
            return try await services.library.moment(at: date, showing: nil)
        }
        return try await services.library.moment(at: date)
    }

    /// Shows everything recorded about the moment under the playhead, in a popover.
    @objc private func showMomentInfo() {
        guard momentDate != nil else { return NSSound.beep() }
        if openingInfo || infoPopover.isShown { return dismissInfo() }
        openingInfo = true
        infoReadings = MomentInfoReadings()
        followWithInfo()
    }

    private func dismissInfo(animated: Bool = true) {
        openingInfo = false
        infoReadings = MomentInfoReadings()
        infoRequests.dropWaiting()
        infoIcons.dropWaiting()
        infoPopover.close(animated: animated)
    }

    /// Has the open info show the moment the timeline shows. The library is read for it
    /// away from the main thread, for the latest moment first.
    /// - Parameter isStepOfPlayback: Whether the timeline came to the moment by itself,
    ///   following the recording as it plays; then the info is read for one moment in each
    ///   second (`MomentInfoReadings`).
    private func followWithInfo(isStepOfPlayback: Bool = false) {
        guard openingInfo || (infoPopover.isShown && infoReadings.latest != nil), let momentDate else { return }
        let previous = infoReadings.latest.map { layout.pictureGap(containing: layout.offset(ofMoment: $0)) }
        let changed = previous.map { $0 != layout.pictureGap(containing: playheadOffset) } ?? false
        let frameID = (currentFrame ?? failedPictureAtPlayhead)?.id
        guard infoReadings.begin(for: momentDate, frameID: frameID, isStepOfPlayback: isStepOfPlayback && !changed) else { return }
        infoRequests.request(momentDate)
    }

    /// Shows the info of the moment the timeline was moved to, in the info that is open.
    /// When the library cannot be read for it, the info closes, as it does not open for a
    /// moment that cannot be read: what it holds is about the moment before.
    private func updateMomentInfo(at date: Date) async {
        let panel = infoPopover.contentViewController
        guard openingInfo || infoPopover.isShown else { return }
        let record = try? await momentInfo(at: date)
        guard !infoRequests.hasWaiting, infoReadings.latest == date, !isAtNow else { return }
        if openingInfo {
            openingInfo = false
            guard let record else { return NSSound.beep() }
            let details = describe(record)
            let icon = details.header.icon(in: record.site)
            let controller = MomentInfoViewController(
                details: details, siteIcon: icon, preferences: services.preferences, motion: services.motion,
                artwork: { [library = services.library] name in
                    do {
                        return try await library.artwork(named: name)
                    } catch {
                        Self.logger.error("Could not read artwork: \(error, privacy: .private)")
                        return nil
                    }
                }
            )
            infoPopover.show(controller, relativeTo: infoButton.bounds, of: infoButton, preferredEdge: .maxY)
            requestSiteIcon(of: details.header, stored: record.site)
            return
        }
        guard infoPopover.isShown, let controller = panel as? MomentInfoViewController,
              infoPopover.contentViewController === controller else { return }
        guard let record else { return dismissInfo() }
        let details = describe(record)
        // A site is asked for its icon when the info comes to show it, not while it stays.
        let isAnotherSite = details.header.iconHost != controller.details.header.iconHost
            || details.header.bundleID != controller.details.header.bundleID
        // A snapshot without a site can arrive after the icon it lacked.
        let icon = details.header.icon(in: record.site)
        controller.show(details, siteIcon: !isAnotherSite && record.site == nil ? controller.siteIcon : icon)
        if isAnotherSite { requestSiteIcon(of: details.header, stored: record.site) }
    }

    private func describe(_ record: MomentRecord) -> MomentDescription {
        var displayNames: [UInt32: String] = [:]
        for screen in NSScreen.screens {
            if let displayID = screen.displayID { displayNames[displayID] = screen.localizedName }
        }
        return MomentDescription(record, displayNames: displayNames, appName: AppCatalog.shared.name(for:))
    }

    private func requestSiteIcon(of header: MomentDescription.Header, stored: SiteRecord?) {
        infoIcons.dropWaiting()
        guard let host = header.iconHost, let app = header.bundleID, stored == nil,
              !services.preferences.excludedBundleIDs.contains(app) else { return }
        infoIcons.request((host, app))
    }

    private func fetchSiteIcon(for host: String, app: String) async {
        guard infoPopover.isShown, infoReadings.latest != nil,
              let controller = infoPopover.contentViewController as? MomentInfoViewController,
              controller.details.header.acceptsIcon(from: host, app: app, excluding: services.preferences.excludedBundleIDs),
              let icon = await services.siteIcons.icon(for: host, allowed: { [exclusions = services.preferences.agentExclusions] in
                  !exclusions.current.contains(app)
              }),
              infoPopover.isShown, infoPopover.contentViewController === controller, !infoIcons.hasWaiting, infoReadings.latest != nil,
              controller.details.header.acceptsIcon(from: host, app: app, excluding: services.preferences.excludedBundleIDs) else { return }
        controller.setSiteIcon(icon)
    }

    // MARK: Date picker

    @objc private func showDatePicker() {
        let controller = DateJumpViewController(
            // The chooser reaches the present, which has moved on since the timeline was loaded;
            // a time after the timeline's end extends it (`go(to:)`).
            library: services.library, date: layout.date(at: playheadOffset), now: presentDate(), calendar: .current
        )
        controller.onJump = { [weak self] in self?.jump(to: $0) }
        datePopover.show(controller, relativeTo: playbackControls.time.bounds, of: playbackControls.time, preferredEdge: .maxY)
    }
}

/// The overlay's view, which has the timeline keep the moment shown as its size changes.
private final class OverlayView: NSView {
    /// Runs the change of size it is given.
    var resizing: ((() -> Void) -> Void)?

    override func setFrameSize(_ newSize: NSSize) {
        guard let resizing, newSize != frame.size else { return super.setFrameSize(newSize) }
        resizing { super.setFrameSize(newSize) }
    }
}
