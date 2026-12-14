import AppKit
import Testing
@testable import App

@MainActor @Suite struct PauseViewTests {
    private func picture(_ color: NSColor) -> CGImage {
        let context = CGContext(
            data: nil, width: 1600, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 1600, height: 1000))
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 200, y: 150, width: 900, height: 600))
        return context.makeImage()!
    }

    /// The blurred picture of a frame is small and keeps the frame's shape.
    @Test func theBlurredPictureIsSmall() throws {
        let blurred = try #require(PauseView.blurred(picture(.systemBlue)))
        #expect(blurred.width == 480 && blurred.height == 300)
    }

    @Test func aStopDoesNotDivideTheScreenBreaksCaption() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let marker = start + 35_040
        let layout = TimelineLayout(windows: [], recorded: [start...start, marker...marker], now: start + 35_640)
        let view = PauseView(frame: NSRect(x: 0, y: 0, width: 900, height: 600), motion: .test)
        let caption = try #require(view.subviews.first?.subviews.compactMap { $0 as? NSStackView }.first)
        for cinema in [false, true] {
            view.configureTheater(enabled: cinema, controlsInset: 120, animated: false)
            for offset in [35_020.0, 35_040, 35_060] {
                let gap = try #require(layout.screenGap(containing: offset))
                #expect(layout.hasRecording(at: offset) == (offset == 35_040))
                view.show(before: nil, after: nil, duration: gap.upperBound - gap.lowerBound)
                let labels = caption.arrangedSubviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }
                #expect(labels.map(\.stringValue) == ["No Screen Recording", "9 hours, 54 minutes"])
            }
        }
    }

    /// The caption is part of the pause's screen: in Cinema Mode it is smaller by as much
    /// as the screen is, and it stays in the middle of it.
    @Test func theCaptionScalesWithThePausesScreen() throws {
        let view = PauseView(frame: NSRect(x: 0, y: 0, width: 900, height: 600), motion: .test)
        view.show(before: nil, after: nil, duration: 300)
        let screen = try #require(view.subviews.first)
        let caption = try #require(screen.subviews.compactMap { $0 as? NSStackView }.first)
        view.layoutSubtreeIfNeeded()
        let natural = caption.frame.size
        #expect(natural.width > 100 && natural.height > 20)
        #expect(caption.convert(caption.bounds, to: view).size == natural)
        view.configureTheater(enabled: true, controlsInset: 120, animated: false)
        for width in [900, 1280] {
            view.setFrameSize(CGSize(width: width, height: 600))
            view.layoutSubtreeIfNeeded()
            let scale = screen.frame.width / view.bounds.width
            #expect(scale < 0.95)
            #expect(abs(screen.frame.height / view.bounds.height - scale) < 0.001)
            #expect(screen.frame.minY > 120)
            #expect(screen.frame.midX == view.bounds.midX)
            // Its frame is aligned to pixels, which are a different size in the smaller screen.
            #expect(abs(caption.frame.width - natural.width) < 1.5 && abs(caption.frame.height - natural.height) < 1.5)
            let shown = caption.convert(caption.bounds, to: view)
            #expect(abs(shown.width - caption.frame.width * scale) < 0.01)
            #expect(abs(shown.height - caption.frame.height * scale) < 0.01)
            #expect(abs(shown.midX - screen.frame.midX) < 1)
            #expect(abs(shown.midY - screen.frame.midY) < 1)
        }
        view.configureTheater(enabled: false, controlsInset: 120, animated: false)
        view.layoutSubtreeIfNeeded()
        #expect(screen.frame == view.bounds)
        #expect(caption.convert(caption.bounds, to: view).size == natural)
    }

    /// The caption's frame always fits its lines, from the start and at each change, with
    /// no layout pass in between: its stack is laid out in that frame, and one too low
    /// for the lines gives constraints that cannot be satisfied.
    @Test func theCaptionsFrameFitsItsLinesAtOnce() throws {
        let view = PauseView(frame: NSRect(x: 0, y: 0, width: 900, height: 600), motion: .test)
        let caption = try #require(view.subviews.first?.subviews.compactMap { $0 as? NSStackView }.first)
        func fits() -> Bool {
            abs(caption.frame.width - caption.fittingSize.width) < 1 && abs(caption.frame.height - caption.fittingSize.height) < 1
        }
        #expect(caption.frame.height > 10 && fits())
        view.show(title: "Cannot Show This Recording", before: nil, after: nil)
        let oneLine = caption.frame.height
        #expect(oneLine > 10 && fits())
        view.show(title: "Cannot Show This Recording", detail: "The file is missing.", before: nil, after: nil)
        #expect(caption.frame.height > oneLine + 10 && fits())
        view.show(before: nil, after: nil, duration: 0)
        #expect(abs(caption.frame.height - oneLine) < 1 && fits())
        view.show(before: nil, after: nil, duration: 3600)
        #expect(caption.frame.height > oneLine + 10 && fits())
    }

    @Test func theFloorFollowsTheBlendDriftAndDimmingAcrossAPause() throws {
        let view = PauseView(frame: NSRect(x: 0, y: 0, width: 900, height: 600), motion: .test)
        let before = try #require(PauseView.blurred(picture(.systemBlue)))
        let after = try #require(PauseView.blurred(picture(.systemOrange)))
        view.show(before: before, after: after, duration: 3600)
        view.configureTheater(enabled: true, controlsInset: 120, animated: false)
        view.layoutSubtreeIfNeeded()
        let screen = try #require(view.subviews.first)
        let pictures = try #require(screen.layer?.sublayers?.filter { $0.delegate == nil })
        let room = try #require(view.layer?.sublayers?.first)
        let floor = try #require(room.sublayers?.first { $0.transform.m22 == -1 && $0.transform.m24 == 0 })
        let source = try #require(floor.sublayers?.first)
        let overlay = try #require(source.sublayers?.first)
        #expect((source.contents as AnyObject?) === before)
        #expect((overlay.contents as AnyObject?) === after)
        #expect(!room.isHidden)
        #expect(floor.filters?.count == 1)
        #expect(source.contentsRect.minY == 0)
        let strength = floor.opacity / (1 - pictures[2].opacity)
        #expect(strength > 0)
        for progress in [0.25, 0.5, 1.0, 0.0] {
            view.progress = progress
            view.setFrameSize(CGSize(width: 1280, height: 800))
            view.layoutSubtreeIfNeeded()
            #expect(overlay.frame == source.bounds)
            #expect(source.frame.minX > 0)
            #expect(source.frame.maxX < floor.bounds.maxX)
            #expect(source.frame.midX == floor.bounds.midX)
            #expect(overlay.opacity == pictures[1].opacity)
            #expect(abs(floor.opacity - strength * (1 - pictures[2].opacity)) < 0.0001)
            for (strip, picture) in [(source, pictures[0]), (overlay, pictures[1])] {
                let edge = picture.frame.minY + strip.contentsRect.minY * picture.frame.height
                #expect(abs(edge) < 0.001)
                // The pictures are laid out in the screen's own space, which is shown smaller.
                let shown = picture.frame.width * screen.frame.width / screen.bounds.width
                #expect(abs(strip.contentsRect.width * shown - source.bounds.width) < 0.001)
            }
        }
        view.show(before: nil, after: nil, duration: 600)
        #expect(room.isHidden)
        #expect(source.contents == nil && overlay.contents == nil)
    }

    @Test func aNoticeReflectsOnlyAvailablePicturesAndKeepsThemStillWithReduceMotion() throws {
        let motion = Motion(run: Motion.test.run, reducesMotion: { true })
        let view = PauseView(frame: NSRect(x: 0, y: 0, width: 900, height: 600), motion: motion)
        view.configureTheater(enabled: true, controlsInset: 120, animated: false)
        let image = try #require(PauseView.blurred(picture(.systemTeal)))
        view.show(title: "Notice", before: nil, after: image)
        view.layoutSubtreeIfNeeded()
        let room = try #require(view.layer?.sublayers?.first)
        #expect(!room.isHidden)
        let reflection = try #require(room.sublayers?.first { $0.mask != nil })
        let source = try #require(reflection.sublayers?.first)
        let overlay = try #require(source.sublayers?.first)
        #expect(source.contents == nil)
        #expect((overlay.contents as AnyObject?) === image)
        #expect(overlay.opacity == 0.5)
        #expect(overlay.contentsRect == source.contentsRect)
        #expect(overlay.contentsRect.width == 1)
        view.show(title: "Notice", before: nil, after: nil)
        #expect(room.isHidden)
        #expect(overlay.contents == nil)
    }

    @Test func switchingBackDuringAnExitKeepsTheSamePauseReflection() throws {
        let view = PauseView(frame: NSRect(x: 0, y: 0, width: 900, height: 600), motion: .test)
        let image = try #require(PauseView.blurred(picture(.systemOrange)))
        view.show(before: image, after: image, duration: 600)
        let layer = try #require(view.layer)
        let count = layer.sublayers?.count
        let background = layer.backgroundColor
        view.configureTheater(enabled: true, controlsInset: 120, animated: true)
        let room = try #require(layer.sublayers?.first)
        let move = try #require(layer.animation(forKey: "theater"))
        #expect(room.animation(forKey: "light")?.duration == move.duration)
        view.configureTheater(enabled: false, controlsInset: 120, animated: true)
        view.layoutSubtreeIfNeeded()
        #expect(room.opacity == 0)
        #expect(layer.backgroundColor == NSColor.black.cgColor)
        let reflection = try #require(room.sublayers?.first { $0.mask != nil })
        #expect(reflection.frame.maxY < view.bounds.minY)
        #expect(reflection.mask?.frame == reflection.bounds)
        view.configureTheater(enabled: true, controlsInset: 120, animated: true)
        #expect(room.opacity == 1)
        #expect(layer.sublayers?.first === room)
        view.configureTheater(enabled: false, controlsInset: 120, animated: false)
        #expect(layer.sublayers?.count == count)
        #expect(layer.animation(forKey: "theater") == nil)
        #expect(room.superlayer == nil)
        #expect(layer.backgroundColor == background)
    }

    /// The pictures cover the whole view wherever the playhead is when the view is laid out.
    @Test func thePicturesCoverTheViewAtAnyProgress() throws {
        let view = PauseView(frame: NSRect(x: 0, y: 0, width: 400, height: 250), motion: .test)
        for progress in [0.9, 0.1, 0.5] {
            view.progress = progress
            view.setFrameSize(NSSize(width: 800, height: 500))
            view.layoutSubtreeIfNeeded()
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            let pictures = try #require(view.subviews.first?.layer?.sublayers)
            #expect(pictures.count == 3)
            for picture in pictures {
                #expect(picture.frame.minX <= 0 && picture.frame.minY <= 0 && picture.frame.maxX >= 800 && picture.frame.maxY >= 500)
            }
        }
    }

    /// The buttons to the previous and next screen recording are round, stand at the two
    /// sides of the caption on its center line, and show only where there is a picture.
    @Test func theStepButtonsStandBesideTheCaption() throws {
        let view = PauseView(frame: NSRect(x: 0, y: 0, width: 900, height: 600), motion: .test)
        view.show(before: nil, after: nil, duration: 1_260)
        let screen = try #require(view.subviews.first)
        let caption = try #require(screen.subviews.compactMap { $0 as? NSStackView }.first)
        let buttons = screen.subviews.compactMap { $0 as? NSButton }
        #expect(buttons.map(\.toolTip) == ["Previous Screen Recording", "Next Screen Recording"])
        #expect(buttons.map(\.isHidden) == [true, true])
        view.showJumps(previous: true, next: false)
        view.layoutSubtreeIfNeeded()
        #expect(buttons.map(\.isHidden) == [false, true])
        for button in buttons {
            // Its frame makes it square; a constraint for that would go against the frame.
            #expect(!button.constraints.contains { $0.firstAttribute == .width && $0.secondAttribute == .height })
            #expect(button.frame.width == button.frame.height && button.frame.width > 0)
            #expect(abs(button.frame.midY - caption.frame.midY) <= 0.5)
        }
        #expect(abs(caption.frame.midX - 450) <= 0.5)
        #expect(buttons[0].frame.maxX < caption.frame.minX && buttons[1].frame.minX > caption.frame.maxX)
        #expect(abs((caption.frame.minX - buttons[0].frame.maxX) - (buttons[1].frame.minX - caption.frame.maxX)) <= 0.5)
    }

    /// With `TEST_RUNNER_PREVIEW_DIRECTORY`, writes pictures at three points in a pause.
    @Test func preview() throws {
        guard let directory = PreviewImage.directory else { return }
        let view = PauseView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), motion: .test)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView?.addSubview(view)
        view.show(before: PauseView.blurred(picture(.systemBlue)), after: PauseView.blurred(picture(.systemOrange)), duration: 22_440)
        for progress in [0.05, 0.5, 0.95] {
            view.progress = progress
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: directory.appending(path: "pause-\(progress).png"))
        }
    }
}
