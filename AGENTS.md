# Instructions for agents

You are working on a macOS app that records the screen and makes it searchable. Read `README.md` first, then `Documentation/Behavior.md` for what the app is required to do, and `Documentation/Architecture.md` for how it is built.

An instruction marked `[owner]` came from the owner, quoted where possible; only the owner changes it. The rest are agents' conventions: change them when there is a better way.

## Approach

- `[owner]` "Keep the code and system design tidy. When something unexpected happens like a bug, try to solve it from the root rather than jumping onto making patches. Think high level from first principles at all time."
- This holds for new features and for existing designs, not only for bugs. Before adding a table, a type or a code path, decide what the design would be if the app were built from the start today, then change what exists to fit it. That something works today is not a reason to keep it. One concept has one shape in storage and in code; do not add a second beside the first.
- `[owner]` Follow "the latest Swift and macOS app development conventions and best practices". Target "the latest minor stable release of macOS".
- No third-party dependencies without a clear reason, recorded in `Documentation/Lessons.md`.
- Before changing how something behaves, look it up in `Documentation/Behavior.md`: what is listed there is a requirement on what the user gets. It is not a requirement on how the code or the storage is shaped.

## Naming

- `[owner]` Refer to the app that inspired this one as "the original Rewind".
- `[owner]` The app is named Computer History, but "do not mention the product name in any file name or symbol name". It appears only in `Configuration/App.xcconfig` and in user-visible strings.
- `[owner]` The bundle identifier is `llc.squircles.computer-history`.
- `[owner]` Follow "the Swift ecosystem's naming conventions for files, folders, and symbol naming".
- One primary type per file, named after it.
- A test file is in the folder of `Tests/` that has the name of the folder of `Sources/` holding what it tests. What several tests share is in `Tests/Support/`.

## Interface

- `[owner]` It "should feel native, and technically should be using as native APIs as possible." Use the system control that already has the behavior (a real `NSScrollView` for anything that scrolls) instead of rebuilding it from raw events.
- `[owner]` AppKit over SwiftUI "unless SwiftUI has evident advantage".
- A small control (a pop-up button, a switch, a text field, a button) may be a SwiftUI control hosted in the AppKit view through `NSHostingView` where that takes less code and gives the system's exact look and behavior. Windows, panes, groups and rows stay AppKit.
- `[owner]` Adopt the design principles of macOS 26 and 27 around Liquid Glass. `Documentation/LiquidGlass.md` holds what Apple's guidance says and how this app applies it.
- `[owner]` "Feel free to use private APIs." Try the public way first. Look private classes and functions up by name, keep a fallback for when they are missing, and record the use in `Documentation/Lessons.md`.
- Where a fallback would be a slower or different method that stands in without anyone seeing it, there is none: the feature fails visibly and the log names the missing function.
- `[owner]` No content cut off by nothing: "Either extend to the top and bottom where there is a visible boundary, or fade out."
- `[owner]` For user-visible text, "check Apple Style Guide or first party bundles for the copywriting — make this a rule to follow". Note the precedent for each new string in `Documentation/Behavior.md`.
- `[owner]` In Settings, what a list, or a group that can grow long, is for stands over it, under its heading: "don't put text below such a long list". A footer is only for a short group whose note is read after its rows.
- `[owner]` A list of things the user chooses is built "the system way": the pane lists only what is chosen, with "+" and "−" under it; "+" opens a sheet with a search field and every candidate, with multiple selection.
- A row of Settings is declared in `SettingsCatalog`, whose panes are each in a file of their own (`SettingsCatalog+General.swift` and so on), and laid out by `SettingsRowView`: the title and its note in one column, the control on the title's line at the trailing edge. What the app reads of a thing (a permission, a model, waiting work) is a `.state`: one status item (a symbol only where something needs attention, or a circle that fills), a value in words, and only the buttons that act on it now; why a state is as it is (a download failed or waits) is in a popover from its status item, never in the note; a row's trailing content is one stack that hugs the row's own trailing edge (a symbol right before the value it qualifies, then progress, then the buttons); no width or column is shared across rows; a note is one or two lines, and a how-to goes into what the button does, not into the note. A text the user gives is drawn as a value until it is clicked (`SettingsValueField`). The plate and the line between rows are the system's grouped form's own fills (`SettingsGroupView.plateFill`, `separatorFill`). No row lays itself out by hand.
- `[owner]` "Once you've seen the captures of the UI you can notice issues in spacing, layout, alignment, animation — basic design issues. fix them. make it aesthetic." How to capture the interface is under "Verifying the interface".

## Text and languages

The app is written in English and is ready for other languages: a translator adds a language by editing the string catalogs alone, with no change to code.

- Every word the app shows or speaks (titles, labels, help tags, menus, alerts, notifications, VoiceOver labels and values) is `String(localized:comment:)`. `LocalizationTests.noLiteralReachesTheInterface` fails on a literal passed to the calls that show text.
- The comment tells the translator where the text is, what it does and what each placeholder holds. One key has one meaning: when the same English means two things ("Window" the menu and "Window" the label), give one of them its own key with `defaultValue:` (`menu.window`).
- A sentence is one string, with its values as placeholders. Never join fragments, never build a sentence from parts that are translated apart, and never pass a word to put into a sentence (an article, a noun, a model's name): write one whole sentence for each case. Quotation marks, facts side by side and two sentences in a row go through `LocalizedText`, whose formats a language can change.
- A count is an integer placeholder (`\(count)`, `%lld`) with plural forms in the catalog; English has `one` and `other`. `LocalizationTests` fails on a count without them.
- Whenever the system has a formatter for a value, the value is written by it, in the user's locale, and never joined by hand: a date with its time, ranges of dates and times (`Date.IntervalFormatStyle`), lengths of time (`Duration.UnitsFormatStyle`), times relative to now (`RelativeDateTimeFormatter`), quantities with units (`Measurement`), byte sizes (`ByteCountFormatStyle`), percentages, lists (`.formatted(.list(type: .and))`), people's names (`PersonNameComponentsFormatter`, `CNContactFormatter`), numbers, and the 12- or 24-hour clock and calendar the user chose. Never a fixed `dateFormat`, never `String(format:)` for text the user reads. Compare, sort and fold text the user typed with the user's locale.
- Standard words the system already has in the same meaning (Cancel, OK, Search, Settings…, the Edit and Window commands, the name of the Space key) come from AppKit's tables through `SystemString`, and names in System Settings from its own bundles through `SystemSettingsNames`. Each has an English entry of the app's own as the fallback, used when the system lacks the app's language. Add a case to `SystemString` with its table and key, never a fixed path.
- Layout leaves room for longer words and for languages written from right to left: no width fitted to the English, leading and trailing rather than left and right, and symbols with a direction (`chevron.backward`) rather than fixed ones. What shows recorded time and its playback keeps left and right in every language, as the system's playback controls do; `Documentation/Behavior.md`, "Direction in a language written from right to left", has the rule.
- Git merges `Localizable.xcstrings` and `InfoPlist.xcstrings` string by string with `Scripts/merge-strings.py`, which `.gitattributes` names, so that two branches that add or change different strings do not conflict. Git runs it only in a clone where it is set up, once (worktrees share the clone's setting): `git config merge.xcstrings.driver "Scripts/merge-strings.py %O %A %B"`.
- `Scripts/strings.sh` builds and writes the sources' strings into `Resources/Localizable.xcstrings`; run it after changing text, then write the plural forms of a new count. `xcodebuild` does not write the catalog (`Documentation/Lessons.md`, "`xcodebuild build` does not write the string catalog"). The words of `Info.plist` (the app's names, why each permission is asked for, the copyright line) are in `Resources/InfoPlist.xcstrings`, by key. The names' English is the Info.plist's own (`extracted_with_value`), because a Debug build has another name; a Debug build leaves the catalog out (`EXCLUDED_SOURCE_FILE_NAMES`), so its name is the same in every language.
- Look at a change in words twice as long and from right to left on the stage: `STAGE_ARGUMENTS="-NSDoubleLocalizedStrings YES"` and `STAGE_ARGUMENTS="-AppleTextDirection YES -NSForceRightToLeftWritingDirection YES"`, with `Scripts/stage-languages.txt`.
- Not translated: the log, identifiers, file and database formats, what the app writes for agents (the MCP tools' descriptions and answers, which models read), the names of Apple products, and test data. The app's name is translated: a sentence holds it as a placeholder (`LocalizedText.appName`), and a translator writes the name itself where the language changes its form in that sentence. The bundle identifier, the library's folder, the process name, the MCP server's name and the cask keep the English name.

The app's languages are those of Xcode's main language list (Xcode 27): `en`, `en-AU`, `en-CA`, `en-IN`, `en-PH`, `en-GB`, `zh-Hans`, `zh-Hant`, `zh-HK`, `ja`, `es`, `es-US`, `es-419`, `fr`, `fr-CA`, `de`, `ru`, `pt-BR`, `pt-PT`, `it`, `ko`, `tr`, `nl`, `ar`, `th`, `sv`, `da`, `vi`, `nb`, `pl`, `fi`, `id`, `he`, `el`, `ro`, `hu`, `cs`, `ca`, `sk`, `uk`, `hr`, `ms`, `hi`, `sl`. Each is in both catalogs, with the same identifier. The translations are machine made and marked `machine_translated`, which Xcode shows as needing review; a string a person has reviewed is `translated`. A new or changed string is translated into every language in the same change, with Apple's words where macOS has the same text in the same meaning; `LocalizationTests.everyTranslationTakesTheArgumentsOfItsEnglish` checks each translation's plural forms and arguments.

For translators: `xcodebuild -exportLocalizations -project App.xcodeproj -localizationPath <folder> -exportLanguage <language>` writes every string with its comment, and `-importLocalizations` takes the result back. The catalogs themselves can also be translated directly. A placeholder's number (`%1$@`, `%2$lld`) says which value it is, so a language may put them in any order. Translate the plural forms your language has; a form for one or two may say its number in words and leave out the count's placeholder. Words taken from the system need no translation where the system has the language.

## Code

- Swift 6 language mode with complete concurrency checking, no deprecated calls, and a build free of warnings.
- Before adding a background type or passing data between actors, read "Concurrency model" in `Documentation/Architecture.md` and follow it.
- Schema changes are new entries appended to `Library.migrations`, each with a name of its own; never edit an existing entry or its name. The library keeps the names of the entries it has had. A test of an entry makes a library at the entry before it with `Library.migrate(_:at:through:device:)` and that entry's name.
- Comments explain why, not what. Doc comments on types and non-obvious members.
- A change that adds a dependency adds its component to `bom.json`, the CycloneDX bill of materials, in the same change, and one that removes a dependency removes its component: a manifest of packages (and its entry in `.github/dependabot.yml`), source files copied from another project (in a folder of their own, with their licence), a model the app runs (its upstream and the revision the files were made from), or a tool that a script downloads (its release and checksums, read from the file by the script). `Documentation/Dependencies.md` says how each kind is recorded and watched. Write only what the CycloneDX specification defines; what it has no field for is a property named `computer-history:…`.
- The files in `Packages/FluidAudioCohere/` and `Packages/KeyboardShortcuts/` are other projects', under their licences. Change them as little as the task needs, do not restyle them, say at the top of a file what was changed in it, and list the change in the folder's `README.md`. They are compiled into the app's module: `Documentation/Lessons.md`, "Copied sources share the app's module".

## Project format

- `[owner]` Use "the latest Xcode project structure, the JSON project file".
- `App.xcodeproj/project.xcproj` is Xcode's JSON project. `Sources/`, `Resources/`, `Tests/`, `UITests/` and the `Sources` folders of `Packages/FluidAudioCohere`, `Packages/KeyboardShortcuts`, `Packages/NowPlayingHelper` and `Packages/VectorScan` are synchronized folders: a file added there joins its target automatically.
- Build settings live in `Configuration/*.xcconfig`, not in the project file.
- `[owner]` Marketing versions are whole numbers from the first proper release: "1, 2, 3, and so on". Pre-releases before it are `0.N`: 0.1, 0.2, and so on. N is a counter, not a decimal, so 0.10 follows 0.9. The version is `MARKETING_VERSION` in `Configuration/App.xcconfig`.
- The build number is `CURRENT_PROJECT_VERSION` in the same file: a whole number that rises by one with every released build and never starts over.

## Build and test

- The commands to build, run and test are in `README.md`.
- Checkouts on one Mac (a clone's worktrees, for one) can share what they compiled. With these lines in `Configuration/Local.xcconfig`, a checkout's first build takes from the shared folders what another checkout already compiled from the same sources, and adds to them what it compiles: the word index's object (`WORD_INDEX_CACHE_DIR`, kept by `Packages/WordIndex/build.sh` under the digest of what decides it), and Xcode's compilation cache for Debug builds, where each checkout's folder is named by one prefix so that the results do not depend on where the checkout is. Name folders outside every checkout.

```
WORD_INDEX_CACHE_DIR = /path/to/a/folder/WordIndex
COMPILATION_CACHE_ENABLE_CACHING[config=Debug] = YES
COMPILATION_CACHE_CAS_PATH = /path/to/a/folder/CompilationCache
COMPILATION_CACHE_LIMIT_SIZE = 4G
SWIFT_ENABLE_PREFIX_MAPPING[config=Debug] = YES
SWIFT_ENABLE_PROJECT_PREFIX_MAPPING[config=Debug] = YES
CLANG_ENABLE_PREFIX_MAPPING[config=Debug] = YES
CLANG_ENABLE_PROJECT_PREFIX_MAPPING[config=Debug] = YES
```

- A test that reads the checkout's files (the sources, the catalogs, the scripts) finds it at `RepositoryFolder.url`, which the scheme gives the test process. `#filePath` does not name the checkout in a build that maps its folder to a prefix (`Documentation/Lessons.md`, "Tests and tools").
- One unit test runs the real embedding model and is skipped unless `TEST_RUNNER_EMBEDDING_MODEL_DIRECTORY` names the folder of an installed one (`Models/<identifier>` in the library's folder).
- The tests of `PictureModelTests` run the real picture models and are skipped unless `TEST_RUNNER_PICTURE_MODEL_DIRECTORY` names the folder of installed ones, in the same place. With it and `TEST_RUNNER_PREVIEW_DIRECTORY`, `SearchPanelLayoutTests` also writes images of the search panel with pictures among its results.
- `PlaybackTests.aLibrarysSoundsPlayedIntoFiles` plays the sounds of a library into WAV files as the app plays them (each from its start to its end, and the first through the engine in manual rendering) and is skipped unless `TEST_RUNNER_PLAYBACK_LIBRARY_DIRECTORY` names a copy of a library's folder and `TEST_RUNNER_PLAYBACK_OUTPUT_DIRECTORY` the folder for the files. No unit test plays sound on the Mac.
- `WaitsUnderLoadTests` measures, while a thread of default priority spins on each core, how long the seal that opening the overlay waits for, a search and quitting take, and is skipped unless `TEST_RUNNER_LOAD_MEASUREMENT_RUNS` says how many times; `TEST_RUNNER_LOAD_MEASUREMENT_OUTPUT` names a file to add the times to, and `TEST_RUNNER_LOAD_MEASUREMENT_THREADS` another number of threads (0 for a load made outside the test).
- `TimelineStripCostTests` measures what the timeline's strip costs the main thread at a jump across a pause and at each step of a zoom, with most of a day of short sessions in view and the bars drawn as on screen (it prints which way they are drawn), and is skipped unless `TEST_RUNNER_STRIP_MEASUREMENT_RUNS` says how many times; `TEST_RUNNER_STRIP_MEASUREMENT_SECONDS` keeps the zoom going that long, for a profiler. Its times mean something only in a Release build: `-configuration Release ENABLE_TESTABILITY=YES`.
- `TEST_RUNNER_LIBRARY_COPY_DIRECTORY` names a copy of a library's folder, which opening migrates. With it, `WindowSpanTests.aRealLibraryMigrates` checks that what was recorded is all still there, `MomentInfoTests.followingARealLibraryIsQuick` times the moment's info over the whole recording, and `PersonSearchTests.aPersonsSearchIsTimedOnARealLibrary` prints how long each step of a search about one person takes, with `TEST_RUNNER_PERSON_HANDLE` a phone number or address in the library.
- `RerankerTests` reads the real tokenizer and runs the real ranking model when `TEST_RUNNER_RERANKER_MODEL_DIRECTORY` names the folder of an installed one.
- `SpeechTests.theModelsTranscribeRecordingsAsTheyAreRecorded` runs the real transcription models over a manifest of recordings, through the app's own path, and is skipped unless `TEST_RUNNER_TRANSCRIPTION_MODEL_DIRECTORY` names the models' folder, `TEST_RUNNER_TRANSCRIPTION_MANIFEST` the manifest and `TEST_RUNNER_TRANSCRIPTION_OUTPUT` the file to write; its comment gives the formats.
- `SoundTests.recordingForAWhile` runs the sound recorder with two simulated devices for `TEST_RUNNER_SOUND_COST_SECONDS` seconds, for measuring what recording costs from outside the process; `TEST_RUNNER_SOUND_COST_MODE` is `sound`, `quiet`, `feed` or `off`.
- The tests of downloading run against an HTTP server inside the test process (`Tests/Support/TestHTTPServer.swift`); they need no network. With `TEST_RUNNER_PREVIEW_DIRECTORY`, `ModelStatusViewTests` writes images of the models' rows in Settings. `ModelReleaseTests` downloads the published models for real and runs only with `TEST_RUNNER_LIVE_SYSTEM=1` and `TEST_RUNNER_MODEL_DOWNLOAD_DIRECTORY` naming a folder to download into, never a library's; with `TEST_RUNNER_MODEL_REFERENCE_DIRECTORY` naming a library's `Models` folder, which it only reads, every downloaded file must be the one installed there.
- Unit tests do not show windows on screen; what needs the screen is a UI test. The test bundle's principal class, `Tests/Support/WindowsStayOffScreen.swift`, refuses every way of ordering a window in, showing a popover, adding a status item or running an alert, and records an issue against the test that asked.
- The unit tests are hosted by the app. `Sources/Application/main.swift` keeps the app inert when it hosts tests, which is why they never touch the real library or start capture.
- A unit test never reaches the Mac it runs on: not the screen, the microphone, the Mac's sound, other apps through the Accessibility API, the permissions, or the network. `AppServices` takes every such part from its caller as a `SystemSources`; the app gives `.real`, and a test gives `.test()` (`Tests/Support/TestSystem.swift`), a Mac with nothing on it, and changes the parts it wants to see used. A type that reads the system takes the way to read it from its caller in the same way, with no default. Do not give such a parameter a default that reads the system.
- A test that must read the Mac itself (the real state sources, the windows on screen, a page loaded by the system's web processes) has the trait `.liveSystem` and runs only with `TEST_RUNNER_LIVE_SYSTEM=1`. A test that needs the system's picture analysis (`SelectableTextPlaceTests`) has `.liveSystemWithTheScreenOpen`, which also needs the screen unlocked and its displays awake, as the service refuses work while the screen is locked. The tests of `AudioDeviceInputTests` that record run only with `TEST_RUNNER_LIVE_MICROPHONE_SECONDS`.
- `README.md` says what a Debug build is. Nothing in the code names either bundle identifier: they are set in `Configuration/App.xcconfig`, and the library folder follows `Bundle.main.bundleIdentifier`.

## Running the app

- Quit the app cleanly so open chunks are sealed, and name the copy you mean by its path: `osascript -e 'tell application "/path/to/Computer History.app" to quit'`. A quit sent to the bundle identifier reaches only the copy launched last (`Documentation/Lessons.md`, "Tests and tools"). The app exits within 15 s of the request.
- Leave the signing team in `Configuration/Local.xcconfig` (`README.md` says why) and the other signing settings as they are.

## Verifying the interface

Look at every interface change on the stage before calling it done. The stage is the Debug build on a display of its own that no one looks at: the app's real windows, drawn by the window server with real glass, and worked by commands instead of the pointer and keyboard. It takes nothing from whoever uses the Mac.

```bash
Scripts/stage.sh Scripts/stage-overview.txt /path/to/pictures /path/to/a/library
```

- One stage runs at a time on the Mac: a run waits for the one before it to end. The script builds Debug, launches it on a copy of the library, runs the scenes file and saves a picture for each `shot` and a movie for each `film`, taken with `screencapture` of the stage's display by the script, so the program that runs it needs the Screen Recording permission; the app itself never asks for an image of a screen or for the Mac's sound, and the run fails if its log shows a request for an image of a screen. Its head lists what a scenes file may hold; the stage's `help` command lists the commands (`display`, `timeline`, `marker`, `settings`, `menu`, `alert`, `recording`, `source`, `capture`, `apps`, `model`, `readiness`, `shortcut`, `windows`, `inactive`, `tree`, `press`, `click`, `hover`, `scroll`, `key`, `type`, `permission`, `ready`, `quit`). `tree` gives the names to press and the points to click. `STAGE_APPEARANCE=Dark` shows the dark appearance. `STAGE_ARGUMENTS` holds more launch arguments: `STAGE_ARGUMENTS="-AppleAccentColor 4"` shows the app as on a Mac whose accent colour is blue, not Multicolor. The stage never records anything real: its recorders have no screen, sound, activity or system announcement to read, its settings are a store of its own, empty at each launch (only the global shortcuts stay in the Debug build's own settings, where the shortcuts package keeps them, so a scene that sets one resets it), the app starts that store with recording and the sources of what is typed, copied or asked by agents off (`Preferences.prepareForStage`), `STAGE_ARGUMENTS` may not set them or the stage's own arguments, and the run fails if the copy of the library gained a frame, a sound or an event. `recording on` turns the Recording switch for a look at its states, `source <name> <on|off>` a source's switch, as the menu and Settings turn it, and `capture <start|save|full>` has capture stand failed. `permission <name> <state>` has the app read a permission as allowed, limited, refused or not decided, to look at what the interface says in each; on the stage the app shows no request of the system's and does not open System Settings.
- `STAGE_VISIBLE_TO_TOOLS=1` builds the app without `LSUIElement`, for tools that list and drive only apps without the key. The build setting `VISIBLE_TO_TOOLS = YES` does it, and only the Debug configuration reads it; a Release build always has the key. On the stage the app is then a regular app with a Dock icon from launch to quit, because the stage sets no activation policy; it is launched in the background and does not take the front. The next run without the option builds the app with the key again, and the script fails if the built app's key is not what the option asks for. Outside the stage such a build launches as a regular app and becomes an accessory once it reads its preferences, unless Show in Dock is on.
- `Scripts/stage-settings.txt` holds the scenes of Settings: every pane, the search, every list empty and with apps, and the sheet that adds apps. Add a scene there for each new state of Settings.
- Write a scenes file that reaches the state you changed, then review the pictures for spacing, alignment, legibility and motion. Look in the light and in the dark appearance.
- Pictures show recorded screens and the Mac's wallpaper and menu bar. Keep them in a scratch folder, never in the repository.
- The app, its display and the run's folder end with the script, however it ends: the script quits the app, then kills it after a few seconds, on exit and on INT and TERM; the app ends by itself when the script's process does (`-launchOwner`, which every Debug launch but a test host's and a debugger's must give: `DebugLaunch`); and a run removes what an earlier run's stage left once that run's script is gone. `Scripts/stage-check.sh` checks it.
- What the stage shows truly: layout, text, symbols, glass over what is behind it, popovers, menus, alerts, the selection in a menu, hover, the look of controls in a key window, and motion.
- What it cannot show: how the app takes real input. The windows have the look of the key window without being key (`inactive` gives them the look of an app that is not in front), the app is not active, and clicks, keys and hover are made inside the app. So focus, the first responder after a real click, what closes when a window stops being key, global shortcuts, the scroll gesture, drags and the pointer's shape are not tested. An alert is shown on the stage's display, without the active app's accent on its default button, and is answered with `press` and its button's title (`press Not Now`); `alert` opens one of the app's alerts by name: the one a click on a notification opens (`pause`), the offer to record a running app's sound, the offer to delete an excluded app's recordings, or the alert at launch about the library. The save panel and the About panel are not shown (each is answered as cancelled), nor a notification, nor the menu bar icon being pressed, nor anything that needs recording on. `Documentation/Lessons.md`, "The stage", has the reasons.
- A change to input handling, or to one of the things the stage cannot show, also needs the UI tests in `UITests/`:

```bash
xcodebuild test -project App.xcodeproj -scheme App -configuration Debug -derivedDataPath build -only-testing:UITests -resultBundlePath /path/to/result.xcresult
xcrun xcresulttool export attachments --path /path/to/result.xcresult --output-path /path/to/shots
```

- What the UI tests do to the Mac is in `README.md` under "Tests". Do not run them while the user is using the Mac (it may be in use remotely): they take over the pointer and keyboard. Ask first. Their screenshots show the whole screen, including the user's other windows.
- Custom-drawn views can also be reviewed through unit tests: set `TEST_RUNNER_PREVIEW_DIRECTORY=/some/folder` and `TimelineStripPreviewTests` writes images of the timeline strip there. An image made off screen has no glass and is not a picture of the app.
- Before writing interface code or a test of it, read "AppKit and glass" and "Tests and tools" in `Documentation/Lessons.md`.

## Documents

- The documents here stay close to the code: `README.md` about the project, this file for agents, `Documentation/Architecture.md` for how the app is built, `Documentation/Behavior.md` for what it is required to do, `Documentation/Lessons.md` for what was learned building it, `Documentation/Dependencies.md` for what the app depends on and how upstream changes are noticed, and `Documentation/LiquidGlass.md` for Apple's design guidance and how the app applies it.
- `[owner]` In Markdown files, "no line breaks in paragraphs etc. … let the text flow naturally." One paragraph or list item is one line.
- `[owner]` "is there is duplicated content in any of the md files, keep one and only one. decide where is the best place to have it."
- `[owner]` It is "not the code repo's README's job to inform about how to use the app."
- Keep `README.md`, `Documentation/Architecture.md` and `Documentation/Behavior.md` true as the code changes. When a requirement or lesson is overturned, replace it instead of adding to it (the history is in git).
- State requirements and findings plainly. Plans, proposals and the reasons a product choice was made are not kept in this repository.
