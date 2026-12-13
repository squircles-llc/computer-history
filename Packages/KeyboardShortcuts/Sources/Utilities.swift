// From KeyboardShortcuts (https://github.com/sindresorhus/KeyboardShortcuts) at the release
// 3.1.0, commit 772133d9dbe800fdac0473226822994c5c162c58, under the MIT License: see LICENSE
// and README.md in the folder above.
// This file was changed for Computer History: `String.localized`, which read the package's own
// strings, is left out. The menu monitor examines the queued head without polling AppKit.

import SwiftUI
#if DEBUG
import os
#endif
#if DEBUG && canImport(OSLog)
import OSLog
#endif

#if os(macOS)
import Carbon.HIToolbox


extension Data {
	nonisolated var toString: String? { String(data: self, encoding: .utf8) }
}


extension NSEvent {
	nonisolated var isKeyEvent: Bool { type == .keyDown || type == .keyUp }
}


extension NSTextField {
	func hideCaret() {
		(currentEditor() as? NSTextView)?.insertionPointColor = .clear
	}

	func restoreCaret() {
		(currentEditor() as? NSTextView)?.insertionPointColor = .labelColor
	}
}


extension NSView {
	func focus() {
		window?.makeFirstResponder(self)
	}

	func blur() {
		window?.makeFirstResponder(nil)
	}
}


/**
Listen to local events.

- Important: Don't forget to call `.start()`.

```swift
eventMonitor = LocalEventMonitor(events: [.leftMouseDown, .rightMouseDown]) { event in
	// Do something

	return event
}
.start()
```
*/
final class LocalEventMonitor {
	private let events: NSEvent.EventTypeMask
	private let callback: (NSEvent) -> NSEvent?
	// Must be strong. The object returned by `addLocalMonitorForEvents` is owned by the caller and must be kept alive until it's passed to `removeMonitor`. It used to be weak, which worked only because AppKit happened to retain it internally. On some macOS 26/27 builds it was deallocated as soon as the autorelease pool drained, so the monitor silently stopped receiving events and `stop()` never removed it.
	private var monitor: AnyObject?

	init(events: NSEvent.EventTypeMask, callback: @escaping (NSEvent) -> NSEvent?) {
		self.events = events
		self.callback = callback
	}

	isolated deinit {
		stop()
	}

	@discardableResult
	func start() -> Self {
		guard monitor == nil else {
			return self
		}

		monitor = NSEvent.addLocalMonitorForEvents(matching: events, handler: callback) as AnyObject
		return self
	}

	func stop() {
		guard let monitor else {
			return
		}

		NSEvent.removeMonitor(monitor)
		self.monitor = nil
	}
}


final class RunLoopLocalEventMonitor {
	private let runLoopMode: RunLoop.Mode
	private let observer: CFRunLoopObserver
	private var isStarted = false

	init(runLoopMode: RunLoop.Mode, action: @escaping (EventRef) -> (() -> Void)?) {
		self.runLoopMode = runLoopMode
		// A source can queue a key just as the menu's run-loop pass is returning.
		let activities = CFRunLoopActivity.beforeSources.rawValue | CFRunLoopActivity.exit.rawValue
		self.observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, _ in
			// Even a nondequeueing NSApplication.nextEvent can run AppKit's input processing
			// again inside the menu's tracking loop. Inspect only events already queued.
			guard let queue = GetCurrentEventQueue() else {
				return
			}

			Self.handlePendingKeys(
				count: Int(GetNumEventsInQueue(queue)),
				head: { FindSpecificEventInQueue(queue, { _, _ in true }, nil) },
				remove: { RemoveEventFromQueue(queue, $0) == noErr },
				action: action
			)
		}
	}

	// An always-true comparator returns the first event. Never scan past an event that
	// belongs to the menu. A callback can end tracking, enter another menu or add events.
	static func handlePendingKeys(
		count: Int,
		head: () -> EventRef?,
		remove: (EventRef) -> Bool,
		action: (EventRef) -> (() -> Void)?
	) {
		for _ in 0..<count {
			guard
				let event = head(),
				GetEventClass(event) == kEventClassKeyboard,
				GetEventKind(event) == kEventRawKeyDown || GetEventKind(event) == kEventRawKeyUp,
				let perform = action(event),
				remove(event)
			else {
				return
			}

			// Removal releases the queue's reference. Only the action survives.
			perform()
		}
	}

	isolated deinit {
		stop()
	}

	@discardableResult
	func start() -> Self {
		guard !isStarted else {
			return self
		}

		isStarted = true
		CFRunLoopAddObserver(RunLoop.current.getCFRunLoop(), observer, CFRunLoopMode(runLoopMode.rawValue as CFString))
		return self
	}

	func stop() {
		guard isStarted else {
			return
		}

		isStarted = false
		CFRunLoopRemoveObserver(RunLoop.current.getCFRunLoop(), observer, CFRunLoopMode(runLoopMode.rawValue as CFString))
	}
}


extension NSEvent {
	private static func normalizedModifiers(from flags: ModifierFlags) -> ModifierFlags {
		flags
			.intersection(.deviceIndependentFlagsMask)
			// We remove `capsLock` as it shouldn't affect the modifiers.
			// We remove `numericPad` as arrow keys trigger it, use `event.specialKeys` instead.
			.subtracting([.capsLock, .numericPad])
	}

	static var modifiers: ModifierFlags {
		normalizedModifiers(from: modifierFlags)
	}

	/**
	Real modifiers.

	- Note: Prefer this over `.modifierFlags`.

	```swift
	// Check if Command is one of possible more modifiers keys
	event.modifiers.contains(.command)

	// Check if Command is the only modifier key
	event.modifiers == .command

	// Check if Command and Shift are the only modifiers
	event.modifiers == [.command, .shift]
	```
	*/
	var modifiers: ModifierFlags {
		Self.normalizedModifiers(from: modifierFlags)
	}
}


extension NSSearchField {
	/**
	Clear the search field.
	*/
	func clear() {
		(cell as? NSSearchFieldCell)?.cancelButtonCell?.performClick(self)
	}
}


extension NSAlert {
	/**
	Show an alert as a window-modal sheet, or as an app-modal (window-independent) alert if the window is `nil` or not given.
	*/
	@discardableResult
	static func showModal(
		for window: NSWindow? = nil,
		title: String,
		message: String? = nil,
		style: Style = .warning,
		icon: NSImage? = nil,
		buttonTitles: [String] = []
	) -> NSApplication.ModalResponse {
		NSAlert(
			title: title,
			message: message,
			style: style,
			icon: icon,
			buttonTitles: buttonTitles
		).runModal(for: window)
	}

	convenience init(
		title: String,
		message: String? = nil,
		style: Style = .warning,
		icon: NSImage? = nil,
		buttonTitles: [String] = []
	) {
		self.init()
		self.messageText = title
		self.alertStyle = style
		self.icon = icon

		for buttonTitle in buttonTitles {
			addButton(withTitle: buttonTitle)
		}

		if let message {
			self.informativeText = message
		}
	}

	/**
	Runs the alert as a window-modal sheet, or as an app-modal (window-independent) alert if the window is `nil` or not given.
	*/
	@discardableResult
	func runModal(for window: NSWindow? = nil) -> NSApplication.ModalResponse {
		guard let window else {
			return runModal()
		}

		beginSheetModal(for: window) { returnCode in
			NSApp.stopModal(withCode: returnCode)
		}

		return NSApp.runModal(for: window)
	}
}


enum UnicodeSymbols {
	/**
	Represents the Function (Fn) key on the keyboard.
	*/
	nonisolated static let functionKey = "🌐\u{FE0E}"
}


extension NSEvent.ModifierFlags {
	// Not documented anywhere, but reverse-engineered by me.
	nonisolated private static let functionKey = 1 << 17 // 131072 (0x20000)

	nonisolated var carbon: Int {
		var modifierFlags = 0

		if contains(.control) {
			modifierFlags |= controlKey
		}

		if contains(.option) {
			modifierFlags |= optionKey
		}

		if contains(.shift) {
			modifierFlags |= shiftKey
		}

		if contains(.command) {
			modifierFlags |= cmdKey
		}

		if contains(.function) {
			modifierFlags |= Self.functionKey
		}

		return modifierFlags
	}

	nonisolated init(carbon: Int) {
		self.init()

		if carbon & controlKey == controlKey {
			insert(.control)
		}

		if carbon & optionKey == optionKey {
			insert(.option)
		}

		if carbon & shiftKey == shiftKey {
			insert(.shift)
		}

		if carbon & cmdKey == cmdKey {
			insert(.command)
		}

		if carbon & Self.functionKey == Self.functionKey {
			insert(.function)
		}
	}
}

extension SwiftUI.EventModifiers {
	// `.function` is deprecated, so we use the raw value.
	nonisolated fileprivate static let function_nonDeprecated = Self(rawValue: 64)
}

extension NSEvent.ModifierFlags {
	nonisolated var toEventModifiers: SwiftUI.EventModifiers {
		var modifiers = SwiftUI.EventModifiers()

		if contains(.capsLock) {
			modifiers.insert(.capsLock)
		}

		if contains(.command) {
			modifiers.insert(.command)
		}

		if contains(.control) {
			modifiers.insert(.control)
		}

		if contains(.numericPad) {
			modifiers.insert(.numericPad)
		}

		if contains(.option) {
			modifiers.insert(.option)
		}

		if contains(.shift) {
			modifiers.insert(.shift)
		}

		if contains(.function) {
			modifiers.insert(.function_nonDeprecated)
		}

		return modifiers
	}
}

extension NSEvent.ModifierFlags {
	/**
	The string representation of the modifier flags.

	```swift
	print(NSEvent.ModifierFlags([.command, .shift]).presentableDescription)
	//=> "⇧⌘"
	```
	*/
	@available(*, deprecated, renamed: "ks_symbolicRepresentation")
	var presentableDescription: String {
		ks_symbolicRepresentation
	}
}


extension NSEvent.ModifierFlags {
	/**
	The symbolic representation of the modifier flags.

	```swift
	let modifiers = NSEvent.ModifierFlags([.command, .shift])
	print(modifiers.ks_symbolicRepresentation)
	//=> "⇧⌘"
	```
	*/
	nonisolated public var ks_symbolicRepresentation: String {
		var description = ""

		if contains(.control) {
			description += "⌃"
		}

		if contains(.option) {
			description += "⌥"
		}

		if contains(.shift) {
			description += "⇧"
		}

		if contains(.command) {
			description += "⌘"
		}

		if contains(.function) {
			description += UnicodeSymbols.functionKey
		}

		return description
	}
}


extension NSEvent.SpecialKey {
	nonisolated(unsafe) static let functionKeys: Set<Self> = [
		.f1,
		.f2,
		.f3,
		.f4,
		.f5,
		.f6,
		.f7,
		.f8,
		.f9,
		.f10,
		.f11,
		.f12,
		.f13,
		.f14,
		.f15,
		.f16,
		.f17,
		.f18,
		.f19,
		.f20,
		.f21,
		.f22,
		.f23,
		.f24,
		.f25,
		.f26,
		.f27,
		.f28,
		.f29,
		.f30,
		.f31,
		.f32,
		.f33,
		.f34,
		.f35
	]

	nonisolated var isFunctionKey: Bool { Self.functionKeys.contains(self) }
}


enum AssociationPolicy {
	case assign
	case retainNonatomic
	case copyNonatomic
	case retain
	case copy

	var rawValue: objc_AssociationPolicy {
		switch self {
		case .assign:
			.OBJC_ASSOCIATION_ASSIGN
		case .retainNonatomic:
			.OBJC_ASSOCIATION_RETAIN_NONATOMIC
		case .copyNonatomic:
			.OBJC_ASSOCIATION_COPY_NONATOMIC
		case .retain:
			.OBJC_ASSOCIATION_RETAIN
		case .copy:
			.OBJC_ASSOCIATION_COPY
		}
	}
}

// Workaround for a Swift compiler crash where the optimizer (`EarlyPerfInliner`) crashes on the
// isolated `deinit` of a generic `@MainActor` class when the deployment target is below the
// isolated-deinit availability floor. Making `ObjectAssociation` a struct (no deinit) and using a
// concrete non-generic class for the association key avoids the bug.
// https://github.com/sindresorhus/KeyboardShortcuts/issues/240
// https://github.com/swiftlang/swift/issues/89896
private final class ObjectAssociationKey {}

struct ObjectAssociation<T> {
	private let key = ObjectAssociationKey()
	private let policy: AssociationPolicy

	init(policy: AssociationPolicy = .retainNonatomic) {
		self.policy = policy
	}

	subscript(index: AnyObject) -> T? {
		get {
			// Force-cast is fine here as we want it to fail loudly if we don't use the correct type.
			// swiftlint:disable:next force_cast
			objc_getAssociatedObject(index, Unmanaged.passUnretained(key).toOpaque()) as! T?
		}
		nonmutating set {
			objc_setAssociatedObject(index, Unmanaged.passUnretained(key).toOpaque(), newValue, policy.rawValue)
		}
	}
}


extension HorizontalAlignment {
	private enum ControlAlignment: AlignmentID {
		nonisolated static func defaultValue(in context: ViewDimensions) -> CGFloat { // swiftlint:disable:this no_cgfloat
			context[HorizontalAlignment.center]
		}
	}

	nonisolated fileprivate static let controlAlignment = Self(ControlAlignment.self)
}

extension View {
	func formLabel(@ViewBuilder _ label: () -> some View) -> some View {
		HStack(alignment: .firstTextBaseline) {
			label()
			labelsHidden()
				.alignmentGuide(.controlAlignment) { $0[.leading] }
		}
		.alignmentGuide(.leading) { $0[.controlAlignment] }
	}
}


#if DEBUG
/**
Get SwiftUI dynamic shared object.

Reference: https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man3/dyld.3.html
*/
@usableFromInline
nonisolated(unsafe) let dynamicSharedObject: UnsafeMutableRawPointer = {
	let imageCount = _dyld_image_count()
	for imageIndex in 0..<imageCount {
		guard
			let name = _dyld_get_image_name(imageIndex),
			// Use `/SwiftUI` instead of `SwiftUI` to prevent any library named `XXSwiftUI`.
			String(cString: name).hasSuffix("/SwiftUI"),
			let header = _dyld_get_image_header(imageIndex)
		else {
			continue
		}

		return UnsafeMutableRawPointer(mutating: header)
	}

	return UnsafeMutableRawPointer(mutating: #dsohandle)
}()
#endif

@_transparent
@usableFromInline
nonisolated func runtimeWarn(
	_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String
) {
#if DEBUG
#if canImport(OSLog)
	let condition = condition()
	if !condition {
		os_log(
			.fault,
			// A token that identifies the containing executable or dylib image.
			dso: dynamicSharedObject,
			log: OSLog(subsystem: "com.apple.runtime-issues", category: "KeyboardShortcuts"),
			"%@",
			message()
		)
	}
#else
	assert(condition(), message())
#endif
#endif
}

extension KeyboardShortcuts {
	nonisolated static func isValidShortcutName(_ name: String) -> Bool {
		!name.contains(".")
	}
}
#endif


@available(iOS 14.0, *)
@available(macOS 11.0, *)
extension KeyEquivalent {
	init?(unicodeScalarValue value: Int) {
		guard let character = Character(unicodeScalarValue: value) else {
			return nil
		}

		self = KeyEquivalent(character)
	}
}


extension Sequence where Element: Hashable {
	/**
	Convert a `Sequence` with `Hashable` elements to a `Set`.
	*/
	func toSet() -> Set<Element> { Set(self) }
}



extension StringProtocol {
	func replacingPrefix(_ prefix: String, with replacement: String) -> String {
		guard hasPrefix(prefix) else {
			return String(self)
		}

		return replacement + dropFirst(prefix.count)
	}
}

extension Character {
	init?(unicodeScalarValue value: Int) {
		guard let content = UnicodeScalar(value) else {
			return nil
		}

		self = Character(content)
	}
}

enum NotificationUserInfoKey {
	nonisolated static let name = "name"
	nonisolated static let isActive = "isActive"
}

extension Notification {
	nonisolated var keyboardShortcutsName: KeyboardShortcuts.Name? {
		userInfo?[NotificationUserInfoKey.name] as? KeyboardShortcuts.Name
	}

	nonisolated var recorderIsActive: Bool {
		(userInfo?[NotificationUserInfoKey.isActive] as? Bool) ?? false
	}
}
