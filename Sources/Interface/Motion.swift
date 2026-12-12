import AppKit

/// How the interface shows a change of its views: animated by AppKit, or at once. An AppKit
/// animation steps with the displays' frames, also in a window not shown, so it ends only
/// while the displays are awake. Views take their motion from their maker, so that a test
/// can see what is asked for and end each change without the displays.
struct Motion {
    /// A change as it is asked for.
    struct Change {
        /// How long it takes, with slow ends; AppKit's own duration and timing when `nil`.
        var duration: TimeInterval?
        /// Whether views move or change size, which Reduce Motion makes at once. A fade
        /// keeps its duration.
        var moves: Bool
    }

    /// Runs `changes` as `change` says, then `completion` once the change has ended.
    var run: @MainActor (_ change: Change, _ changes: () -> Void, _ completion: @escaping @MainActor () -> Void) -> Void

    /// Whether the user asks for less motion (Reduce Motion): what a view moves by itself,
    /// outside `run` (a glide paced by a display link, a picture that drifts with the
    /// playhead), it then puts in place at once.
    var reducesMotion: @MainActor () -> Bool = { false }

    /// Moves or resizes views over `duration`, then calls `completion`.
    @MainActor func animate(_ duration: TimeInterval?, _ changes: () -> Void, _ completion: @escaping @MainActor () -> Void = {}) {
        run(Change(duration: duration, moves: true), changes, completion)
    }

    /// Changes views' opacity over `duration`, then calls `completion`.
    @MainActor func fade(_ duration: TimeInterval, _ changes: () -> Void, _ completion: @escaping @MainActor () -> Void = {}) {
        run(Change(duration: duration, moves: false), changes, completion)
    }

    /// AppKit's implicit animation of the views' frames and opacity; with Reduce Motion, a
    /// change that moves views is made at once.
    static func system(reducesMotion: @escaping @MainActor () -> Bool) -> Motion {
        Motion(run: { change, changes, completion in
            NSAnimationContext.runAnimationGroup { context in
                if change.moves, reducesMotion() {
                    context.duration = 0
                    context.allowsImplicitAnimation = false
                } else {
                    context.allowsImplicitAnimation = true
                    if let duration = change.duration {
                        context.duration = duration
                        context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    }
                }
                changes()
            } completionHandler: {
                MainActor.assumeIsolated { completion() }
            }
        }, reducesMotion: reducesMotion)
    }

    /// The system's motion, with the user's Reduce Motion setting.
    static var real: Motion {
        .system(reducesMotion: { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion })
    }
}
