import AppKit
import OSLog
import Synchronization

/// A person as Contacts and Messages draw one: the picture of their contact card in a circle;
/// without one, the system's monogram of their initials in its gradient circle; without a
/// name, `person.crop.circle.fill`. The app the person was reached in is a badge at the lower
/// right, as Messages badges a conversation's service; it is never the picture itself.
///
/// The monogram is the system's own, drawn by ContactsUICore's avatar snapshotter
/// (`CNAvatarViewSnapshotter`) from the initials alone, so it follows the system's fonts and
/// colors and reads no contact; the initials are the name's abbreviated form as Foundation's
/// `PersonNameComponentsFormatter` writes it for the name's script.
nonisolated enum PersonAvatar {
    private static let logger = Logger(subsystem: "Interface", category: "PersonAvatar")
    private static let renderSelector = NSSelectorFromString("renderImmediateMonogramWithInitials:avatarRecipeData:contactType:scope:")
    private static let scopeSelector = NSSelectorFromString("renderingScopeWithPointSize:scale:rightToLeft:style:color:")

    private static let classes: (snapshotter: AnyClass, scope: AnyClass)? = {
        guard dlopen("/System/Library/PrivateFrameworks/ContactsUICore.framework/ContactsUICore", RTLD_NOW) != nil,
              let snapshotter = NSClassFromString("ContactsUICore.CNAvatarViewSnapshotter_SwiftWrapper"),
              let scope = NSClassFromString("CNUILikenessRenderingScope"),
              class_getClassMethod(snapshotter, renderSelector) != nil, class_getClassMethod(scope, scopeSelector) != nil else {
            logger.fault("ContactsUICore has no +[CNAvatarViewSnapshotter_SwiftWrapper renderImmediateMonogramWithInitials:avatarRecipeData:contactType:scope:] or +[CNUILikenessRenderingScope renderingScopeWithPointSize:scale:rightToLeft:style:color:]; people without a picture are drawn as person.crop.circle.fill")
            return nil
        }
        return (snapshotter, scope)
    }()

    /// Monograms already drawn, by name and side in pixels.
    private static let monograms = Mutex<[String: CGImage]>([:])

    /// The badge's side, as a part of the avatar's.
    private static let badgeFraction: CGFloat = 0.45
    /// The clear gap around the badge, as a part of the avatar's side.
    private static let badgeGapFraction: CGFloat = 0.05

    /// A person `side` points across.
    /// - Parameters:
    ///   - picture: Their contact card's picture, as the contacts keep it.
    ///   - name: Their name; `nil` when only a handle is known.
    ///   - badge: The icon of the app they were reached in.
    static func image(picture: Data?, name: String?, badge: NSImage?, side: CGFloat) -> NSImage {
        let picture = picture.flatMap(NSImage.init(data:))
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let scale = NSGraphicsContext.current.map { $0.cgContext.userSpaceToDeviceSpaceTransform.a } ?? 2
            let avatar = rect
            if let picture {
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(ovalIn: avatar).addClip()
                // The picture fills the circle, cut to a square about its middle.
                let pictureSide = min(picture.size.width, picture.size.height)
                let source = NSRect(
                    x: (picture.size.width - pictureSide) / 2, y: (picture.size.height - pictureSide) / 2, width: pictureSide, height: pictureSide
                )
                picture.draw(in: avatar, from: source, operation: .sourceOver, fraction: 1)
                NSGraphicsContext.restoreGraphicsState()
            } else if let monogram = monogram(of: name, pixels: Int((side * max(scale, 1)).rounded(.up))) {
                NSGraphicsContext.current?.cgContext.draw(monogram, in: avatar)
            } else {
                let symbol = NSImage(systemSymbolName: "person.crop.circle.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: side, weight: .regular).applying(.init(hierarchicalColor: .secondaryLabelColor)))
                symbol?.draw(in: avatar)
            }
            if let badge {
                let badgeSide = (side * badgeFraction).rounded()
                let frame = NSRect(x: rect.maxX - badgeSide, y: rect.minY, width: badgeSide, height: badgeSide)
                // The badge stands on a clear gap cut out of the avatar, as Messages draws it.
                let gap = side * badgeGapFraction
                NSGraphicsContext.current?.compositingOperation = .destinationOut
                NSBezierPath(ovalIn: frame.insetBy(dx: -gap, dy: -gap)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                badge.draw(in: frame)
            }
            return true
        }
    }

    /// The system's monogram of `name`, `pixels` across; `nil` for a name without initials.
    private static func monogram(of name: String?, pixels: Int) -> CGImage? {
        guard let classes, let name else { return nil }
        let formatter = PersonNameComponentsFormatter()
        formatter.style = .abbreviated
        guard let initials = formatter.personNameComponents(from: name).map({ formatter.string(from: $0) }), !initials.isEmpty else { return nil }
        let key = "\(pixels):\(initials)"
        if let image = monograms.withLock({ $0[key] }) { return image }
        typealias MakeScope = @convention(c) (AnyClass, Selector, CGSize, CGFloat, Bool, Int, AnyObject?) -> Unmanaged<NSObject>?
        typealias Render = @convention(c) (AnyClass, Selector, NSString, NSData?, Int, NSObject) -> Unmanaged<AnyObject>?
        guard let makeScope = class_getClassMethod(classes.scope, scopeSelector).map(method_getImplementation),
              let render = class_getClassMethod(classes.snapshotter, renderSelector).map(method_getImplementation),
              let scope = unsafeBitCast(makeScope, to: MakeScope.self)(
                  classes.scope, scopeSelector, CGSize(width: pixels, height: pixels), 1, false, 0, nil
              )?.takeUnretainedValue(),
              // Contact type 0 is a person.
              let rendered = unsafeBitCast(render, to: Render.self)(classes.snapshotter, renderSelector, initials as NSString, nil, 0, scope)?.takeUnretainedValue(),
              CFGetTypeID(rendered) == CGImage.typeID else { return nil }
        let image = rendered as! CGImage
        monograms.withLock { $0[key] = image }
        return image
    }
}
