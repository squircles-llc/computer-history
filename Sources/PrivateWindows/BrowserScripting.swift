import CoreGraphics
import CoreServices
import Foundation

/// What a browser's scripting interface says of its windows (`PrivateBrowser`), asked by
/// Apple events to its process. Each answer needs the user's permission for the app to
/// control the browser (Privacy & Security, Automation); without it the browser answers
/// nothing, and the system shows no request, since every event is sent with
/// `kAEDoNotPromptForUserConsent`. `askToControl` shows the request.
nonisolated enum BrowserScripting {
    /// The frames of a browser's windows, as the browser gives them, in the window server's
    /// coordinates.
    struct Windows: Sendable, Equatable {
        /// The windows whose mode is "normal".
        var normal: [CGRect]
        /// Every window, of every mode, also those minimized or on another space.
        var all: [CGRect]

        /// Whether a window of another mode than normal is open.
        var hasPrivateWindow: Bool { all.count > normal.count }
    }

    enum Failure: Error, Equatable {
        /// The user has not let the app control the browser: `refused`, or `notDecided`
        /// while the system has not asked.
        case notAllowed(PermissionState)
        /// The browser did not answer in time, or answered with an error.
        case noAnswer
    }

    /// How long an answer is waited for. A browser answers in a few milliseconds to a
    /// display refresh or two; one that is busy for longer is not waited on.
    static let timeout: TimeInterval = 0.5

    /// The browser's windows: one event, the properties of every window, so that each
    /// window's mode and frame come from the same moment of the browser.
    static func windows(of processID: pid_t) -> Result<Windows, Failure> {
        do {
            return .success(try windows(get(property("pALL", of: elements(of: "cwin")), from: processID)))
        } catch let failure as Failure {
            return .failure(failure)
        } catch {
            return .failure(.noAnswer)
        }
    }

    /// Shows the system's request to let the app control the browser, if the user has not
    /// decided, and waits for the answer. Not on the main thread.
    @discardableResult
    static func askToControl(_ processID: pid_t) -> PermissionState {
        var target = AEDesc()
        var pid = processID
        guard AECreateDesc(DescType(typeKernelProcessID), &pid, MemoryLayout<pid_t>.size, &target) == noErr else { return .notDecided }
        defer { AEDisposeDesc(&target) }
        return state(AEDeterminePermissionToAutomateTarget(&target, AEEventClass(typeWildCard), AEEventID(typeWildCard), true))
    }

    /// Whether the user lets the app control the browser, without asking: `notDecided` while
    /// the system has not asked. Only for a running process: for an app named by its bundle
    /// identifier that does not run, the system did not answer.
    static func control(of processID: pid_t) -> PermissionState {
        var target = AEDesc()
        var pid = processID
        guard AECreateDesc(DescType(typeKernelProcessID), &pid, MemoryLayout<pid_t>.size, &target) == noErr else { return .notDecided }
        defer { AEDisposeDesc(&target) }
        return state(AEDeterminePermissionToAutomateTarget(&target, AEEventClass(typeWildCard), AEEventID(typeWildCard), false))
    }

    /// The permission's state for an answer of the system.
    private static func state(_ status: OSStatus) -> PermissionState {
        switch Int(status) {
        case Int(noErr): .allowed
        case errAEEventNotPermitted: .refused
        default: .notDecided
        }
    }

    // MARK: Events

    private static func get(_ specifier: NSAppleEventDescriptor, from processID: pid_t) throws -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData),
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: processID),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(specifier, forKeyword: AEKeyword(keyDirectObject))
        let reply: NSAppleEventDescriptor
        do {
            reply = try event.sendEvent(
                options: [.waitForReply, .neverInteract, NSAppleEventDescriptor.SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent))],
                timeout: timeout
            )
        } catch let error as NSError {
            // A browser without windows answers an empty list; any other error, the
            // object not found among them, is no answer.
            switch error.code {
            case errAEEventNotPermitted: throw Failure.notAllowed(.refused)
            case errAEEventWouldRequireUserConsent: throw Failure.notAllowed(.notDecided)
            default: throw Failure.noAnswer
            }
        }
        guard let answer = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) else { throw Failure.noAnswer }
        return answer
    }

    /// The windows in an answer: a list of records, each with the window's mode (`mode`)
    /// and its frame (`pbnd`). A window without either makes the answer no answer.
    static func windows(_ answer: NSAppleEventDescriptor) throws -> Windows {
        guard answer.descriptorType == DescType(typeAEList) else { throw Failure.noAnswer }
        var windows = Windows(normal: [], all: [])
        for index in 0..<answer.numberOfItems {
            guard let record = answer.atIndex(index + 1),
                  let mode = record.forKeyword(AEKeyword(code("mode")))?.stringValue,
                  let bounds = record.forKeyword(AEKeyword(code("pbnd")))
            else { throw Failure.noAnswer }
            let frame = try self.frame(bounds)
            windows.all.append(frame)
            if mode == PrivateBrowser.normalMode { windows.normal.append(frame) }
        }
        return windows
    }

    /// A frame of an answer: a QuickDraw rectangle, four 16-bit numbers in the host's order,
    /// top, left, bottom and right.
    static func frame(_ bounds: NSAppleEventDescriptor) throws -> CGRect {
        guard let rectangle = bounds.coerce(toDescriptorType: DescType(typeQDRectangle)), rectangle.data.count == 8 else { throw Failure.noAnswer }
        let sides = rectangle.data.withUnsafeBytes { bytes in (0..<4).map { CGFloat(bytes.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) } }
        return CGRect(x: sides[1], y: sides[0], width: sides[3] - sides[1], height: sides[2] - sides[0])
    }

    // MARK: Object specifiers

    private static func code(_ text: String) -> FourCharCode {
        text.utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
    }

    private static func specifier(of kind: String, in container: NSAppleEventDescriptor, form: Int, data: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let specifier = NSAppleEventDescriptor.record().coerce(toDescriptorType: DescType(typeObjectSpecifier))!
        specifier.setDescriptor(NSAppleEventDescriptor(typeCode: code(kind)), forKeyword: AEKeyword(keyAEDesiredClass))
        specifier.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        specifier.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(form)), forKeyword: AEKeyword(keyAEKeyForm))
        specifier.setDescriptor(data, forKeyword: AEKeyword(keyAEKeyData))
        return specifier
    }

    /// Every element of a class of the application.
    private static func elements(of kind: String) -> NSAppleEventDescriptor {
        var all = OSType(kAEAll)
        let every = NSAppleEventDescriptor(descriptorType: DescType(typeAbsoluteOrdinal), bytes: &all, length: MemoryLayout<OSType>.size)!
        return specifier(of: kind, in: .null(), form: formAbsolutePosition, data: every)
    }

    private static func property(_ name: String, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier(of: "prop", in: container, form: formPropertyID, data: NSAppleEventDescriptor(typeCode: code(name)))
    }
}
