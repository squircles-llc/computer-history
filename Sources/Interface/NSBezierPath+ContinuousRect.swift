import AppKit
import SwiftUI

extension NSBezierPath {
    /// Use the system’s continuous outline for the fills, clips and strokes of the illustrations.
    convenience init(continuousRect rect: NSRect, radius: CGFloat) {
        self.init(cgPath: RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect).cgPath)
    }
}
