# Lessons

What was learned while building, that the next change should not have to learn again. Read "AppKit and glass" and "Tests and tools" before writing interface code or a test of it.

## Dependencies and private API

- There are no third-party dependencies. SQLite is the system's (3.54, FTS5 enabled), used through a small wrapper. The embedding model's tokenizer is this app's own, about 150 lines, reading the `tokenizer.json` that comes with the model; it gives the same tokens as the reference implementation. The model itself is downloaded data, not code.
- The app is not sandboxed: reading other apps' windows through the Accessibility API is not available to sandboxed apps.
- Private API is used in three places, each looked up by name with a fallback: the soft edge under the timeline (`TimelineEdgeEffectView`), the trackpad tap (`TrackpadHaptics`) and the end of a swipe's momentum (`TimelineStripView`).

## System behavior

- **Ask for an element's attributes in one message.** `AXUIElementCopyMultipleAttributeValues` answers for six attributes in about the time one `AXUIElementCopyAttributeValue` takes. Read that way, the whole tree of a long web page (10,000 to 15,000 elements) took 0.4 to 0.95 s in Safari, Chrome and Firefox, and Mail's main window 0.5 s.
- **Chrome builds its accessibility tree when asked; an Electron app does not.** A Chrome instance launched a moment before, with `AXEnhancedUserInterface` false, answered with the whole page (15,000 elements). An Electron app launched the same way gave 12 elements, the window's frame only, until `AXManualAccessibility` was set to true on its application element; the next read gave its content. Apps that are not Electron refuse the attribute (`attributeUnsupported`), so it can be offered to every app. An app that is still starting answers `cannotComplete`; ask again later. Another assistive app on the same Mac may have set the attribute already, which hides the difference.

- The lock state has no public API. The session dictionary's `CGSSessionScreenIsLocked` key and the distributed notifications `com.apple.screenIsLocked` and `com.apple.screenIsUnlocked` are undocumented names. The key is read on every pass, so the notifications only make the time exact; if they stop coming, the state is still found within one pass.
- Core Audio's list of processes says which app uses the microphone and which plays sound, but only for this Mac's own devices. Sound sent to an AirPlay speaker does not show there.
- Camera use is read from the devices (`kCMIODevicePropertyDeviceIsRunningSomewhere`); which app uses the camera is not available.
- A source of state is easier to make reliable as "read what holds now, often" than as "follow every notification": a missed notification then costs accuracy, not correctness.
- SQLite refuses to drop a column that has a `REFERENCES` clause. Replacing such a column means building the table again under another name, copying, dropping and renaming, then making its indexes again.
- A value kept as JSON can still be searched quickly: an index on `json_extract(value, '$.key')`, or a partial index whose `WHERE` repeats the query's condition word for word. The query must use the very same expression.
- A migration that needs a value from outside the database (here, this Mac's hardware identifier) reads it from a temporary table that the migrating code fills in first. The migration stays plain SQL.
- The window list (`CGWindowListCopyWindowInfo`) gives titles only with the Screen Recording permission. Many apps keep invisible windows on layer 0; those with no opacity or no size are left out.
- A command stream is asynchronous for its callers. A test that changes a source and then reads the library must first wait for the stream to drain (`ActivityRecorder.drain()`).
- **Setting `frame` on a layer with a transform sets its transformed size.** A layer scaled to 1.12 and given the view's bounds as its `frame` gets bounds 1/1.12 of the view, and shows as an inset rectangle when the scale returns to 1. Layers that are scaled are laid out with `bounds` and `position` (`PauseView`).
- **A late frame is not a rest.** Redraws during a scroll can come 30 to 50 ms apart when the main thread is busy. Anything that tells movement from rest by the time between redraws needs an interval well above that; the tick trail uses its own settling time (`TimelineTickWake`).
- **A scroll view can be told where momentum should end.** `NSScrollView` has a delegate (`delegate`, `setDelegate:`) that AppKit does not declare. When a swipe's momentum begins it is sent `scrollViewBeganMomentum:withVelocity:targetContentOffset:` with the clip view origin the momentum would reach, as a pointer the delegate may write to; the scroll view then decelerates to the origin written. It is the counterpart of UIKit's `scrollViewWillEndDragging(_:withVelocity:targetContentOffset:)`, and `NSScrubber` and the sideways-scrolling sections of `NSCollectionView` use it. With a document view that is not compatible with responsive scrolling the call arrives on the main thread. Changing the scroll position in the middle of a swipe instead (to jump a pause) keeps the momentum but lets the content decide how far a swipe goes, which stops feeling like a scroll view.
- **A pinch only reaches the frontmost app.** macOS delivers magnify events only there; a key non-activating panel of a background app gets scroll events but not these. So the app makes itself frontmost while the overlay is up and activates the previous app on closing. `NSApp.activate()` is declined while another app is in use; what works without deprecated calls is setting `kAXFrontmostAttribute` on the app's own accessibility element, which needs no Accessibility permission. A pinch made through a remote desktop session produces no events at all.
- **A borderless panel can still be resized at a screen edge.** The overlay's minimum and maximum size are both set to its screen's size each time it opens.
- **Whatever keeps a captured frame keeps one of the stream's surfaces.** A stream has `queueDepth` of them and delivers nothing while none is free. An HEVC encoder that may reorder frames keeps three source frames until a fourth follows, so with a queue depth of 3 capture stopped after four frames, until something restarted the streams. Frame reordering is off; on recorded screens it made files no smaller. `ChunkWriterTests` checks that earlier frames are let go.
- **Decoding a frame is slower than scroll events arrive.** An exact frame of a 5K chunk takes 30 to 120 ms, more the further it is from a key frame, and scroll events come every 8 to 16 ms. Cancelling the decode for each newer position showed nothing until the scrolling stopped, and a cancelled `AVAssetImageGenerator` request still ran to its end, so the abandoned ones queued ahead of the last. The timeline finishes and shows the decode in progress, then takes the newest position.
- **An `AVURLAsset` knows only the frames its file held when it was first read.** For the chunk being recorded, a later frame fails with "Cannot Open". `FrameImageProvider` reads the file again on failure. The newest frames (up to a movie fragment, 5 frames) are in the library before they are on disk; the last readable frame stands in for them.
- **ScreenCaptureKit lists an app only once it has a window.** The overlay window is created at launch so the app can be excluded from capture by process ID.
- **The Live Text button VisionKit adds to an image could not be reached** in the overlay, so it is hidden and the overlay has its own toggle.
- **Glass in the overlay does not turn light or dark by itself.** `BackdropTone` measures the frame and each control's `appearance` is set to match.
- **Regular glass shows its tint as gray while the app is inactive.** The timeline's bars use the clear style.
- **`NSGlassEffectView` resizes step by step while a plain layer-backed view jumps to its final frame.** The search panel has `layerContentsRedrawPolicy = .duringViewResize` so both step together.
- **An inset `NSTableView` pads only its top.** A list that should have equal space above and below needs a matching bottom inset on its scroll view.
- **A menu closes on a choice.** A list that stays open while items are ticked is a popover with a checklist.
- **The scroll edge effect outside a scroll view.** The public route (a bottom accessory over an `NSScrollView`) draws either nothing or a uniform blur with a separator. The private `NSScrollPocket` draws nothing when created directly. Its parts work in any view: a `CABackdropLayer` with the `variableBlur` `CAFilter` (`inputRadius`, `inputMaskImage`, `inputNormalizeEdges`). With `windowServerAware` it blurs the desktop behind a clear window too. Set the backdrop layer's `scale` to 1: by default it samples at a reduced scale, which softens everything under the layer and shows as a line at its top. A progressive blur needs room: at 32 points the radius is 4 and the veil above it does most of the work of legibility. With Reduce Transparency the blur is off and the veil nearly solid.
- **Trackpad taps.** A trackpad's actuator is driven by a numbered pattern: 15 and 16 are the alignment and level-change taps that `NSHapticFeedbackManager` uses, 1 to 6 are the clicks of a press at different strengths. On some trackpads 15 and 16 are accepted and not felt while 1 to 6 are; a quiet click setting (`ActuationStrength = 0`) may be related. `TrackpadHaptics` sends pattern 1, the lightest click, to every trackpad.
- **Saving app icons** costs 10 to 23 KB per app, and PNG encoding 1 to 19 ms per app once per launch; the row is written only when the look differs.
- **AVFoundation.** `AVAssetWriterInputPixelBufferAdaptor`, `startWriting()` and `isReadyForMoreMediaData` are deprecated in macOS 27. The writer uses `inputPixelBufferReceiver(for:pixelBufferAttributes:)`, `start()` and the receiver's async `append`.
- **⌃⌥Space** is the system's "Select next source in Input menu", which is off by default.

## AppKit and glass

- **Insetting a rectangle that is too small gives the null rectangle.** `insetBy(dx:dy:)` on a rectangle narrower than twice the inset does not give a negative size: it gives `CGRect.null`, whose origin is infinite. A frame computed from a superview's bounds before the first layout then makes AppKit log "Invalid view geometry: x is infinity". Check the size before insetting.

- **Overlapping glass does not fuse.** A glass view behind a glass button in the same container renders over the button's symbol and shows as two shapes when pressed. One glass view per visible surface.
- **Do not constrain a glass view's `contentView` to the glass.** Put the control in a wrapper and constrain inside it.
- **To match a system control's drawing, ask the control** (`imageRect(forBounds:)`), do not tune insets by eye. The zoom platter's symbol takes its frame from the button's own `NSButtonCell.imageRect(forBounds:)`, which is what makes it pixel-exact.
- **Animating a view together with its glass:** set final frames inside one implicit animation group; a zero-duration animator call followed by an animated one in the same turn loses the starting frame.
- **View order decides who gets the click.** An image view above its click target swallows the click.
- **Transparent windows drop events** in their clear areas unless `ignoresMouseEvents` is set to `false` explicitly.
- **Resizing a scroll view's document posts a scroll notification.** Mark geometry changes as programmatic, or they are taken for user scrolls.
- **Rewriting a scroll `CGEvent`:** read the line, fixed-point and point deltas before writing any; setting the line delta recomputes the other two.
- **Dynamic colors must be resolved when drawing.** A `labelColor` with an alpha applied is frozen in the appearance it was created under.
- **`NSMenuItem.image` is hidden by default on macOS 27;** `preferredImageVisibility = .visible` opts an item back in.
- **A switch inside a menu draws inactive**, because the menu window is never key. Use a checkmark item.
- **A view with a `layout` property hides `NSView.layout()`.** `TimelineTrackView` places its bars in `viewWillDraw`.
- **Glass bars cost more while scrolling.** WindowServer CPU with tinted glass bars is the same as with flat bars at 20 in view and about double at 150.

## Tests and tools

- **Drain, do not sleep.** `TextIndexer.drain()` gives tests an ordered completion point; the same call makes quitting wait for pending text.
- **Do not count frames in real time, and do not retry a flaky test.** Test what the design promises (starts here, only closes in, ends at rest).
- **Animations do not run in a window that is not shown.** Tests of transitions use an on-screen, nearly transparent window.
- **Measure pixels, not frames.** A layout test such as `SearchPanelLayoutTests` renders a control and measures the box around its drawn pixels. Views must be in a window for Auto Layout to resolve.
- **Offscreen renders cannot show glass or backdrop layers.** `TimelineStripPreviewTests` images lack the bars. To see glass, put a scratch window on screen at floating level and capture that region.
- **Walkthrough coordinates are in points**, from the screen's frame, not from a screenshot's pixels.
- **Two "Settings…" items exist** (main menu and status menu); tests query the status item's own menu.
- On macOS 27.3 AppKit logs "It's not legal to call -layoutSubtreeIfNeeded on a view which is already being laid out" once per process, on the main thread, a few milliseconds after the menu bar sends the status item its first `NSStatusItemUpdateVariantAction` (here, when recording starts). Another developer's menu bar app logs the same line at the same point. The app's own views are not the cause: the unit tests and a run that does not record never log it. Before looking for a cause in the app's layout code, read the log lines just before the warning: `/usr/bin/log show --predicate 'process == "<name>"'`.
- FTS5's `bm25()` is computed per row returned, and a query of many common words returns most of the table once per word. Copying those rows into a common table expression and following each to the rows that refer to it costs more than the search itself. Count each word's rows first (that is fast), leave out the words that are nearly everywhere, and start from the rarest.
- A full-text match with `rowid IN (subquery)` runs the match again for each row of the subquery. It is not a way to restrict a match to some rows.
