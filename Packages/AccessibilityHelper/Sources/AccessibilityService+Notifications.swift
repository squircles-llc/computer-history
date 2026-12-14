import ApplicationServices
import Foundation

extension AccessibilityService {
    /// The notifications that the process `process` shows; `nil` when its tree cannot be
    /// read in full.
    static func notifications(of process: pid_t) -> [NotificationBanner]? {
        var reading = Reading(deadline: .now + .seconds(NotificationBanner.readingLimit))
        let application = AXUIElementCreateApplication(process)
        guard let windows = reading.children(of: application, kAXWindowsAttribute) else { return nil }
        for window in windows {
            guard reading.collect(in: window, stack: nil, depth: 0) else { return nil }
        }
        return reading.banners
    }

    /// The most elements read and the deepest level: a tree beyond them is not read in full.
    private static let elementLimit = 400
    private static let depthLimit = 16

    private static let bannerSubroles: Set<String> = ["AXNotificationCenterBanner", "AXNotificationCenterAlert"]
    private static let stackSubroles: Set<String> = ["AXNotificationCenterBannerStack", "AXNotificationCenterAlertStack"]

    /// One reading of the tree. Each of its questions fails the reading when the answer is
    /// an error other than the element not having the attribute, or comes after the deadline.
    private struct Reading {
        let deadline: ContinuousClock.Instant
        var banners: [NotificationBanner] = []
        var visited = 0

        /// Adds the notifications below `element`; `false` when the tree could not be read in full.
        mutating func collect(in element: AXUIElement, stack: CGRect?, depth: Int) -> Bool {
            visited += 1
            guard visited <= elementLimit, depth <= depthLimit else { return false }
            guard case .read(let subroleValue) = value(of: element, kAXSubroleAttribute) else { return false }
            let subrole = subroleValue as? String ?? ""
            let isStack = stackSubroles.contains(subrole)
            guard isStack || bannerSubroles.contains(subrole) else { return collectChildren(of: element, stack: stack, depth: depth) }
            guard let frame = frame(of: element) else { return false }
            if isStack {
                let stack = stack.map { $0.union(frame) } ?? frame
                let before = banners.count
                guard collectChildren(of: element, stack: stack, depth: depth) else { return false }
                // A stack whose members cannot be told apart is a notification with no identifier.
                if banners.count == before { banners.append(NotificationBanner(identifier: nil, frame: frame, area: frame)) }
                return true
            }
            guard case .read(let identifier) = value(of: element, kAXIdentifierAttribute) else { return false }
            banners.append(NotificationBanner(
                identifier: (identifier as? String).flatMap(UUID.init(uuidString:)), frame: frame, area: stack.map { $0.union(frame) } ?? frame
            ))
            return collectChildren(of: element, stack: stack, depth: depth)
        }

        private mutating func collectChildren(of element: AXUIElement, stack: CGRect?, depth: Int) -> Bool {
            guard case .read(let value) = value(of: element, kAXChildrenAttribute) else { return false }
            guard let value else { return true }
            guard let children = value as? [AXUIElement] else { return false }
            for child in children {
                guard collect(in: child, stack: stack, depth: depth + 1) else { return false }
            }
            return true
        }

        func children(of element: AXUIElement, _ attribute: String) -> [AXUIElement]? {
            guard case .read(let value) = value(of: element, attribute) else { return nil }
            return value as? [AXUIElement] ?? (value == nil ? [] : nil)
        }

        enum Answer {
            /// The value, `nil` when the element has no such attribute.
            case read(AnyObject?)
            case failed
        }

        func value(of element: AXUIElement, _ attribute: String) -> Answer {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { return .failed }
            guard AXUIElementSetMessagingTimeout(element, Float(Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18)) == .success else {
                return .failed
            }
            var value: AnyObject?
            let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
            guard ContinuousClock.now < deadline else { return .failed }
            switch result {
            case .success: return .read(value)
            case .noValue, .attributeUnsupported: return .read(nil)
            default: return .failed
            }
        }

        /// The element's frame; `nil` when it cannot be read or is not a finite area.
        func frame(of element: AXUIElement) -> CGRect? {
            guard case .read(let position?) = value(of: element, kAXPositionAttribute), case .read(let size?) = value(of: element, kAXSizeAttribute),
                  CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
            else { return nil }
            var point = CGPoint.zero, extent = CGSize.zero
            guard AXValueGetValue(position as! AXValue, .cgPoint, &point), AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
            let frame = CGRect(origin: point, size: extent)
            guard frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite, extent.width > 0, extent.height > 0 else { return nil }
            return frame
        }
    }
}
