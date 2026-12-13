import AppKit
import Testing
@testable import App

/// The button made as the overlay makes its Highlight Text toggle.
@MainActor struct ProgressButtonTests {
    private func makeButton(isOn: Bool) -> ProgressButton {
        let button = ProgressButton.glass(symbol: NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: nil), label: "Highlight Text", shape: .circle, target: nil, action: nil)
        button.setButtonType(.pushOnPushOff)
        button.state = isOn ? .on : .off
        button.tintProminence = isOn ? .primary : .automatic
        return button
    }

    private func indicator(of button: ProgressButton) throws -> NSProgressIndicator {
        try #require(button.subviews.compactMap { $0 as? NSProgressIndicator }.first)
    }

    @Test func theIndicatorStandsInPlaceOfTheImageWhileSomethingIsOnItsWay() throws {
        let button = makeButton(isOn: true)
        let symbol = try #require(button.image)
        let size = button.fittingSize
        let indicator = try indicator(of: button)
        #expect(indicator.style == .spinning && indicator.isIndeterminate && indicator.controlSize == .small)
        #expect(!button.isShowingProgress)
        #expect(button.accessibilityValueDescription() == nil)

        button.showsProgress = true
        #expect(button.isShowingProgress)
        // The image that stands in draws nothing and is as large, so the button keeps its size.
        #expect(button.image !== symbol)
        #expect(button.image?.size == symbol.size)
        #expect(button.fittingSize == size)
        #expect(button.accessibilityLabel() == "Highlight Text")
        #expect(button.accessibilityValueDescription() == "Loading…")
        // The indicator fits the image's box and lies on its middle.
        button.frame = NSRect(origin: .zero, size: size)
        button.layoutSubtreeIfNeeded()
        #expect(indicator.frame.width <= symbol.size.width + 2 && indicator.frame.height <= symbol.size.height + 2)
        #expect(abs(indicator.frame.midX - button.bounds.midX) <= 0.5 && abs(indicator.frame.midY - button.bounds.midY) <= 0.5)

        button.showsProgress = false
        #expect(!button.isShowingProgress)
        #expect(button.image === symbol)
        #expect(button.accessibilityValueDescription() == nil)
    }

    @Test func aButtonThatCannotBeUsedShowsItsImage() throws {
        let button = makeButton(isOn: true)
        let symbol = try #require(button.image)
        button.showsProgress = true
        button.isEnabled = false
        #expect(!button.isShowingProgress)
        #expect(button.image === symbol)
        button.isEnabled = true
        #expect(button.isShowingProgress)
    }

    /// A press anywhere on the button, the indicator included, is the button's.
    @Test func thePressOnTheIndicatorIsTheButtons() throws {
        final class Target: NSObject {
            var count = 0
            @objc func act() { count += 1 }
        }
        let target = Target()
        let button = makeButton(isOn: true)
        button.target = target
        button.action = #selector(Target.act)
        button.frame = NSRect(origin: .zero, size: button.fittingSize)
        button.showsProgress = true
        button.layoutSubtreeIfNeeded()
        #expect(button.hitTest(NSPoint(x: button.bounds.midX, y: button.bounds.midY)) === button)
        button.performClick(nil)
        #expect(target.count == 1)
        #expect(button.state == .off)
    }

    /// The indicator is drawn as content on the accent fill is, black or white by the accent,
    /// in a light and in a dark button.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua]) func theIndicatorHasTheColourOfContentOnTheAccent(appearance: NSAppearance.Name) throws {
        let button = makeButton(isOn: true)
        button.appearance = NSAppearance(named: appearance)
        button.frame = NSRect(origin: .zero, size: button.fittingSize)
        button.showsProgress = true
        button.layoutSubtreeIfNeeded()
        let indicator = try indicator(of: button)
        let bitmap = try #require(indicator.bitmapImageRepForCachingDisplay(in: indicator.bounds))
        indicator.cacheDisplay(in: indicator.bounds, to: bitmap)
        var ink = 0.0, light = 0.0
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.05 else { continue }
                ink += color.alphaComponent
                light += color.alphaComponent * min(color.redComponent, color.greenComponent, color.blueComponent)
            }
        }
        #expect(ink > 10, "the indicator drew something")
        if AccentContent.isDark(in: try #require(NSAppearance(named: appearance))) {
            #expect(light / ink < 0.02, "the indicator's colour is \(light / ink) of white")
        } else {
            #expect(light / ink > 0.98, "the indicator's colour is \(light / ink) of white")
        }
    }

    /// With `TEST_RUNNER_PREVIEW_DIRECTORY`, writes the button off, on, and on with its
    /// indicator, in the light and the dark appearance, as `button-states.png`.
    @Test func renderPreviews() throws {
        guard PreviewImage.directory != nil else { return }
        let row = NSStackView()
        row.spacing = 16
        row.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for (isOn, showsProgress) in [(false, false), (true, false), (true, true)] {
                let button = makeButton(isOn: isOn)
                button.appearance = NSAppearance(named: appearance)
                button.showsProgress = showsProgress
                row.addArrangedSubview(button)
            }
        }
        // A window that is never shown draws its controls as an inactive window does, without
        // the accent colour; this one says it is the key window.
        final class KeyWindow: NSWindow {
            override var isKeyWindow: Bool { true }
            override var isMainWindow: Bool { true }
        }
        let window = KeyWindow(contentRect: NSRect(origin: .zero, size: row.fittingSize), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = row
        defer {
            window.contentView = NSView()
            window.close()
        }
        row.wantsLayer = true
        row.layer?.backgroundColor = NSColor.gray.cgColor
        window.layoutIfNeeded()
        window.displayIfNeeded()
        // The layers as they are, at 2 pixels a point: a glass button draws its fill in layers.
        // The fill of a button that is on is a white layer that the window server colours
        // through the layer's colour matrix, which a render in this process leaves out: here
        // the layer's own matrix is applied to its colour.
        func colourFills(of layer: CALayer) {
            if let background = layer.backgroundColor, let components = background.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components, components.count == 4,
               let filter = (layer.filters ?? []).compactMap({ $0 as? NSObject }).first(where: { $0.value(forKey: "name") as? String == "vibrantColorMatrix" }),
               let value = filter.value(forKey: "inputColorMatrix") as? NSValue {
                var matrix = [Float](repeating: 0, count: 20)
                value.getValue(&matrix, size: MemoryLayout<Float>.size * 20)
                let input = components.map { Float($0) } + [1]
                let output = (0..<4).map { row in (0..<5).reduce(Float(0)) { $0 + matrix[row * 5 + $1] * input[$1] } }
                layer.backgroundColor = CGColor(srgbRed: CGFloat(output[0]), green: CGFloat(output[1]), blue: CGFloat(output[2]), alpha: CGFloat(output[3]))
            }
            layer.sublayers?.forEach(colourFills)
        }
        colourFills(of: try #require(row.layer))
        let context = try #require(CGContext(
            data: nil, width: Int(row.bounds.width) * 2, height: Int(row.bounds.height) * 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.scaleBy(x: 2, y: 2)
        try #require(row.layer).render(in: context)
        let image = NSBitmapImageRep(cgImage: try #require(context.makeImage()))
        try image.representation(using: .png, properties: [:])?.write(to: try #require(PreviewImage.directory).appending(path: "button-states.png"))
    }
}
