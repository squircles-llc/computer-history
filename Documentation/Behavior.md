# Behavior

What the app is required to do, where the code alone would not tell a requirement from an accident. Look here before changing how something behaves. How it is built is in [Architecture.md](Architecture.md).

## Timeline

- The timeline is uniform in time. Pauses in recording keep their real length.
- A pause is a stretch of at least 240 s in which the screen was not recorded: the Mac or its displays were asleep, recording was paused, the app was not running, capture failed, or no window was on record. A screen that did not change is not a pause: the bar continues and the last frame taken is shown. A stretch shorter than 240 s is not drawn as a pause.
- Scrolling moves through a pause like through anything else, at its real length: nothing on the timeline changes how far a scroll moves it or how its momentum feels. A swipe does not come to rest in a pause: when its momentum begins, an end that would fall inside a pause is moved to the nearer edge of that pause, and the scroll view shapes the momentum to arrive there. A swipe that begins in a pause ends at the edge it heads for, whatever its strength: from one edge it crosses to the other, as a flick in a paging scroll view goes to the next page, and one that begins partway across (fingers put down during the momentum of the last swipe) goes the way it is swiped, even when the other edge is nearer. A scroll that stops in a pause without momentum glides to an edge by the same rule. A pinch or Option-scroll that leaves the playhead in a pause is followed by a glide to the nearer edge. Dragging can rest in a pause.
- While the playhead is in a pause no frame is shown. In its place are the frames from either side of the pause, blurred beyond recognition and dimmed, with "No Recording" and the pause's length in the middle. The picture changes with the playhead's position: the frame before fades into the frame after, each drifts in size by 12%, and the dimming is deepest in the middle of the pause. A longer pause is dimmed more (from 4 minutes to a day, on a logarithmic scale). Within 80 points of an edge the picture fades into the frame recorded at that edge. The controls turn dark over it, and the text button is off.
- A frame that cannot be decoded is shown like a pause: the frames before and after it, blurred and dimmed, with "Unable to Load Recording" in the middle. The previous picture is never left standing in its place.
- When the timeline cannot be loaded from the library, it says "Unable to Load Timeline" and "The library can’t be read." instead of showing an empty timeline.
- A skip button stands on the timeline at each edge of a pause: the one that goes back across it at its end, the one that goes forward at its start. They have no keyboard version.
- The timeline scrolls like a native scroll view and moves exactly the distance one moves. Holding Shift does not speed it up.
- A drag moves the timeline by exactly the pointer's travel, measured in window coordinates from where the press began. A press released within 3 points is a click.
- A click glides to the clicked moment over 0.3 s; a click in a pause goes to the nearest recording. The Now button and the skip buttons glide the same way (`TimelineStripView.skip(to:)`).
- ← and → move the timeline a fixed distance on screen (24 points), not an amount of time, and without the glide. They work with the search panel open; with text in the search field they move the insertion point. A step that would land in a pause lands at its far side.
- A pinch zooms around the moment under the pointer, which stays where it is. Option-scroll, ⌘+, ⌘− and the slider zoom around the moment shown.
- A tick always stands for the same moment whatever the zoom. `TimelineScale` places ticks at fixed clock times on nested intervals (1 s, 2 s, 10 s, 30 s, 1 min, 2 min, 10 min, 30 min, 1 h, 2 h, 6 h, 12 h, 1 day); zoom only decides which levels show, and new levels fade in. Ticks are 1.5 points wide and reach the bottom boundary with no gap.
- There is no playhead. The tick of the scale nearest the middle is drawn tall (2.5 points wide, behind the bars) and marks the moment shown. The moment shown is continuous: the scroll position does not snap to ticks.
- Recording between two pauses is drawn from tick to tick: from the tick nearest the moment it began to the tick nearest the moment it stopped, at the zoom in use. Those are the ticks that stand tall when the timeline rests at either edge of a pause, so the tall tick stands at the end of the bars. The bar at such an edge is stretched or cut to the tick; bars wholly beyond the tick are not drawn; recording that begins and ends on one tick keeps its first bar at the smallest size. Edges between two bars are otherwise exact.
- Ticks leave a trail. A tick's settling starts when the middle leaves its reach (half a step either side), from the mark's full height, width and opacity, over 0.4 s. Scrolling leaves it at any speed; going to a moment without a glide leaves none. Off under Reduce Motion.
- A star is a time, not a frame: a row of the `star` table. The tick that stands for a starred moment is one of the regular ticks, colored yellow, chosen by the same rule that picks the tall mark (`TimelineScale.mark(for:)`), so a yellow mark and a filled star button always agree.
- Each session's bar is an `NSGlassEffectView` in the clear style, tinted with the app's color, all in one container with spacing 0. Bars have no hover highlight.
- Bar colors share one lightness: the hue and chroma of the app's icon at OKLCH lightness 0.7 (`OKLCHColor`). The color is taken from the icon's default look, light and in full color, so an app keeps its color whatever icon style (default, dark, clear, tinted) and appearance the user chooses; the icons shown follow the user's choice.
- The timeline sits on a soft edge 32 points tall that covers only the ticks, not on a glass platter. It turns light or dark with what is behind it.

## Overlay and controls

- Glass controls, the search panel and the time picker turn light or dark with the picture behind them. `BackdropTone` averages the brightness of the part of the frame a control covers (light above 0.62, dark below 0.42, side kept in between). Each control decides for itself; a popover takes the side of what it opens from. At "Now" the newest recorded frame stands for the desktop.
- The overlay cannot be moved or resized.
- Escape always closes the overlay, also from the search field, and never beeps.
- Opened by the scroll gesture, the overlay starts at the present. Opened any other way within 30 s of closing, it resumes where it was left.
- The zoom control is the leftmost of its group. Clicked, it expands leftward into a glass platter with the slider on the left and the icon on the right; the icon stays in the same place in both states.
- The overlay has its own "Highlight Text" toggle for selectable text. The text of the picture shown is read for selecting once the picture has settled, once for each picture, and only while the overlay is open; only the reading of text is asked for.
- The date and time picker is this app's own: a month calendar beside an hour list, with only days and hours that have recordings enabled.
- The Search button and the search panel morph into each other. The panel's collapse button does not close the overlay.
- The Search button shows ⌘F after its title.
- The "…" menu has "Close Timeline".
- The Info button (ⓘ), ⌘I and "Get Info" in the "…" menu open a popover with everything recorded about the moment shown, in levels. First, what the moment is: the icon of the app in front, the window's title, the site (with its icon, or a globe while none is held) or the document or the app, and the date and time, with a star when the moment is starred. Under the header, at most one line says what was happening: recording paused or the app not running, with since when; the screen locked, the displays or the Mac asleep; else what was said or done nearest the moment (what was said first when both are as near), with how far from the moment ("At this moment", "2 seconds before"). Then one row for each group that holds something, closed, with its title and a summary of what is in it at the trailing edge: "What Was Said" (quotes from 30 s before to 30 s after, each with whether the microphone heard it or the Mac played it; or whether the sound recorded then is not written down yet or could not be), "What Was Done" (a timeline of clicks, typed text, shortcuts, copies and apps opened and quit in the same reach, with "This Moment" marked where the moment falls; shortcuts one after another, and clicks one after another, are one row that counts them, "Pressed ⌘W 9 times and ⌘⇥ 2 times", with the first one's time; the row itself opens to them one by one, in the same columns under it, on a click (a second click closes them), with the system's highlight for a row under the pointer and no mark of its own; it is in the key view loop and opens with Space, and VoiceOver reads it as a disclosure triangle, open or closed, with its text and how many actions it holds ("11 actions"); This Moment splits such a run; a click on something with no name says the app it landed in, with its window's title under it, never the kind of element; the group's summary counts actions, not rows), "Text" (from the app, in the picture and selected, each readable in full), "Other Windows" (with their apps' icons), "State of the Mac" (the microphone or camera in use and by which app, sound playing, no input, Low Power Mode), "Not Recorded" (each source that was not recorded then, why, in the system's words where there are some, and since when; its summary lists the sources, "Input and window text, sound"; not shown when the first line already says that nothing was recorded) and "Details" (the picture and the display, the app and its identifier, the window and since when, the address, the document, the sound and the microphone recorded, power, input source, sound devices, the computer, and any state the app has no words for). A group with nothing in it is not shown, nor one whose only item is the one the first line shows; a group the first line is taken from counts only the rest ("1 more quote within 30 seconds"). A click on a row opens the group under it; a group whose summary says all there is has no disclosure triangle. Every row of a list has the same columns: the time where the list has times, a symbol at the text's size or an app's icon centred in its column ("This Moment" is marked as Calendar's day view marks the current time: its time at the leading edge, drawn as the other rows' times, a dot in the symbol column with a line running on from it across the list, drawn as one shape, and "This Moment" at the line's end at the trailing edge, in the secondary and tertiary colours of text; nothing in the info that is not a control is in the accent or link colour), then the text; time, symbol and text stand on the text's first baseline. The first line's symbol and the groups' disclosure triangles share one column, and the groups' titles and contents start where the first line's text does. The groups the user leaves open are open again for the next moment. What is not known is said to be unknown ("Unknown Window", "None recorded", "Not read yet"); a time found by asking rather than announced says "about". Off at "Now". It is the same record of a moment that any other reader of the library gets (`Library.moment(at:)`). While it is open it follows the moment the timeline shows, as Finder's and Preview's inspectors follow the selection: the popover stays at its place and changes its height, the groups stay as the user left them, and a text shown in full is the same text of the new moment, or the info again when the new moment has no such text. The library is read away from the main thread; while it is read, only the latest moment the timeline was moved to waits to be read next.
- The menu bar menu has no version item.
- Starring, unstarring and copying are confirmed on screen by `ToastPresenter`, also with the overlay closed. Starring at "Now" seals the open chunks first, so the star shows up in Starred at once.
- This app is never recorded. While it is frontmost the probe reports the previous app.

## Search

- Dragging the panel shows dashed guide lines, snaps to them and taps the trackpad. The lines fade in and out.
- The Apps filter is a popover with a checklist that shows icons and stays open while apps are ticked. The list has the same space above its first row as below its last.
- Icons and timeline colors of recorded apps are saved in the library (table `application`). An installed app's live icon is used and the saved one updated when it differs; otherwise the saved one is used.
- The panel stays visually stable while it resizes: glass and content step together.
- Results are ranked by relevance, and a result that would look the same as one of the 20 before it is dropped. Look-alike removal is not applied to the Starred filter.
- The last word of a query matches as a prefix, so results appear while typing.
- Search finds text that a window held but did not show, such as the part of a page that was not scrolled to, in the same way as text on screen: by words, by meaning and among starred moments. Such a result shows the last moment the window held the text; lines are marked where the frame shows the words.
- Search finds a window by its title, by the address of the page in it and by the file it shows. The result is the last moment that window was in front.
- Results end at the panel's edges, under a hairline at the top.
- While the search model is missing, search works by words alone and the panel says so with a "Search Model" button.
- Settings, Search, has a row for the search model and a row for the picture model. Each says what the model adds and whether it is on this Mac. A model that a source publishes can be downloaded there, the download cancelled and continued later from where it stopped, and the model deleted. A model that no source publishes is said to be not available to download, with no button; when such a model is installed it is not offered for deletion, since it could not be brought back.
- Settings, Search, "Status:" says whether everything recorded can be searched, in the user's terms rather than the app's indexes. When it can: "Everything recorded can be searched." Otherwise "Preparing recordings for search…", one bar for all the preparing, a line for each thing still being prepared ("Reading the text in 1,476 pictures of the screen", "Transcribing 2 audio recordings", "Updating the search index", "Preparing 812 pieces of text so search can find similar wording", "Looking at 3,000 pictures of the screen to find what they show"), and about how long it takes ("About 12 minutes remaining"). The time comes from how fast the preparing went while the pane was shown: "Estimating time remaining…" for the first 10 s, and nothing when a stage did not move. A line under it names what search leaves out until a model is installed ("Search doesn't include what was said, similar wording, or what pictures show until their models are installed."). It is read again every 2 s while the pane is shown. Text recorded since the last pass by meaning counts as still being prepared; the search index counts as up to date except while it is being made again, because every search brings it up to date first.
- A download that ends without the model says why in the same row, above the offer to download, until the next download starts. While a download waits for the network or before another try, the row says "Waiting…".

## Shortcuts

- ⌃⌥Space opens the timeline, ⌃⌥S stars, and ⌃⌥-scroll opens the timeline by scrolling.
- Inside the overlay: ⇧⌘C copies, ⌘F searches, ⌘I shows the moment's info, ⌘+ and ⌘− zoom. They are offered through the panel's `performKeyEquivalent`, so they work while the search field has focus.

## Capture

- The lock screen and the login window are recorded. While every display sleeps nothing is taken, and the timeline shows a pause; capture starts again when they wake.
- Recording does not silence notifications.
- While recording, the menu bar's screen-capture indicator is on steadily; it does not blink with each image.
- Frames show no pointer.
- An idle screen stores nothing: no frames, no encoding, no text recognition. It costs one image of each display every capture interval and one comparison with the last kept frame.
- Every state the screen settles in is kept, however small the change: one typed character in a small font, a ticked box, a changed digit. Outside the menu bar, a change of at least 250 square points (about a word) is kept at once; a smaller one is kept once it has been there in three images in a row (4 s). What keeps changing in place without settling (an insertion point that blinks, a spinner) is not kept on its own.
- Excluded apps and this app's own windows are in no frame.
- No temporary image files. A kept frame is converted once, to the encoder's format, and goes to the encoder without further copies.
- Text is stored once per distinct screen content.
- A frame whose text could not be read when it was taken is read later. No frame is left without text because the Mac was busy.
- With more than one display, every display is recorded. At each moment the timeline shows the display that held the front window at that moment. Text of every display can be found by search.
- A frame is shown at the size it had on its display, in points. One recorded on a smaller display is not enlarged; one recorded on a larger display is made smaller in proportion until it fits. It is never stretched. For recordings that do not say how many pixels their display had per point, one pixel of the frame is one pixel of the screen.

## Sound

- One switch, Audio Capture, off until the user turns it on. While it is on and capture is not paused, what the Mac plays and what its microphones hear are recorded. While it is off, nothing about sound runs. Sound is recorded only while the screen is: while Screen Capture is off, Audio Capture is dimmed in the menu bar menu, with "Turn on Screen Capture to use Audio Capture." under it, and it keeps its tick, which applies again when Screen Capture is turned on.
- The microphones recorded are those other apps are using; when no app uses one, the Mac's input; with neither, none, and the menu says "No Microphone". Two apps on two microphones: both are recorded. While an excluded app uses a microphone, no microphone is recorded, whatever other apps use, since every microphone in the room hears its call.
- Recording sound does not silence notifications, does not change what other apps hear, and does not turn on voice processing.
- Excluded apps are not in the Mac's sound.
- Silence is not stored, nor a steady background such as a fan or a hum. A recording begins when either track rises above its background and ends after 30 seconds without; a pause in speech does not cut it.
- A missing permission leaves the other track recorded, and the menu offers to allow it.
- What was said is written down in the background, not while recording, and is found by search like any other text. It shows at the moment it was said. Text that repeats itself in a loop is left out.
- Without the transcription model, sound is recorded and waits to be written down.
- Deleting recordings deletes the sound of the same time and what was said in it.

## Activity log

- A state of the Mac is recorded as a stretch of time with a start and an end, not as two separate marks.
- A value is stored as it was at the time. If the thing is later renamed or removed, the record does not change. Where the system gives an identifier, it is stored beside the name.
- Only what the system reports is stored. "No input for a while" is recorded as that, never as "away".
- A time that is not exact carries its uncertainty.
- While recording is paused, nothing is added to the log, and the pause is itself recorded. The same holds for the time the app was not running.
- Excluded apps do not appear in the log.
- Deleting recordings deletes the log for the same time, and the stars that marked it.
- Every window on screen is recorded, not only the one in front: its app, title, display and frame.
- No source needs another source. A source that cannot work leaves the others working.
- A permission that is missing is recorded as a stretch in which its source was not available.

## Menu bar

- The menu bar icon is one symbol. While the screen is recorded it is plain, and also while every display sleeps, as recording goes on when they wake. While it is not, because recording is paused, a permission is missing or recording failed, the symbol is crossed out. A round badge with "!" at its top right shows that something needs the user: a missing permission, or recording that cannot go on. While sound is recorded, a waveform badge is at its bottom right, the middle of its bars on the symbol's right edge; it is larger than the system's own waveform badge so that its bars stand apart at the menu bar's size, and its cut-out is as wide as the system's waveform badge's at the same weight. When sound is recorded and something needs the user, both badges show, the "!" above the waveform's tallest bars and clear of them. The badges and the slash are cut free of the symbol, as in the system's badged and crossed-out symbols. Every state's symbol has the same bounds, and the menu bar item is as wide as the symbol, so the base neither moves nor is cut when a badge or the slash comes or goes. The room on the left of the base is set by optical centring: blurred, the plain symbol and the symbol with the waveform each make a blob, and the middle of their two blobs' centres is the middle of the item. The icon is a template image, so the menu bar colours it. Its VoiceOver description says the same, as "Recording", "Recording screen and sound" or "Not recording", with ", needs attention" when there is the badge. Its help tag says what needs the user.
- Quitting with ⌘Q or a Quit command while recording asks "Quit Computer History?", with "Recording stops until you open it again." under it. "Keep Recording" is the default: it closes the timeline and leaves the app recording. "Quit" quits, and "Cancel" (or Escape) leaves everything as it was. There is no option to stop asking. Nothing is asked while recording is paused or stopped, nor when another program asks the app to quit: the system to log out, restart or shut down, the Dock, or a script.
- When recording has been paused for an hour, a notification says so, once, with a "Resume Recording" button that resumes it. It is set when recording is paused, so it comes also when the app is not running then, and it is taken back when recording is resumed. A pause that goes on across a launch keeps its first reminder. Settings, General, "Remind me after recording has been paused for an hour", on at first, turns it off. The app asks to send notifications at the first pause, not at launch.

## Permissions

- Four permissions are asked for: Screen Recording, for the frames and the titles of windows; Accessibility, for typed text, clicks, the text of windows, what is selected and the address of web pages; and, while Audio Capture is on, Microphone and System Audio Recording. The app works with any of them missing and records what the others allow.
- Every name of System Settings the app shows is read at run time from System Settings' own bundles, in the user's language, so that it follows a rename; none is copied into the app. The names are read once at launch, off the main thread. On macOS 27.3 in English they are:

  | What | Bundle | Table | Key | Name |
  | --- | --- | --- | --- | --- |
  | The app | `/System/Applications/System Settings.app` | Info.plist | `CFBundleDisplayName` | System Settings |
  | The pane | `/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex` | `InfoPlist` | `CFBundleDisplayName` | Privacy & Security |
  | Screen Recording | the same | `Localizable` | `SCREEN_CAPTURE_HEADER` | Screen & System Audio Recording |
  | Accessibility | the same | `Localizable` | `ACCESSIBILITY` | System & App Protection Override |
  | Microphone | the same | `Localizable` | `MICROPHONE` | Microphone |
  | System Audio Recording | the same | `Localizable` | `AUDIO_CAPTURE_HEADER` | System Audio Recording Only |

- A name the system no longer has is logged as a fault that names the bundle, table and key. The app does not guess it: in place of a list's name it says the pane's ("Open Privacy & Security…"), and in place of the pane's, System Settings'. System Settings' own name falls back to its file name.
- Giving or taking away a permission takes effect within 2 s, and at once when the app becomes active, without a relaunch: recording of the screen or of sound starts or stops, the log begins or ends its stretch of "not available", and key events are listened to again.
- The menu bar menu is made again whenever something it shows changes (a permission, the state of recording or of sound, a setting), never as it opens, so that it opens at once.
- While a permission is missing, the menu bar menu begins with "Allow" and the list's name for each one ("Allow System & App Protection Override…"), with what is not being recorded under it, and the menu bar icon's help tag says the same. The permissions for sound count as missing only while Audio Capture is on and recording is not paused. Choosing it shows the system's request where there is one, and opens the list in System Settings otherwise.
- Settings, Permissions, has one row per permission: the list's name, whether it is allowed, what it is for, and a button: "Allow…" while missing, "Open" and System Settings' name once allowed, to take it away. A note under the rows says where each permission is given: System Settings' name and the pane's.
- The text of the window in front is recorded from what the app tells assistive software, where the app tells it. It is stored once however long it stays the same, and a small change stores only what changed.
- The text that is selected is recorded for as long as it stays selected.
- Clicks, drags, shortcuts, typed text and what is copied are recorded with their time. A click keeps what it landed on, and the app (by identifier beside its name) and the window title it is in. Typed text is stored as bursts of what was typed, not key by key. A shortcut is stored by its key and modifier keys by identifier, beside how the system's menus write it: modifier symbols first, then a symbol for a key that has one (← → ↑ ↓ ⌫ ⌦ ⇥ ↩ ⎋ ⇞ ⇟ ↖ ↘), F1 to F20, or the key's character in the keyboard layout. A copy of files is stored with each file's path and name, and shown by the files' names; other content that is not text is shown by its kind in the system's words ("Copied a PNG image"), never by a type identifier. What is done in this app's own windows and on its menu bar item is not recorded.
- Passwords are not recorded: nothing typed into a password field or while secure input is on, and nothing a password manager marks as concealed on the pasteboard. What looks like a secret in typed or copied text is replaced by "[redacted]" before it is stored.
- Typed text and the clipboard can each be turned off.
- Which microphones were recorded is recorded, and so is each stretch in which sound was not: Audio Capture off, no microphone, a permission missing, the microphones left out for an excluded app (which is not named). A stretch without sound is not a pause on the timeline.

## Accuracy

- A search that failed says so; it does not show "No results".
- While the index of words is being made, as after an update that changes its design or after the index was lost, a search is answered from the text indexed so far. A line along the bottom of the search panel says that some results may not be available, with a bar that shows how far the index has come. When the index is complete the line goes and the query runs again.
- Starring, unstarring and copying are confirmed only once they have happened. One that failed gives the system's alert sound instead.
- At "Now" there is no frame to copy, and ⇧⌘C copies nothing.
- A starred result shows the star's time.
- When the picture models are installed, a search by words also finds pictures that show what the words describe. A picture that the model takes to match stands among the other results. A picture that it is less sure of is still shown, after all other results, at most 20 of them.
- The menu bar icon shows a warning both when the Screen Recording permission is missing and when recording cannot start or frames cannot be stored. The menu offers to allow the permission only for the first.
- "Current Disk Space Used" is the size of everything in the library's folder, and is read again after old recordings are deleted.

## About

- The About panel is the system's. Its credits are the notices of the open-source software in the app: each licence with the packages under it and its text, and the `NOTICE` files that packages ask to be passed on. They are made from the packages the build links, and a build with a package whose licence is not accepted fails.

## Copywriting precedents

The precedent found for each user-visible string, as `AGENTS.md` asks.

- "Close Timeline" (⎋). Apple's bundles use "Close" plus the thing's name for something that goes away ("Close Quick Look", "Close Window"), "Exit" for leaving a mode the window stays in, "Hide" for parts of a window, "Quit" for apps. No ellipsis: it acts at once.
- "Some search results may not be available while Computer History is indexing." Mail says "Some search results may not be available while Mail is indexing."
- "Search isn’t available right now." for a search that failed. No first-party string for this case was found in the bundles looked at; the wording is a plain statement with a contraction, as the Apple Style Guide asks of messages. To be replaced when a precedent is found.
- "Unable to Load Recording" and "Unable to Load Timeline": Apple's bundles title a failure to show something "Unable to Load" plus the thing in title case ("Unable to Load Playlist" in Music, "Unable to Load Window" in AppKit).
- "The library can’t be read." follows Mail's "Mail can’t open because its index can’t be read.": the thing, "can’t be", the verb.
- "Allow" plus the name of a list in Privacy & Security follows System Settings' own "Allow System & App Protection Override"; the ellipsis because the user acts in the system's request or in System Settings. "Allowed" and "Not Allowed" are System Settings' words for the state of a privacy setting. "Open" with System Settings' name is the button of the system's own permission requests ("Open System Settings"); "Open" with the pane's name, when a list has no name, follows it.
- "Recording Paused" is Voice Memos' title for the same state. "Resume Recording" follows QuickTime Player's "Stop Recording" and "resume recording". "Remind me after recording has been paused for an hour" is this app's own; no first-party checkbox of this kind was found.
- "Keep Recording" follows "Keep Editing" (Books, Journal, Maps) and "Keep Listening" (Podcasts): "Keep" plus what goes on. "Quit Computer History?" as a question that names the action and the app, with the consequence under it, follows QuickTime Player's quit warning ("Any progress on running operations or screen recordings will be lost."); "Quit" and "Cancel" are the system's own.
- "All Apps" in the Apps filter (Screen Time; Accessibility settings, Spoken Content).
- "Search ⌘F": menus and the Apple Style Guide write shortcuts as symbols, modifier first, with no plus sign.
- "Download" as the button for something fetched on request follows System Settings (dictation languages, voices), as does "Downloading…". "Search Model" and "Picture Model" are this app's own names for the things; no precedent was found for them.
- "There is not enough disk space available to download the search model." follows the App Store's "There is not enough disk space available to install the product."
- "The search model could not be downloaded." follows Software Update's "The update could not be downloaded." The sentence after it, "Make sure your network connection is active and try again." or "Please try again later.", is Music's, word for word.
- "The search model could not be verified. It may be damaged." follows the App Store's "The product distribution file could not be verified. It may be damaged or was not signed."
- "Waiting…" for a download that waits is Music's.
- "… is not available to download." for a model that no source publishes: no first-party string for this case was found in the bundles looked at. To be replaced when a precedent is found.
- The opening of the acknowledgments, "Portions of this software may utilize the following copyrighted material, the use of which is hereby acknowledged.", follows the acknowledgments of Music and TV, with "this software" for "this Apple Software".
- "Get Info" (⌘I) and the ⓘ symbol for the moment's info follow Finder's "Get Info" and the info button of Photos. "Show All" for a text shown in part follows System Settings. The info that follows the moment follows the inspectors of Finder (⌥⌘I) and Preview. A run of actions shown as one row with its count follows the system log, which writes a repeated message once with how many times it came, and Photos, which shows a burst as one photo that opens to the rest; its highlight under the pointer follows the rows of a sidebar. "None recorded", "Not read yet", "Could not be read", "Not allowed in Privacy & Security", "Could not be captured", "Not written down yet", "Recorded From", "Heard by the microphone", "Played by the Mac", "Audio Capture was off", "At this moment", the summaries ("4 actions within 30 seconds", "1 more quote within 30 seconds", "From Safari, the picture, and a selection") and the group titles ("What Was Said", "What Was Done", "Other Windows", "State of the Mac", "Not Recorded", "This Moment"), "Recording paused", "Pressed ⌘W 9 times", "11 actions" are this app's own; no first-party precedent was found for a record of a moment. The layout follows Photos' and Music's info (the item's picture beside its title, the most used facts under it), Finder's Get Info (sections behind disclosure triangles, the title always shown), and System Settings' rows (a value at the trailing edge of a row) for the closed groups' summaries; the Human Interface Guidelines ask a disclosure control to keep details hidden until they are wanted and a popover to stay as small as its content.
- "Status:", "Checking…", "Preparing…" and "Updating the search index" follow Software Update's and Spotlight's use of the words. "About 12 minutes remaining", "Less than a minute remaining" and "Estimating time remaining…" are the Finder's words for the time a copy takes. "Transcribing" follows Voice Memos. "Pictures of the screen" matches the moment's info ("Picture", "In the Picture").
- A real space as a key equivalent is spelled out as "Space" by `NSMenu`; "␣" keeps it in line with the other keys.
- "Audio Capture" is this app's own name for the switch, made like its "Screen Capture".
- "No Microphone" for Audio Capture on with no input device: no first-party string for this case was found in the bundles looked at. To be replaced when a precedent is found.
- "Transcription Model" is this app's own name for the thing, like "Search Model". Its sentences in Settings follow those of the search and picture models.
- "Audio Capture records and transcribes what your microphone hears." and "… the sound your Mac plays." are the system's permission requests. Apple asks these to say what the access is for, in a full sentence; no closer precedent was looked for.
