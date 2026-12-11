// Makes the app's own symbols in `Resources/Assets.xcassets` from the system's own symbols,
// as a custom symbol is made from a system one in the SF Symbols app: the same outlines,
// layers and cut-outs, at the weights Ultralight, Regular and Black, from which the system
// makes the others.
//
// Run it from the repository's folder: `xcrun swift Scripts/MakeSymbols.swift`
//
// The outlines are read through CoreUI, a private framework, because no public interface
// gives them: a symbol drawn into a PDF is drawn as a bitmap.

import AppKit

// MARK: The symbols

/// Each symbol, by what draws it at one weight.
///
/// The menu bar icon's states are the base and the parts added to it. Each part is taken from
/// a system symbol that has it, with its cut-out. With sound recorded and something needing
/// the user, both badges show: the "!" stands clear of the waveform's bars.
let symbols: [String: (Parts) -> Drawing] = [
    "backward.fill": { $0.status.drawing(adding: []) },
    "backward.badge.waveform.fill": { $0.status.drawing(adding: $0.status.waveform) },
    "backward.badge.exclamationmark.fill": { $0.status.drawing(adding: $0.status.exclamationMark) },
    "backward.badge.waveform.badge.exclamationmark.fill": {
        $0.status.drawing(adding: $0.status.waveform + $0.status.exclamationMarkBesideWaveform)
    },
    "backward.slash.fill": { $0.status.drawing(adding: $0.status.slash) },
    "backward.badge.exclamationmark.slash.fill": { $0.status.drawing(adding: $0.status.slash + $0.status.exclamationMark) },
    "marker": { $0.marker.drawing(adding: []) },
    "marker.badge.plus": { $0.marker.drawing(adding: [$0.marker.plus]) },
    "marker.badge.minus": { $0.marker.drawing(adding: [$0.marker.minus]) },
]

/// What the symbols are made of, at one weight.
struct Parts {
    let status: StatusParts
    let marker: MarkerParts

    init(weight: Int) {
        status = StatusParts(weight: weight)
        marker = MarkerParts(weight: weight)
    }
}

/// What a template holds for one weight: the layers, in order, and the margin lines.
struct Drawing {
    var layers: [Layer]
    var margins: (left: CGFloat, right: CGFloat)
}

// MARK: The marker

/// The marker's parts at one weight: the ticks of `lines.measurement.horizontal.aligned.bottom`
/// with the middle one taller, standing out as a marked tick does on the timeline, and the
/// plus and minus of `minus.plus.lines.measurement.horizontal.aligned.bottom`.
struct MarkerParts {
    let ticks: Glyph
    /// The four other ticks, secondary.
    let otherTicks: Layer
    /// The middle tick, primary: as much taller than the tall ticks as they are taller than
    /// the short ones.
    let middleTick: Layer
    let plus: Layer
    let minus: Layer

    init(weight: Int) {
        ticks = Glyph(named: "lines.measurement.horizontal.aligned.bottom", weight: weight)
        let parts = ticks.layers.flatMap { $0.path.figures }.sorted { $0.boundingBoxOfPath.midX < $1.boundingBoxOfPath.midX }
        precondition(parts.count == 5, "The ticks are five.")
        let boxes = parts.map(\.boundingBoxOfPath)
        // y is downward: the top of a figure is its smallest y.
        let rise = boxes[0].height - boxes[1].height
        let middle = parts[2].movingPoints(above: boxes[2].midY, by: -rise)
        let others = CGMutablePath()
        for (index, part) in parts.enumerated() where index != 2 { others.addPath(part) }
        otherTicks = Layer(path: others, isCutOut: false, level: "secondary")
        middleTick = Layer(path: middle, isCutOut: false, level: "primary")
        // The signs stand at their height in the system's symbol, beside the middle tick by the
        // gap between two ticks, over the short tick and clear of the tall one at the right.
        let signs = Glyph(named: "minus.plus.lines.measurement.horizontal.aligned.bottom", weight: weight)
        let figures = signs.layers.filter { $0.level == "primary" }.flatMap { $0.path.figures }
        precondition(figures.count == 2, "The signs are a plus and a minus.")
        let gap = boxes[1].minX - boxes[0].maxX
        func beside(_ sign: CGPath) -> Layer {
            let box = sign.boundingBoxOfPath
            var transform = CGAffineTransform(translationX: boxes[2].maxX + gap + box.width / 2 - box.midX, y: 0)
            return Layer(path: sign.copy(using: &transform)!, isCutOut: false, level: "primary")
        }
        let byHeight = figures.sorted { $0.boundingBoxOfPath.height < $1.boundingBoxOfPath.height }
        minus = beside(byHeight[0])
        plus = beside(byHeight[1])
    }

    /// The marker with the parts added, on the margins of the ticks, so that a badge does not
    /// move the ticks.
    func drawing(adding added: [Layer]) -> Drawing {
        Drawing(layers: [otherTicks, middleTick] + added, margins: ticks.margins)
    }
}

extension CGPath {
    /// The closed figures the path is made of, each as a path of its own.
    var figures: [CGPath] {
        var figures: [CGMutablePath] = []
        applyWithBlock { element in
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint:
                figures.append(CGMutablePath())
                figures[figures.count - 1].move(to: points[0])
            case .addLineToPoint: figures[figures.count - 1].addLine(to: points[0])
            case .addQuadCurveToPoint: figures[figures.count - 1].addQuadCurve(to: points[1], control: points[0])
            case .addCurveToPoint: figures[figures.count - 1].addCurve(to: points[2], control1: points[0], control2: points[1])
            case .closeSubpath: figures[figures.count - 1].closeSubpath()
            @unknown default: fatalError("An outline has a part that cannot be read.")
            }
        }
        return figures
    }

    /// The path with every point above `y` moved by `offset` up and down, and the rest left:
    /// a rounded bar made longer at one end keeps the round of that end.
    func movingPoints(above y: CGFloat, by offset: CGFloat) -> CGPath {
        let moved = CGMutablePath()
        func move(_ point: CGPoint) -> CGPoint { point.y < y ? CGPoint(x: point.x, y: point.y + offset) : point }
        applyWithBlock { element in
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint: moved.move(to: move(points[0]))
            case .addLineToPoint: moved.addLine(to: move(points[0]))
            case .addQuadCurveToPoint: moved.addQuadCurve(to: move(points[1]), control: move(points[0]))
            case .addCurveToPoint: moved.addCurve(to: move(points[2]), control1: move(points[0]), control2: move(points[1]))
            case .closeSubpath: moved.closeSubpath()
            @unknown default: fatalError("An outline has a part that cannot be read.")
            }
        }
        return moved
    }
}

// MARK: The menu bar icon

/// The menu bar icon's parts, placed on the base at one weight.
struct StatusParts {
    let base: Glyph

    init(weight: Int) {
        base = Glyph(named: "backward.fill", weight: weight)
        let drawn = systemGlyph(named: "backward.fill", weight: weight, scale: .medium, pointSize: 13).rect("alignmentRectUnrounded")
        pointsPerUnit = drawn.width / base.layers.ink.width
        let box = base.layers[0].path.boundingBoxOfPath
        // The waveform badge of message.badge.waveform.fill: its bars at `Self.waveformScale`
        // times their size about the base's bottom right corner, so that their offset from the
        // corner grows with them, and its cut-out around them as wide as the system's, not
        // scaled with them.
        let message = Glyph(named: "message.badge.waveform.fill", weight: weight)
        let corner = message.layers[0].path.boundingBoxOfPath
        var transform = CGAffineTransform(translationX: box.maxX, y: box.maxY)
            .scaledBy(x: Self.waveformScale, y: Self.waveformScale)
            .translatedBy(x: -corner.maxX, y: -corner.maxY)
        let bars = message.badge.layers.filter { !$0.isCutOut }.map { Layer(path: $0.path.copy(using: &transform)!, isCutOut: false, level: $0.level) }
        let gap = message.badge.layers.ink.minX - message.badge.layers.first(where: \.isCutOut)!.path.boundingBoxOfPath.minX
        // The system's cut-out is each bar's outline grown by the gap, joined; here each grown
        // outline is a figure of one layer, which fills as their union.
        let cutOut = CGMutablePath()
        for bar in bars {
            let grown = bar.path.boundingBoxOfPath.insetBy(dx: -gap, dy: -gap)
            cutOut.addRoundedRect(in: grown, cornerWidth: grown.width / 2, cornerHeight: grown.width / 2)
        }
        let badge = [Layer(path: cutOut, isCutOut: true, level: "primary")] + bars
        // The middle of the bars stands on the base's right edge.
        waveform = badge.moved(x: box.maxX - badge.filter { !$0.isCutOut }.ink.midX, y: 0)
        // The "!" badge of iphone.badge.exclamationmark. It stands at the top right, where a
        // slash leaves room, as far past the top as it is past the bottom there.
        let mark = Glyph(named: "iphone.badge.exclamationmark", weight: weight).badge
        exclamationMark = mark.layers.moved(
            x: box.maxX + mark.offset.width - mark.layers.ink.maxX,
            y: box.minY - mark.offset.height - mark.layers.ink.minY
        )
        // With the waveform, the "!" moves right, at the same height, until its cut-out leaves
        // every bar whole: over the waveform's shorter bars at its right end. No system
        // symbol has two badges, so this is the app's own composition of the system's parts.
        let allBars = CGMutablePath()
        for bar in waveform where !bar.isCutOut { allBars.addPath(bar.path) }
        var markShift: CGFloat = 0
        while removedShare(of: allBars, by: [exclamationMark.moved(x: markShift, y: 0)[0].path]) > 0 { markShift += 0.5 }
        exclamationMarkBesideWaveform = exclamationMark.moved(x: markShift, y: 0)
        // The slash of video.slash.fill, centred on the base.
        let slash = Array(Glyph(named: "video.slash.fill", weight: weight).layers.dropFirst())
        self.slash = slash.moved(x: box.midX - slash.ink.midX, y: box.midY - slash.ink.midY)
    }

    /// The base with the parts added.
    func drawing(adding added: [Layer]) -> Drawing {
        // The base is secondary under a badge, as in the system's badged symbols.
        let base = base.layers.map { Layer(path: $0.path, isCutOut: $0.isCutOut, level: added.isEmpty ? "primary" : "secondary") }
        // Every symbol spans the bounds of them all, marked by a cut-out of two specks at
        // their corners with nothing under it to clear, so that every state's image has one
        // size and the base one place in it, to the pixel.
        let speck: CGFloat = 0.01
        let corners = CGMutablePath()
        corners.addRect(CGRect(x: canvas.minX, y: canvas.minY, width: speck, height: speck))
        corners.addRect(CGRect(x: canvas.maxX - speck, y: canvas.maxY - speck, width: speck, height: speck))
        return Drawing(layers: [Layer(path: corners, isCutOut: true, level: "primary")] + base + added, margins: self.base.margins)
    }

    let waveform: [Layer]
    let exclamationMark: [Layer]
    let exclamationMarkBesideWaveform: [Layer]

    /// The bounds of every symbol made from the parts, cut-outs included, so that every state
    /// has one canvas and the base one place in it.
    ///
    /// The menu bar centres the image in the item. Across, the canvas is centred on the mean
    /// of the optical centres (see `massCentre`) of the states shown most, the plain base and
    /// the base with the waveform, and is just wide enough for every part. AppKit gives a
    /// symbol's image a whole number of points across, so the width is made a whole number
    /// of points at the size the menu bar draws it, and nothing is rounded.
    /// Up and down, the canvas is as far from the base's centre on each side as on the other.
    var canvas: CGRect {
        let all = (base.layers + waveform + exclamationMark + exclamationMarkBesideWaveform + slash)
            .map(\.path.boundingBoxOfPath).reduce(CGRect.null) { $0.union($1) }
        let middle = [base.layers, base.layers + waveform].map { massCentre(of: $0).x }.reduce(0, +) / 2
        let width = (2 * max(middle - all.minX, all.maxX - middle) * pointsPerUnit).rounded(.up) / pointsPerUnit
        let middleY = base.layers.ink.midY
        let half = max(all.maxY - middleY, middleY - all.minY)
        return CGRect(x: middle - width / 2, y: middleY - half, width: width, height: 2 * half)
    }

    /// The menu bar's size of the symbol, in points per unit of the template: `StatusIcon`
    /// draws it at 13 points, at the medium scale, which is larger than the template's small one.
    let pointsPerUnit: CGFloat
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
        let glyph = systemGlyph(named: name, weight: weight, scale: .small, pointSize: 100)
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

enum SymbolScale: Int { case small = 1, medium = 2 }

/// A system symbol as CoreUI gives it: its outlines and measures at one scale, weight and size.
func systemGlyph(named name: String, weight: Int, scale: SymbolScale, pointSize: CGFloat) -> NSObject {
    let lookup = NSSelectorFromString("namedVectorGlyphWithName:scaleFactor:deviceIdiom:layoutDirection:glyphSize:glyphWeight:glyphPointSize:appearanceName:")
    typealias Lookup = @convention(c) (AnyObject, Selector, NSString, CGFloat, Int, Int, Int, Int, CGFloat, NSString?) -> AnyObject?
    let glyph = unsafeBitCast(catalog.method(for: lookup), to: Lookup.self)(catalog, lookup, name as NSString, 1, 0, 0, scale.rawValue, weight, pointSize, nil)
    guard let glyph = glyph as? NSObject else { fatalError("The system has no symbol \(name).") }
    return glyph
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

/// The share of a figure's area that cut-outs take, measured on a grid of a quarter of a unit.
func removedShare(of figure: CGPath, by cutOuts: [CGPath]) -> CGFloat {
    let box = figure.boundingBoxOfPath.insetBy(dx: -1, dy: -1), scale: CGFloat = 4
    let width = Int(box.width * scale), height = Int(box.height * scale)
    func area(cut: Bool) -> Int {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -box.minX, y: -box.minY)
        context.setFillColor(gray: 1, alpha: 1)
        context.addPath(figure)
        context.fillPath()
        if cut {
            context.setFillColor(gray: 0, alpha: 1)
            for path in cutOuts { context.addPath(path) }
            context.fillPath()
        }
        let pixels = UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: width * height)
        return pixels.reduce(0) { $0 + Int($1 >> 7) }
    }
    return 1 - CGFloat(area(cut: true)) / CGFloat(area(cut: false))
}

/// The optical centre of what the layers draw: the centre of the blob they become when
/// blurred, which is to be centred in its container. It is the mean position of what they
/// draw, cut-outs cleared, weighted by how much each spot is covered: a Gaussian blur moves
/// no image's centre of mass, so the centre is found on the sharp outlines, on a grid of a
/// quarter of a unit.
func massCentre(of layers: [Layer]) -> CGPoint {
    let box = layers.ink.insetBy(dx: -1, dy: -1), scale: CGFloat = 4
    let width = Int(box.width * scale), height = Int(box.height * scale)
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
    )!
    context.scaleBy(x: scale, y: scale)
    context.translateBy(x: -box.minX, y: -box.minY)
    // In order, as the symbol is drawn: a cut-out clears what the layers before it drew.
    for layer in layers {
        context.setFillColor(gray: layer.isCutOut ? 0 : 1, alpha: 1)
        context.addPath(layer.path)
        context.fillPath()
    }
    let pixels = UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: width * height)
    var mass: CGFloat = 0, sum = CGPoint.zero
    for row in 0..<height {
        for column in 0..<width {
            let coverage = CGFloat(pixels[row * width + column])
            mass += coverage
            sum.x += coverage * (CGFloat(column) + 0.5)
            // A bitmap context's first row is its top: its largest y.
            sum.y += coverage * (CGFloat(height - row) - 0.5)
        }
    }
    return CGPoint(x: box.minX + sum.x / mass / scale, y: box.minY + sum.y / mass / scale)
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

func template(named name: String, drawings: [Int: Drawing]) -> String {
    let weights = columns.map { column in
        let drawing = drawings[column.number]!
        return (column, drawing.layers, drawing.margins)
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
let parts = Dictionary(uniqueKeysWithValues: columns.map { ($0.number, Parts(weight: $0.number)) })
for (name, draw) in symbols.sorted(by: { $0.key < $1.key }) {
    let folder = catalogFolder.appending(path: "\(name).symbolset", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try template(named: name, drawings: parts.mapValues(draw)).write(to: folder.appending(path: "\(name).svg"), atomically: true, encoding: .utf8)
    let contents = #"{"info":{"author":"xcode","version":1},"symbols":[{"filename":"\#(name).svg","idiom":"universal"}]}"#
    try (contents + "\n").write(to: folder.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
    print("Wrote \(name)")
}
