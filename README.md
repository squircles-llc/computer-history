# Computer History

A Mac app inspired by [the discontinued Rewind app](https://web.archive.org/web/20250409143016/https://www.rewind.ai/), referred to in this project as the original Rewind. It records the screen continuously, recognizes the text in every frame, and lets you scrub back through time or search for anything you have seen. Everything runs and stays on the Mac: no account, no subscription, no server. What it fetches is the models it runs, from this repository's releases; the icons of the sites it shows, from those sites, and the names and icons of apps it cannot find on the Mac, from the App Store.

## Installing

```bash
brew tap squircles-llc/computer-history https://github.com/squircles-llc/computer-history
```

```bash
brew trust squircles-llc/computer-history
```

```bash
brew install --cask squircles-llc/computer-history/computer-history
```

Homebrew loads a cask only from a tap it trusts, so the second command is needed before the app can be installed or upgraded. This installs the latest signed and notarized release. It needs an Apple silicon Mac running macOS 27.2 or later. Releases are also on the [releases page](https://github.com/squircles-llc/computer-history/releases).

## Building and running

Xcode 27 or later is needed, and Rust, installed with [rustup](https://rustup.rs) (or `brew install rustup`): the app's word index is a Rust library in `Packages/WordIndex/` that the build compiles with Cargo. The first build downloads its packages and the toolchain that `Packages/WordIndex/rust-toolchain.toml` names. The build also needs [cargo-about](https://github.com/EmbarkStudios/cargo-about) (`brew install cargo-about`), which writes the notices of those packages into the app and stops the build when a package's licence is not one it accepts. The app is signed with your own development team: create `Configuration/Local.xcconfig`, which git ignores, with one line:

```
DEVELOPMENT_TEAM = <your team ID>
```

macOS ties the Screen Recording permission to the signing identity, so keep the same team from build to build or the permission has to be granted again.

```bash
xcodebuild build -project App.xcodeproj -scheme App -configuration Release -derivedDataPath build
open "build/Build/Products/Release/Computer History.app"
```

A Debug build (Computer History Debug, bundle identifier `llc.squircles.computer-history.debug`, with its own library, settings and privacy permissions) is for development: it records nothing, whatever its switches say, and it runs only to host the unit tests, under a debugger (run the `App` scheme in Xcode), or for the process whose identifier it is given with `-launchOwner <pid>`, and quits when that process ends. Launched any other way, it quits at once.

The permissions the app asks for, and what each gives, are in `Documentation/Behavior.md`, "Permissions".

## Tests

Unit tests:

```bash
xcodebuild test -project App.xcodeproj -scheme App -configuration Debug -derivedDataPath build -only-testing:Tests -only-testing:AccessibilityHelperTests
```

Always build first: `xcodebuild test` alone can compile the tests against a stale app. The unit tests use temporary libraries, never start capture, show nothing on screen, and read nothing of the Mac they run on that needs a permission.

The UI tests (`-only-testing:UITests`, and also what runs when `-only-testing` is left out) are different: they launch the Debug app with a fresh library for each test, take over the pointer and keyboard while they run, and quit the app at the end. The app they launch records nothing, so its timeline holds only what the test's library holds. A walkthrough that supplies permission states with `-stagePermissions` gets fresh preferences and simulated permissions. It cannot show a system request or open System Settings through the permission controls.

## License

[PolyForm Strict License 1.0.0](LICENSE), except the files in `Packages/FluidAudioCohere/`, which come from [FluidAudio](https://github.com/FluidInference/FluidAudio) and are under the [Apache License 2.0](Packages/FluidAudioCohere/LICENSE), and the files in `Packages/KeyboardShortcuts/`, which come from [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) and are under the [MIT License](Packages/KeyboardShortcuts/LICENSE).

## Documentation

To read:

| Document | Contents |
| --- | --- |
| [AGENTS.md](AGENTS.md) | Instructions for agents working in this repository |
| [Documentation/Behavior.md](Documentation/Behavior.md) | What the app is required to do, where the code alone would not say |
| [Documentation/Architecture.md](Documentation/Architecture.md) | How it is built, and where its data is kept |
| [Documentation/Lessons.md](Documentation/Lessons.md) | What was learned about AppKit, glass, the system and testing while building |

To look things up in:

| Document | Contents |
| --- | --- |
| [Documentation/Dependencies.md](Documentation/Dependencies.md) | What the app depends on that others make, and how a change upstream is noticed |
| [Documentation/LiquidGlass.md](Documentation/LiquidGlass.md) | Apple's Liquid Glass guidance with sources; section 5 is how this app applies it |

