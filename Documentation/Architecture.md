# Architecture

## Overview

```
ScreenCaptureKit ──▶ ScreenRecorder ──▶ CapturePipeline ──▶ ChunkWriter (HEVC .mov)
                                              │  │
                            ActivityRecorder ─┘  ├──▶ Library (SQLite)
                                                 └──▶ TextIndexer ──▶ Vision ──▶ Library
Timeline / Search UI ──▶ Library (queries) + FrameImageProvider (decodes frames)
Search UI ──▶ SemanticIndex ──▶ TextEmbedder (Core ML) ──▶ Library (vectors)
State sources ──▶ ActivityRecorder ──▶ Library (spans, events)
```

One process. Capture, encoding and recognition run on background actors at utility priority; the interface runs on the main actor.

## Source layout

| Folder | Contents |
| --- | --- |
| `Sources/Application` | Entry point, app delegate, wiring of the parts. |
| `Sources/Capture` | Screen streams, the capture pipeline, encoding, text recognition, the controller that starts and stops capture. |
| `Sources/Activity` | The activity log: the sources that read the state of the Mac (among them every window on screen), the tracker that turns readings into spans, the recorder that writes them, the monitor and recorder of input events (clicks, keys, typed text, the clipboard), the redactor of secrets, the controller that starts and stops it. |
| `Sources/Library` | SQLite wrapper, schema and queries, record types, file locations, frame decoding. |
| `Sources/Timeline` | The full-screen overlay: frame view, timeline strip, controls. |
| `Sources/Search` | The search panel and its results. |
| `Sources/Embedding` | Search by meaning: the embedding model's description and download, its tokenizer, the model runner, the vectors in memory, and the index that ties them to the library. |
| `Sources/Settings` | Preferences storage and the Settings window. |
| `Sources/StatusItem` | The menu bar item and its menu. |
| `Sources/Shortcuts` | Global shortcuts and the scroll gesture. |
| `Sources/Interface` | Shared interface pieces (glass buttons, app icons and colors, light or dark from the backdrop, confirmations, trackpad taps, date formatting). |
| `Configuration` | Build settings (`.xcconfig`) and entitlements. |
| `Resources` | Asset catalog. |

## Concurrency model

- Default isolation is the main actor (`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`), so interface code needs no annotations.
- Background types are explicit: `actor Library`, `actor CapturePipeline`, `actor TextIndexer`, `actor ScreenRecorder`, `actor SemanticIndex`, `actor TextEmbedder`, `actor ActivityRecorder`, and `nonisolated` value types.
- Pixel buffers cross actors as `CVReadOnlyPixelBuffer`, which is `Sendable`.
- Ordered background work goes through a single `AsyncStream` of commands consumed by one task, which rules out interleaving. `CapturePipeline` (samples and seal requests), `TextIndexer` and `ActivityRecorder` work this way, so library rows are always written in a consistent order.

## Capture

- `ScreenRecorder` runs one `SCStream` per display at native resolution in the encoder's pixel format (4:2:0 bi-planar), with a minimum frame interval equal to the capture interval (2 s). ScreenCaptureKit only delivers a frame when the display changed and reports the changed regions with it; a `ChangeFilter` per display passes a frame on once 1000 pixels have changed outside the menu bar since the last kept frame. Nothing is compared pixel by pixel. Excluded apps (and this app itself) are removed by the stream's content filter, so their windows never reach the pipeline.
- For each frame, `CapturePipeline` asks the activity log which window is in front. The log reads the windows at that moment and answers with the span of the front window, which the frame then points to, and with that window's title and frame, which the text indexer uses to tell its text from the rest. A frame taken while no window is on record (an excluded app in front, the log stopped) points to none.
- Every display is recorded. A frame belongs to the display it came from (through its chunk); the front window's span says which display was active. The timeline shows the frame of the display that was active at that time: `Library.frame(at:)` first finds the display of the front-window span that holds at the moment asked for, then takes that display's latest frame at or before the moment. The display is not taken from the frame's own window span, because a display whose picture did not change has no frame at the moment attention moved to it. Where that display has no earlier frame, its next frame is taken, and failing that the latest frame of any display.
- `ChunkWriter` appends the pixel buffer to the display's open chunk. Each frame is stored as one video frame at a nominal 30 fps, so a frame is addressed by chunk and index. A chunk is sealed after 150 frames, after 5 minutes, when the display's size changes, when capture pauses, and before the timeline opens (a chunk still being written cannot be read reliably).
- Chunks are fragmented QuickTime movies: the header is written with the first frame and a fragment every 5 frames, so a crash loses at most the last fragment, about 10 seconds. At launch `ChunkRecovery` seals chunks left open and trims frame rows to what reached disk.
- **Invariant:** a frame is viewable when its chunk is sealed. Sealing trims frame rows to the file's frame count. Readers only see frames of sealed chunks.
- `TextIndexer` recognizes text with Vision off the capture path, one frame at a time. If frames arrive faster than recognition, the oldest waiting frame is passed over. Each frame carries a text state: not read, read, or unreadable (recognition failed or took more than 10 s). A frame that was passed over stays not read, and is read later from its sealed chunk: `CaptureController` asks for 60 such frames every 600 s. Consecutive frames with identical text share one content row.

## Activity log

Beside the pictures, the app records the state of the Mac over time.

- **Records.** A span is a state that held from one time to another: its kind, the device, start, end (empty while it holds), the uncertainty of its times in seconds, the system's identifier of the thing where there is one, the value as it was then (JSON), and the source that reported it. An event is the same for something with no duration. A state is always a span, never a pair of events.
- **Sources.** A `StateSource` names the kinds it reports and has one method, `read()`, which returns everything that holds now. It keeps no history and does not need to see every change. Built: `WindowStateSource` (every window on screen, see below), `InputIdleSource` (no input for 60 s or more), `SessionStateSource` (screen locked, displays asleep, Mac asleep), `AudioStateSource` (the apps using the microphone, the apps playing sound on local devices, the default devices), `CameraStateSource`, `SystemStateSource` (the Mac, power, displays, keyboard input source), `SelectionStateSource` (the text selected in the element with keyboard focus, cut at 20,000 characters, with secrets replaced; not in a password field or while secure input is on), `PermissionStateSource`. Only the selection, the page address and the document of the front window need the Accessibility permission; without it they are left out.
- **Recorder.** `ActivityRecorder` reads all sources every 5 s. `SpanTracker` compares the reading with the last one: a reading that is new begins a span, one that is gone ends its span, one that is unchanged writes nothing. A renamed thing is a new reading, so the old name stays on the old span; the identifier ties the two together. `ActivityController` listens for the system's notifications (sleep, wake, lock, unlock, displays, input source) and asks for a reading at once, naming the kinds concerned; their spans then get an uncertainty of 0 instead of 5 s. A missed notification costs accuracy only.
- **Not available.** A stretch in which the log was not kept is itself a span, of kind `unavailable`, with the reason. The recorder writes a checkpoint every 60 s. At launch, spans left open by a run that did not end properly are closed at the checkpoint, and the time from there to the launch is marked `notRunning`. While the user pauses recording, open spans are closed and the pause is marked `paused`.
- **Permissions.** `PermissionStateSource` reports a missing Accessibility or Screen Recording permission as a span of kind `unavailable` that names what is missing. A missing Accessibility permission is not a pause on the timeline: the screen was still recorded.
- **Input events.** `InputEventMonitor` (main actor) listens with a global event monitor for mouse buttons and key presses and looks at the pasteboard's change count once a second; `InputEventRecorder` (an actor) turns what it hears into events: `click` (place, button, count, and the role and title of the element under it), `drag` (a press released more than 8 points away), `keyPress` (a key with Command or Control held, and Return, Tab and Escape), `typedText` and `clipboardChanged`. Typed characters are gathered into one event per burst; a burst ends after 3 s without a key, at a click, a shortcut, Return, Tab, Escape, an arrow key, or a change of app. Delete removes the last gathered character, and deletes beyond the burst are counted. Nothing is gathered while secure input is on or the focused element is a password field. Pasteboard contents marked concealed or transient by their owner are skipped, and text is cut at 20,000 characters. `SecretRedactor` replaces what looks like a secret (tokens with known prefixes, private key blocks, long mixed strings, card numbers that pass the Luhn check) before typed text or clipboard text is stored. Typed text and the clipboard each have a preference, on by default. All of it needs the Accessibility permission only.
- **Excluded apps** are dropped from readings before they are compared, and their launches and quits are not written. Input events made while an excluded app is in front are not written.
- **Windows.** `WindowStateSource` lists the ordinary windows on screen, front to back: for each, the app, the title, the display and the frame, and whether it is the front window (the first window of the frontmost app). The front window also carries the file it shows, where the app names one (`AXDocument`), and in a browser the page address, both read through the Accessibility API. Each window is a span of kind `window`, identified by the system's window number; a change of title, place or front state ends it and begins another. This app's own windows are left out, and while it is frontmost the window that was in front before stays the front window, because that is what the screen recording shows. Which window was in front is therefore not a record of its own: it is the window span whose value says `isFront`. Windows are read every 5 s, at each captured frame, and when an app is activated.
- **Devices.** Each row names its device. A device is known by its hardware identifier, not by its name.

## Library

`~/Library/Application Support/llc.squircles.computer-history/`

- `Library.sqlite` (WAL): tables `chunk` (with its display, its size in pixels and the display's pixels per point), `frame` (each points to its chunk, to the span of the window that was in front, and to its text, and says whether its text was read), `content` (text, with the source it came from), `star` (one row per starred moment: its time; the frame it shows is looked up from the time), `device`, `span` and `event` (the activity log), `application` (the icon and timeline color of each recorded app as last seen installed, which `AppCatalog` falls back to once the app is gone), and the FTS5 index `contentSearch` (external content, Porter stemming) over three columns: text of the frontmost window, other text, and the window title, ranked `bm25(1.0, 0.3, 3.0)`. The schema lives in `Library.migrations`; `PRAGMA user_version` counts applied migrations.
- `Chunks/YYYY-MM/DD/<chunk id>.mov`
- `Models/<model identifier>/`: the embedding model once downloaded, as a compiled Core ML model and its `tokenizer.json`. Not part of the app.

Text is stored once per distinct screen content: the lines of the frontmost window and the other lines, each joined by newlines, plus a blob of packed line boxes (four `UInt16` per line, front-window lines first). The full-text index references that table rather than keeping its own copy.

The capture pipeline is the only writer of chunks and frames, and the activity recorder the only writer of spans and events (text is written by the text indexer; stars and the looks of apps from the interface). The pipeline allocates the identifiers of its rows itself, seeded from the library at launch, so it never waits on the database to learn one.

Deleting old recordings deletes the chunks whose frames are all older than the cutoff, then the events and the ended spans older than it (a window's span stays while a remaining frame points to it), the stars left without a frame at or before them, and the text and app looks nothing refers to any more. The disk space shown in Settings is the size of every file in the library's folder.

The database is not encrypted; the disk's FileVault encryption is relied on.

## Search

- **By words.** `Library.search` asks the full-text index for contents holding every word of the query (the last as a prefix), best rank first, and returns the latest frame of each. Results that would look the same as one of the last 20 accepted are dropped.
- **By meaning.** Table `embedding` holds vectors: for each content, its text cut into passages of about 800 characters at line ends, each under a line naming the app and window, each passage embedded by the model into 768 numbers stored as signed bytes. Table `property` records which model made them; vectors of another model are deleted. `SemanticIndex` makes the vectors for contents that have none, newest first, every ten minutes and when search gets the keyboard. For a query it embeds the text, loads into `VectorIndex` whatever vectors were stored since it last looked, and compares the query with all of them (Accelerate, exact). A content counts as related when its closest passage clears a minimum similarity and is near the query's best.
- **Merged.** `SearchPanelView` asks `SemanticIndex` for the related contents and passes them to `Library.search`, which merges them with the word matches by reciprocal rank fusion. In that case contents holding only some of the words also take part, behind those holding all, because a query written as a description rarely has all its words on one screen. Lines are marked as matches only in results that hold every word.
- **The model.** `EmbeddingModel` names the files and where they come from. `EmbeddingModelStore` (main actor) knows whether the model is installed and runs `EmbeddingModelDownloader`, which fetches the files, checks sizes and SHA-256, and compiles the package with Core ML. `TextEmbedder` loads the compiled model and `TextTokenizer` on first use and releases them after a minute without any. Without the model, nothing is indexed, search is by words alone, and the panel shows a "Search Model" button that says so.

## Interface

The interface follows `LiquidGlass.md`. In the overlay, the recorded frame is the content layer and every control floats above it on system glass. The timeline is the exception: it lies on a soft edge (`TimelineEdgeEffectView`, a progressive blur made of a private backdrop layer and filter). `BackdropTone` measures the frame behind each control and behind the edge, and their appearance is set light or dark to match.

- `TimelineWindowController` owns the overlay panel. Before showing it, it asks the capture controller to seal open chunks. It remembers when the overlay closed: reopened within 30 s, the overlay resumes where it was left; later it starts over at the present. Opened by the scroll gesture it always starts at the present, which the gesture scrolls back from.
- The timeline is `TimelineStripView`: a standard `NSScrollView` whose middle is the playhead (not drawn itself: the track makes the nearest tick of its scale tall). The scroll position is the playhead offset, so scrolling, momentum and bounce are the system's. The scroll view's document is an empty view as long as the timeline; `TimelineTrackView` lies over the scroll view, as large as the visible area, and draws the bars, icons and tick scale (with starred moments as yellow ticks) found at the scroll position. Two weeks at 32 points per second is 39 million points, which no view can hold as a drawing, so the timeline is never drawn whole.
- `TimelineLayout` maps between dates and positions. The timeline is uniform: a position is the time since the first loaded recording, and pauses in recording keep their length. Bars come from the front-window spans: consecutive ones of the same app form one bar, which runs through a stretch shorter than 240 s in which nothing was in front. The layout lists the pauses as `gaps`: stretches of 240 s or more in which nothing was in front, or in which the Mac or its displays were asleep, recording was paused, or the app was not running (read from the log's spans). Gaps are cut out of the bars, so a window that stayed in front through a night's sleep shows as two bars with a gap between. A still screen is not a gap: the bar continues, and the frame shown is the last one taken. A scroll moves through a gap like through anything else. When a swipe's momentum begins, the scroll view asks `TimelineStripView`, its delegate, where the momentum should end, and an end inside a gap is moved to the gap's nearer edge, or, for a scroll that began in the gap, to the edge it heads for; the document view opts out of responsive scrolling so that this happens on the main thread. A scroll that stops in a gap is taken to an edge afterwards by the same rule. Jumps made by a click, the Now button or a gap button move the scroll position at once while the track's drawing glides there (`displayShift`, brought to zero over 0.3 s by a display link); the frame and time shown are the destination's from the first moment. A drag is not moved. A gap has a `TimelineGapButton` at each edge that goes across it. While the playhead is in a gap, `PauseView` covers the frame with a blurred blend of the frames on either side that follows the playhead's position.
- Scroll and pinch events anywhere on the overlay are taken at the panel's `sendEvent` (the Live Text layer over a frame would swallow them) and handed to the view controller, which scrubs or zooms the timeline. A mostly vertical scroll has its axes swapped. A pinch zooms around the moment under the pointer.
- The overlay is a non-activating panel, so it takes the keyboard without help. The app also makes itself the frontmost app while the overlay is up, because the system sends pinch events only there, and activates the previous app again on closing. Key presses that no view used reach the panel's `keyDown`, which hands them to the view controller (Escape, the arrow keys), so the overlay's keys do not depend on the keyboard focus.
- `FrameImageProvider` decodes frames with `AVAssetImageGenerator`.
- Settings are stored in `UserDefaults` through `Preferences`, which posts one notification when anything changes. The capture controller reconciles capture with the preferences on every change.
