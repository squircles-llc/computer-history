import Foundation
@testable import App

extension AccessibilityReader {
    /// A reader that starts no process and asks nothing.
    static var none: AccessibilityReader {
        AccessibilityReader(launch: Launch { throw CocoaError(.featureUnsupported) }) { false }
    }
}
