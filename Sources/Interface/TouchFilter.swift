import AppKit
import MachO
import os

/// Ends AppKit's hold on a touch screen's touches when the finger it waits for was lost.
///
/// When a finger on a touch screen starts mouse tracking (a menu, a pop-up button, a text
/// field, a table's long press), AppKit puts a filter in front of every later touch of the app
/// until that finger lifts, and only a lift of the same finger ends it. When the lift is lost,
/// the filter stays, and the app's later taps are swallowed: after a lift lost in the More
/// menu, a tap on More opened nothing. The More menu that stayed open on 2026-12-24 and took
/// no Escape, click or quit may be another fault of this family; the log of
/// `TimelineViewController.showMoreMenu` is kept to show it if it comes again. AppKit also
/// leaves the filter set after a menu that a tap opened and Escape closed.
///
/// AppKit ends the filter with a function of its own, which this calls once a menu has
/// closed and the filter outlived it. A lift lost outside a menu leaves no filter: AppKit's
/// touch handling cancels that touch itself once the device's next report is without it.
/// The filter and the function are looked up by name in AppKit's symbols; without them the
/// filter is left alone and the log says so.
@MainActor
enum TouchFilter {
    nonisolated private static let logger = Logger(subsystem: "llc.squircles.computer-history", category: "TouchFilter")
    private static var observers: [any NSObjectProtocol] = []

    /// AppKit's filter block, and the function that ends it as a lift does.
    nonisolated private struct Functions: @unchecked Sendable {
        let block: UnsafePointer<UnsafeRawPointer?>
        let clear: @convention(c) () -> Void
    }

    /// Looked up once, away from the main thread: it reads all of AppKit's symbols, some 50 ms.
    nonisolated private static let functions: Functions? = {
        let names = ["__clearCommandeeringFilterBlock", "_gFilterBlock"]
        guard let found = AppKitSymbols.addresses(of: names), let clear = found[names[0]], let block = found[names[1]] else {
            logger.fault("AppKit's touch filter is not where it was: \(names, privacy: .public) missing. A touch screen's lost lift can keep the app from taking taps.")
            return nil
        }
        return Functions(block: block.assumingMemoryBound(to: UnsafeRawPointer?.self), clear: unsafeBitCast(clear, to: (@convention(c) () -> Void).self))
    }()

    /// Whether AppKit still holds a finger's touches for mouse tracking.
    static var isHolding: Bool { functions?.block.pointee != nil }

    static func start() {
        guard observers.isEmpty else { return }
        Task.detached(priority: .utility) { _ = functions }
        // A menu's tracking ends once its window is gone; the filter should have ended with
        // the finger's lift, which comes first.
        observers.append(NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { release() } }
        })
    }

    private static func release() {
        guard let functions, functions.block.pointee != nil else { return }
        logger.notice("Touch filter outlived the menu that set it; ended")
        functions.clear()
    }
}

/// Addresses of a system framework's symbols, private ones included, from the symbol table
/// the shared cache keeps for it in memory.
nonisolated enum AppKitSymbols {
    static func addresses(of names: [String]) -> [String: UnsafeRawPointer]? {
        for index in 0..<_dyld_image_count() {
            guard let path = _dyld_get_image_name(index), String(cString: path).hasSuffix("/AppKit.framework/Versions/C/AppKit"),
                  let header = _dyld_get_image_header(index) else { continue }
            let slide = _dyld_get_image_vmaddr_slide(index)
            var symtab: UnsafePointer<symtab_command>?
            var linkedit: UnsafePointer<segment_command_64>?
            var command = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
            for _ in 0..<header.pointee.ncmds {
                let load = command.assumingMemoryBound(to: load_command.self)
                if load.pointee.cmd == LC_SYMTAB { symtab = command.assumingMemoryBound(to: symtab_command.self) }
                if load.pointee.cmd == LC_SEGMENT_64 {
                    let segment = command.assumingMemoryBound(to: segment_command_64.self)
                    if withUnsafeBytes(of: segment.pointee.segname, { $0.starts(with: "__LINKEDIT".utf8) }) { linkedit = segment }
                }
                command = command.advanced(by: Int(load.pointee.cmdsize))
            }
            guard let symtab, let linkedit,
                  let base = UnsafeRawPointer(bitPattern: Int(linkedit.pointee.vmaddr) + slide - Int(linkedit.pointee.fileoff)) else { return nil }
            let symbols = base.advanced(by: Int(symtab.pointee.symoff)).assumingMemoryBound(to: nlist_64.self)
            let strings = base.advanced(by: Int(symtab.pointee.stroff)).assumingMemoryBound(to: CChar.self)
            var found: [String: UnsafeRawPointer] = [:]
            let cNames = names.map { ($0, Array($0.utf8CString)) }
            for i in 0..<Int(symtab.pointee.nsyms) {
                let symbol = symbols[i]
                // Only symbols defined in a section of this image have an address in it.
                guard symbol.n_type & UInt8(N_TYPE) == UInt8(N_SECT), symbol.n_value != 0 else { continue }
                let name = strings.advanced(by: Int(symbol.n_un.n_strx))
                for (key, cName) in cNames where found[key] == nil && strcmp(name, cName) == 0 {
                    found[key] = UnsafeRawPointer(bitPattern: Int(symbol.n_value) + slide)
                }
                if found.count == cNames.count { return found }
            }
            return found
        }
        return nil
    }
}
