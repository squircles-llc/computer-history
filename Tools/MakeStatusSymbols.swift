// Makes the menu bar icon's symbols in `Resources/Assets.xcassets` from the system's own
// symbols, as a custom symbol is made from a system one in the SF Symbols app: the same
// outlines, layers and cut-outs, at the weights Ultralight, Regular and Black, from which the
// system makes the others.
//
// Run it from the repository's folder: `xcrun swift Tools/MakeStatusSymbols.swift`
//
// The outlines are read through CoreUI, a private framework, because no public interface
// gives them: a symbol drawn into a PDF is drawn as a bitmap.

import AppKit

// MARK: The symbols

/// The base, and the parts added to it. Each part is taken from a system symbol that has it,
/// with its cut-out. A symbol has one badge at most, as the system's symbols do.
let symbols: [String: (Part) -> [Layer]] = [
    "backward.badge.waveform.fill": { $0.waveform },
    "backward.badge.exclamationmark.fill": { $0.exclamationMark },
    "backward.slash.fill": { $0.slash },
    "backward.badge.exclamationmark.slash.fill": { $0.slash + $0.exclamationMark },
]

/// The parts, placed on the base at one weight.
struct Part {
    let base: Glyph

    init(weight: Int) {
        base = Glyph(named: "backward.fill", weight: weight)
        let box = base.layers[0].path.boundingBoxOfPath
        // The waveform badge of message.badge.waveform.fill, with its cut-out, at
        // `Self.waveformScale` times its size about the base's bottom right corner, so that
        // its offset from the corner grows with it.
        let message = Glyph(named: "message.badge.waveform.fill", weight: weight)
        let corner = message.layers[0].path.boundingBoxOfPath
        var transform = CGAffineTransform(translationX: box.maxX, y: box.maxY)
            .scaledBy(x: Self.waveformScale, y: Self.waveformScale)
            .translatedBy(x: -corner.maxX, y: -corner.maxY)
        let scaled = message.badge.layers.map { Layer(path: $0.path.copy(using: &transform)!, isCutOut: $0.isCutOut, level: $0.level) }
        // Where the badge stands over the second triangle, the cut-out's outline would leave
        // the triangle's top edge as a sliver over the bars. As a system symbol keeps whole the
        // part of a shape a badge leaves, the triangle is cut once, along the left edge of the
        // badge's cut-out, and its tip is kept: the badge moves right until it leaves the tip
        // half of the triangle, overhanging the margin as badges do.
        let triangle = base.layers[0].path.subpaths.map(\.boundingBoxOfPath).max { $0.minX < $1.minX }!
        let shift = max(0, triangle.midX - scaled.filter(\.isCutOut).map(\.path.boundingBoxOfPath.minX).min()!)
        let badge = scaled.moved(x: shift, y: 0)
        let gapLeft = badge.filter(\.isCutOut).map(\.path.boundingBoxOfPath.minX).min()!
        let cut = Layer(
            path: CGPath(rect: CGRect(x: gapLeft, y: box.minY - 1, width: box.maxX + 1 - gapLeft, height: box.height + 2), transform: nil),
            isCutOut: true, level: "primary"
        )
        waveform = [cut] + badge
        // The "!" badge of iphone.badge.exclamationmark. It stands at the top right, where a
        // slash leaves room, as far past the top as it is past the bottom there.
        let mark = Glyph(named: "iphone.badge.exclamationmark", weight: weight).badge
        exclamationMark = mark.layers.moved(
            x: box.maxX + mark.offset.width - mark.layers.ink.maxX,
            y: box.minY - mark.offset.height - mark.layers.ink.minY
        )
        // The slash of video.slash.fill, centred on the base.
        let slash = Array(Glyph(named: "video.slash.fill", weight: weight).layers.dropFirst())
        self.slash = slash.moved(x: box.midX - slash.ink.midX, y: box.midY - slash.ink.midY)
    }

    let waveform: [Layer]
    let exclamationMark: [Layer]
    let slash: [Layer]

    /// The system draws its badges for symbols larger than the menu bar's; at 1.35 times
    /// their size the waveform's bars stand apart at 13 points.
    static let waveformScale: CGFloat = 1.35
}

// MARK: Reading the system's symbols

struct Layer {
    var path: CGPath
    /// Whether the layer clears what is under it rather than drawing: the gap around a badge.
    var isCutOut: Bool
    /// "primary" or "secondary", for hierarchical rendering.
    var level: String
}

/// A system symbol at the small scale, in the coordinates of a symbol template: points at
/// 100 pt, y downward from the baseline.
struct Glyph {
    var layers: [Layer]
    /// The left and right margin lines.
    var margins: (left: CGFloat, right: CGFloat)

    init(named name: String, weight: Int) {
        let lookup = NSSelectorFromString("namedVectorGlyphWithName:scaleFactor:deviceIdiom:layoutDirection:glyphSize:glyphWeight:glyphPointSize:appearanceName:")
        typealias Lookup = @convention(c) (AnyObject, Selector, NSString, CGFloat, Int, Int, Int, Int, CGFloat, NSString?) -> AnyObject?
        let glyph = unsafeBitCast(catalog.method(for: lookup), to: Lookup.self)(catalog, lookup, name as NSString, 1, 0, 0, 1, weight, 100, nil)
        guard let glyph = glyph as? NSObject else { fatalError("The system has no symbol \(name).") }
        let alignment = glyph.rect("alignmentRectUnrounded")
        let content = glyph.rect("contentBoundsUnrounded")
        let baselineOffset = glyph.number("baselineOffsetUnrounded")
        // The outlines have y downward from the top of the alignment rectangle, whose bottom
        // is `baselineOffset` above the baseline.
        var toBaseline = CGAffineTransform(translationX: 0, y: baselineOffset - alignment.height)
        let layers = glyph.value(forKey: "hierarchicalLayers") as? [NSObject] ?? []
        self.layers = layers.map { layer in
            typealias Shape = @convention(c) (AnyObject, Selector) -> Unmanaged<CGPath>?
            let selector = NSSelectorFromString("shape")
            let shape = unsafeBitCast(layer.method(for: selector), to: Shape.self)(layer, selector)?.takeUnretainedValue() ?? CGPath(rect: .zero, transform: nil)
            return Layer(
                path: shape.copy(using: &toBaseline) ?? shape,
                isCutOut: layer.value(forKey: "isEraserLayer") as? Bool ?? false,
                level: (layer.value(forKey: "name") as? String)?.components(separatedBy: ":").last ?? "primary"
            )
        }
        margins = (-alignment.minX, -alignment.minX + content.width)
    }

    /// The layers after the base, and how far the badge stands past the base's bottom
    /// right corner.
    var badge: (layers: [Layer], offset: CGSize) {
        let base = layers[0].path.boundingBoxOfPath, badge = Array(layers.dropFirst())
        return (badge, CGSize(width: badge.ink.maxX - base.maxX, height: badge.ink.maxY - base.maxY))
    }
}

let catalog: NSObject = {
    guard dlopen("/System/Library/PrivateFrameworks/CoreUI.framework/CoreUI", RTLD_NOW) != nil,
          let type = NSClassFromString("CUICatalog") as AnyObject?,
          let bundle = Bundle(path: "/System/Library/CoreServices/CoreGlyphs.bundle"),
          let catalog = type.perform(NSSelectorFromString("defaultUICatalogForBundle:"), with: bundle)?.takeUnretainedValue() as? NSObject
    else { fatalError("The system's symbols cannot be read.") }
    return catalog
}()

extension NSObject {
    func rect(_ key: String) -> CGRect {
        typealias Getter = @convention(c) (AnyObject, Selector) -> CGRect
        let selector = NSSelectorFromString(key)
        return unsafeBitCast(method(for: selector), to: Getter.self)(self, selector)
    }

    func number(_ key: String) -> CGFloat {
        typealias Getter = @convention(c) (AnyObject, Selector) -> CGFloat
        let selector = NSSelectorFromString(key)
        return unsafeBitCast(method(for: selector), to: Getter.self)(self, selector)
    }
}

extension CGPath {
    /// Each closed figure of the path on its own.
    var subpaths: [CGPath] {
        var result: [CGMutablePath] = []
        applyWithBlock { element in
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint: result.append(CGMutablePath()); result[result.count - 1].move(to: points[0])
            case .addLineToPoint: result[result.count - 1].addLine(to: points[0])
            case .addQuadCurveToPoint: result[result.count - 1].addQuadCurve(to: points[1], control: points[0])
            case .addCurveToPoint: result[result.count - 1].addCurve(to: points[2], control1: points[0], control2: points[1])
            case .closeSubpath: result[result.count - 1].closeSubpath()
            @unknown default: break
            }
        }
        return result
    }
}

extension [Layer] {
    /// The bounds of what is drawn, without the cut-outs.
    var ink: CGRect {
        filter { !$0.isCutOut }.map(\.path.boundingBoxOfPath).reduce(CGRect.null) { $0.union($1) }
    }

    func moved(x: CGFloat, y: CGFloat) -> [Layer] {
        var transform = CGAffineTransform(translationX: x, y: y)
        return map { Layer(path: $0.path.copy(using: &transform) ?? $0.path, isCutOut: $0.isCutOut, level: $0.level) }
    }
}

// MARK: Writing the templates

/// Where each weight's symbol stands in a template, and the guides there.
let columns: [(weight: String, number: Int, x: CGFloat)] = [("Ultralight", 1, 559.711), ("Regular", 4, 1449.84), ("Black", 9, 2933.4)]
let baselines: [(scale: String, y: CGFloat)] = [("S", 696), ("M", 1126), ("L", 1556)]
let capHeight: CGFloat = 70.459

func svg(_ path: CGPath) -> String {
    var data = ""
    func point(_ p: CGPoint) -> String { String(format: "%.4f %.4f", p.x, p.y) }
    path.applyWithBlock { element in
        let points = element.pointee.points
        switch element.pointee.type {
        case .moveToPoint: data += "M" + point(points[0])
        case .addLineToPoint: data += "L" + point(points[0])
        case .addQuadCurveToPoint: data += "Q" + point(points[0]) + " " + point(points[1])
        case .addCurveToPoint: data += "C" + point(points[0]) + " " + point(points[1]) + " " + point(points[2])
        case .closeSubpath: data += "Z"
        @unknown default: fatalError("An outline has a part that cannot be written.")
        }
    }
    return data
}

func template(named name: String, parts: (Part) -> [Layer]) -> String {
    let weights = columns.map { column in
        let part = Part(weight: column.number)
        // The base is secondary under a badge, as in the system's badged symbols.
        let base = part.base.layers.map { Layer(path: $0.path, isCutOut: $0.isCutOut, level: "secondary") }
        return (column, base + parts(part), part.base.margins)
    }
    let first = weights[0].1
    var lines = [
        #"<?xml version="1.0" encoding="UTF-8"?>"#,
        #"<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">"#,
        #"<svg version="1.1" xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 3300 2200">"#,
        " <style>",
    ]
    for (prefix, withLevel) in [("monochrome", false), ("multicolor", false), ("hierarchical", true)] {
        for (index, layer) in first.enumerated() {
            let style = layer.isCutOut ? "opacity:0.0;-sfsymbols-clear-behind:true" : ""
            let suffix = prefix == "multicolor" ? ":tintColor" : withLevel ? ":\(layer.level)" : ""
            lines.append(".\(prefix)-\(index)\(suffix) {\(style)}")
        }
    }
    lines += [
        " </style>",
        #" <g id="Notes">"#,
        #"  <text id="template-version" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;text-anchor:end;" transform="matrix(1 0 0 1 3036 1933)">Template v.6.0</text>"#,
        #"  <text id="descriptive-name" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;text-anchor:end;" transform="matrix(1 0 0 1 3036 1969)">\#(name)</text>"#,
        " </g>",
        #" <g id="Guides">"#,
    ]
    for (scale, y) in baselines {
        lines.append(#"  <line id="Baseline-\#(scale)" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="\#(y)" y2="\#(y)"/>"#)
        lines.append(#"  <line id="Capline-\#(scale)" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="\#(y - capHeight)" y2="\#(y - capHeight)"/>"#)
    }
    var symbols: [String] = []
    for (column, layers, margins) in weights {
        precondition(layers.count == first.count && zip(layers, first).allSatisfy { $0.isCutOut == $1.isCutOut })
        // The margin lines centred on the column.
        let left = column.x - (margins.right - margins.left) / 2
        for (side, x) in [("left", left), ("right", left + margins.right - margins.left)] {
            lines.append(#"  <line id="\#(side)-margin-\#(column.weight)-S" style="fill:none;stroke:#00AEEF;stroke-width:0.5;opacity:1.0;" x1="\#(x)" x2="\#(x)" y1="600.785" y2="720.121"/>"#)
        }
        symbols.append(#"  <g id="\#(column.weight)-S" transform="matrix(1 0 0 1 \#(left - margins.left) 696)">"#)
        for (index, layer) in layers.enumerated() {
            symbols.append(#"   <path class="monochrome-\#(index) multicolor-\#(index):tintColor hierarchical-\#(index):\#(layer.level)" d="\#(svg(layer.path))"/>"#)
        }
        symbols.append("  </g>")
    }
    lines += [" </g>", #" <g id="Symbols">"#] + symbols + [" </g>", "</svg>", ""]
    return lines.joined(separator: "\n")
}

let catalogFolder = URL(filePath: "Resources/Assets.xcassets", directoryHint: .isDirectory)
guard FileManager.default.fileExists(atPath: catalogFolder.path(percentEncoded: false)) else {
    fatalError("Run this from the repository's folder.")
}
for (name, parts) in symbols.sorted(by: { $0.key < $1.key }) {
    let folder = catalogFolder.appending(path: "\(name).symbolset", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try template(named: name, parts: parts).write(to: folder.appending(path: "\(name).svg"), atomically: true, encoding: .utf8)
    let contents = #"{"info":{"author":"xcode","version":1},"symbols":[{"filename":"\#(name).svg","idiom":"universal"}]}"#
    try (contents + "\n").write(to: folder.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
    print("Wrote \(name)")
}
