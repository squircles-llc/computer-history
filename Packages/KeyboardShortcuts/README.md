# The shortcut recorder, from KeyboardShortcuts

The files in this folder and in `Sources` under it are not under the licence of the rest of this repository. They come from [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) and are under the MIT License, whose text is in `LICENSE` here.

- The KeyboardShortcuts commit the files were copied from is in `bom.json`, at the top of the repository: the version of the ancestor of the component `KeyboardShortcuts`, with the release it belongs to (3.1.0) in the ancestor's description. A workflow reads it to tell when KeyboardShortcuts has changed its sources since.
- In `Sources` are the files of its `Sources/KeyboardShortcuts/` that the app's AppKit recorder needs. `KeyboardShortcuts+Shortcut.swift` is its `Shortcut.swift`, renamed because the app has a file of that name. Left out are the SwiftUI recorder (`Recorder.swift`) and view modifiers (`ViewModifiers.swift`), the documentation catalog and the `Localization` folder.

Each file says at its top what was changed in it. The changes are kept few, and the code is not restyled, so that the files can be compared with KeyboardShortcuts':

- The words the recorder shows are in the app's string catalog, `Resources/Localizable.xcstrings`, as `String(localized:comment:)`, in every language of the app, not in the package's `Localizable.strings`; its `String.localized` is left out. "OK" and the name of the Space key are AppKit's (`SystemString`).
- Both alerts about keys already in use have the title of System Settings' own alert for a shortcut in use by the system, "Keyboard Shortcut in Use", and the one about the system has that alert's message; both are read from System Settings at run time (`SystemString`). The one about a menu item names it in its message instead of its title. The alert about the Option key names the keys by AppKit's names (`SystemString`). The placeholder while recording is "Press keys now", as in Keyboard settings.
- The field is as wide as its two placeholders and the longest shortcut (⌃⌥⇧⌘ and the Space key's name) need in the app's language, and never narrower than its own 130 points, so that no language's words are cut.
- `NSObjectProtocol` as a type is written `any NSObjectProtocol`, as the app's build asks.
- During menu tracking, the monitor inspects only the head of the existing event queue. It removes a registered shortcut before invoking its action, leaves other events for the menu, and does not ask AppKit for input inside its own tracking loop. The local monitor also consumes a handled key exactly once.

How a change of KeyboardShortcuts' is noticed and brought over is in `Documentation/Dependencies.md`.
