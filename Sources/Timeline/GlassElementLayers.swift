import AppKit

/// The system's glass for many rounded bars: a copy of the layers SwiftUI makes for a glass
/// container, in which each bar is an element layer of this app's own.
///
/// The system draws glass from signed-distance layers. The render server makes the glass
/// of a rounded rectangle from the frame and corner radius of one element layer, so a bar
/// that moves or changes its width is a frame set on two layers. The layers of a glass
/// container, as SwiftUI arranges them on macOS 27, and what this type does with each:
///
/// ```
/// glass                         the container's own layer; the root of the copy
/// ├ backdrop (CABackdropLayer)  what is behind the glass, refracted and blurred by the
/// │ │                           filter `glassBackground`; stretched over the row of bars
/// │ └ CASDFLayer                the shape of the glass, the union of its elements
/// │   └ holder                  one element for every bar: `shapes`
/// ├ group                       the color of the glass
/// │ └ group                     the parent of the tint layers: `tintGroup`
/// │   ├ CASDFLayer              one for each tint: a color matrix over the backdrop and
/// │   │ └ holder                a gradient at the edge; one element for every bar of the tint
/// │   └ CASDFLayer              cuts the color to the shape; reads `shapes` through a portal
/// ├ portal                      shows the backdrop's glass in the container
/// └ CASDFLayer                  the highlight of a press; reads `shapes` through a portal
/// ```
///
/// The values of the filters and effects are the system's: they are never written here,
/// only copied, so the glass is the system's own in the appearance in force. A copy is
/// taken through an archive. SwiftUI's own layer classes cannot be read back from one, so
/// each is written as the Core Animation class it comes from.
///
/// `CASDFLayer`, `CASDFElementLayer` and this arrangement are not public. `classes` is nil
/// when a class or a property is missing, and `init` throws when the layers are arranged in
/// another way; the caller then draws the bars with public API.
@MainActor
struct GlassElementLayers {
    /// The classes of the system's glass layers, if this system has them with the
    /// properties an element is given.
    static let classes: (element: CALayer.Type, sdf: AnyClass, backdrop: AnyClass)? = {
        guard let element = NSClassFromString("CASDFElementLayer") as? CALayer.Type,
              let sdf = NSClassFromString("CASDFLayer"), let backdrop = NSClassFromString("CABackdropLayer"),
              elementKeys.allSatisfy({ key in
                  element.instancesRespond(to: NSSelectorFromString(key))
                      && element.instancesRespond(to: NSSelectorFromString("set\(key.prefix(1).uppercased())\(key.dropFirst()):"))
              })
        else { return nil }
        return (element, sdf, backdrop)
    }()

    /// What an element takes from the elements SwiftUI makes: how its shape is found (from
    /// its bounds), how it joins the others (a union), and the distances of its field.
    private static let elementKeys = ["mode", "operation", "contentsZeroValueDistance", "contentsOneValueDistance", "gradientOvalization", "hitTestsAsFill"]

    /// The layers are not arranged as this type expects.
    struct Mismatch: Error, CustomStringConvertible {
        var description: String
    }

    /// The layer and elements of one tint.
    struct Tint {
        var color: NSColor
        fileprivate var layer: CALayer
        /// The layer that holds an element for every bar of the tint.
        var elements: CALayer
    }

    /// The root of the copy.
    let root: CALayer
    /// The layer that holds an element for every bar.
    let shapes: CALayer
    private let tintGroup: CALayer
    private(set) var tints: [Tint]
    /// The layers that are as large as the glass, and whether each counts its own
    /// coordinates from the glass's origin. The tint layers are not among them.
    private var sized: [(layer: CALayer, hasOrigin: Bool)]
    private let tintHasOrigin: Bool
    /// An element as the system made it.
    private let prototype: CALayer

    /// The layer of the glass container among the layers of a view that holds one, once
    /// SwiftUI has made its layers and given them their places; nil before that.
    static func glassLayer(in layer: CALayer) -> CALayer? {
        guard let classes else { return nil }
        // The container's own layer is the first that holds a backdrop layer two levels down.
        guard let glass = first(in: layer, where: { layer in (layer.sublayers ?? []).contains { ($0.sublayers ?? []).contains { $0.isKind(of: classes.backdrop) } } }),
              let backdrop = first(in: glass, where: { $0.isKind(of: classes.backdrop) }), !backdrop.bounds.isEmpty
        else { return nil }
        return glass
    }

    /// A copy of the layers of a glass container that holds one rounded shape of each of
    /// these tints, in this order, without the container's own elements.
    init(copying glass: CALayer, tints colors: [NSColor]) throws(Mismatch) {
        guard let classes = Self.classes else { throw Mismatch(description: "the glass's layer classes are missing") }
        guard let root = Self.archivedCopy(of: glass) else { throw Mismatch(description: "the glass's layers could not be copied") }
        guard let backdrop = Self.first(in: root, where: { $0.isKind(of: classes.backdrop) }) else { throw Mismatch(description: "no backdrop layer") }
        let size = backdrop.bounds.size, origin = backdrop.frame.origin

        var shapes: CALayer?
        var tintLayers: [Int: (layer: CALayer, elements: CALayer)] = [:]
        var tintFrames: [Int: CGRect] = [:]
        var holders = 0
        Self.visit(root) { holder in
            let elements = holder.sublayers ?? []
            guard !elements.isEmpty, elements.allSatisfy({ $0.isKind(of: classes.element) }), let layer = holder.superlayer, layer.isKind(of: classes.sdf) else { return }
            holders += 1
            if layer.superlayer === backdrop {
                shapes = holder
            } else if elements.count == colors.count, elements.count(where: { !$0.isHidden }) == 1, let index = elements.firstIndex(where: { !$0.isHidden }) {
                // In the layer of a tint, only that tint's element is shown; which tint it
                // is, is told by the capsule it stands on.
                tintLayers[index] = (layer, holder)
                tintFrames[index] = elements[index].frame
            }
        }
        guard let shapes, shapes.sublayers?.count == colors.count, tintLayers.count == colors.count, holders == colors.count + 1,
              let prototype = shapes.sublayers?.first, let tintGroup = tintLayers[0]?.layer.superlayer,
              tintLayers.values.allSatisfy({ $0.layer.superlayer === tintGroup && $0.layer.bounds.size == size }),
              // The template's capsules stand left to right in the order of the tints.
              let capsules = shapes.sublayers?.map(\.frame), capsules.map(\.minX) == capsules.map(\.minX).sorted(),
              tintFrames.allSatisfy({ capsules[$0.key] == $0.value })
        else { throw Mismatch(description: "\(holders) layers of elements for \(colors.count) tints, not arranged as expected") }

        var sized: [(CALayer, Bool)] = []
        Self.visit(root) { layer in
            guard layer !== root, !layer.isKind(of: classes.element), layer.bounds.size == size, !tintLayers.values.contains(where: { $0.layer === layer }) else { return }
            sized.append((layer, layer.bounds.origin == origin))
        }
        for holder in [shapes] + tintLayers.values.map(\.elements) {
            for element in holder.sublayers ?? [] { element.removeFromSuperlayer() }
        }
        self.root = root
        self.shapes = shapes
        self.tintGroup = tintGroup
        self.sized = sized
        self.prototype = prototype
        tintHasOrigin = tintLayers[0]?.layer.bounds.origin == origin
        self.tints = colors.indices.compactMap { index in tintLayers[index].map { Tint(color: colors[index], layer: $0.layer, elements: $0.elements) } }.sorted(by: Self.isUnder)
    }

    /// Takes the tint layers of another copy into this one. The other copy is of no use after.
    mutating func adoptTints(of other: GlassElementLayers) {
        for tint in other.tints where !tints.contains(where: { $0.color == tint.color }) {
            tint.layer.removeFromSuperlayer()
            tints.append(tint)
        }
        tints.sort(by: Self.isUnder)
    }

    /// The order of the tints' layers. Where two bars of different tints touch, the upper
    /// tint's edge is over the other's, so the order is part of the picture. It follows
    /// from the two colors alone, so the same bars give the same picture whatever was
    /// shown before.
    private static func isUnder(_ one: Tint, _ other: Tint) -> Bool {
        func components(_ color: NSColor) -> [CGFloat] {
            let color = color.usingColorSpace(.sRGB) ?? color
            return [color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent]
        }
        return components(one.color).lexicographicallyPrecedes(components(other.color))
    }

    /// Has the render server draw only the tints in use: each tint is a layer as large as
    /// the glass, and one that no bar has costs as much as one that many have. The layers
    /// keep the order of `tints`.
    func show(tints shown: Set<NSColor>) {
        let layers = tints.filter { shown.contains($0.color) }.map(\.layer)
        // In the order the render server draws them, which for a copy is SwiftUI's.
        let attached = (tintGroup.sublayers ?? []).filter { layer in tints.contains { $0.layer === layer } }
        guard attached.count != layers.count || zip(attached, layers).contains(where: { $0 !== $1 }) else { return }
        for layer in attached { layer.removeFromSuperlayer() }
        // Under the layer that cuts the color to the shape.
        for (index, layer) in layers.enumerated() { tintGroup.insertSublayer(layer, at: UInt32(index)) }
    }

    /// The tints the render server draws, from the lowest layer up.
    var shownTints: [NSColor] {
        (tintGroup.sublayers ?? []).compactMap { layer in tints.first { $0.layer === layer }?.color }
    }

    /// Stretches the glass over a row of bars, in the coordinates of the root's superlayer.
    func place(in bounds: CGRect, row: CGRect) {
        root.frame = bounds
        for (layer, hasOrigin) in sized + tints.map({ ($0.layer, tintHasOrigin) }) {
            layer.bounds = CGRect(origin: hasOrigin ? row.origin : .zero, size: row.size)
            layer.position = CGPoint(x: row.minX + layer.anchorPoint.x * row.width, y: row.minY + layer.anchorPoint.y * row.height)
        }
    }

    /// A new element, to be added to `shapes` or to a tint's `elements`.
    func makeElement() -> CALayer {
        let element = type(of: prototype).init()
        for key in Self.elementKeys { element.setValue(prototype.value(forKey: key), forKey: key) }
        element.cornerCurve = prototype.cornerCurve
        return element
    }

    private static func archivedCopy(of layer: CALayer) -> CALayer? {
        let archiver = NSKeyedArchiver(requiringSecureCoding: false)
        visit(layer) { layer in
            var base: AnyClass = type(of: layer)
            while !NSStringFromClass(base).hasPrefix("CA"), let parent = class_getSuperclass(base) { base = parent }
            if base != type(of: layer) { archiver.setClassName(NSStringFromClass(base), for: type(of: layer)) }
        }
        archiver.encode(layer, forKey: NSKeyedArchiveRootObjectKey)
        guard let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: archiver.encodedData) else { return nil }
        unarchiver.requiresSecureCoding = false
        return unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? CALayer
    }

    private static func first(in layer: CALayer, where matches: (CALayer) -> Bool) -> CALayer? {
        if matches(layer) { return layer }
        for sublayer in layer.sublayers ?? [] {
            if let found = first(in: sublayer, where: matches) { return found }
        }
        return nil
    }

    private static func visit(_ layer: CALayer, _ body: (CALayer) -> Void) {
        body(layer)
        for sublayer in layer.sublayers ?? [] { visit(sublayer, body) }
    }
}
