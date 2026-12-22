import CoreGraphics

/// The value of a span of kind `display`: one display that was connected.
nonisolated struct DisplayValue: Codable, Sendable, Equatable {
    /// The number by which frames and windows name the display; `nil` in spans stored before
    /// it was. It can be another one after the display was connected again.
    var displayID: UInt32?
    let height: Double
    let isMain: Bool
    let name: String
    let scale: Double
    let width: Double
    let x: Double
    /// From the bottom of the main display up, as AppKit has it.
    let y: Double

    /// Whether a movie of this size can be of the display.
    func hasPixels(width: Int, height: Int) -> Bool {
        Int((self.width * scale).rounded()) == width && Int((self.height * scale).rounded()) == height
    }

    /// The display's place in global display coordinates, from the top of the main display down.
    func bounds(mainHeight: Double) -> CGRect { CGRect(x: x, y: mainHeight - y - height, width: width, height: height) }
}

/// The displays that were connected at a moment.
nonisolated struct ConnectedDisplays: Sendable, Equatable {
    let values: [DisplayValue]

    /// The names a display with this number, or else a movie of this size, can have had. More
    /// than one, or none, says that it is not known which display it was.
    private func matches(_ displayID: UInt32, where isPossible: (DisplayValue) -> Bool) -> [DisplayValue] {
        let numbered = values.filter { $0.displayID == displayID }
        return numbered.isEmpty ? values.filter { $0.displayID == nil && isPossible($0) } : numbered
    }

    /// Whether the display that a frame is of was still connected. Without a word on any
    /// display, nothing says that it was not.
    func holds(_ frame: MomentRecord.Frame) -> Bool {
        values.isEmpty || !matches(frame.displayID) { $0.hasPixels(width: frame.pixelWidth, height: frame.pixelHeight) }.isEmpty
    }

    private func display(of frame: MomentRecord.Frame) -> DisplayValue? {
        let found = matches(frame.displayID) { $0.hasPixels(width: frame.pixelWidth, height: frame.pixelHeight) }
        return found.count == 1 ? found[0] : nil
    }

    func name(of frame: MomentRecord.Frame) -> String? { display(of: frame)?.name }

    /// Where the display of a frame was, in global display coordinates.
    func bounds(of frame: MomentRecord.Frame) -> CGRect? {
        guard let display = display(of: frame), let main = values.first(where: \.isMain) else { return nil }
        return display.bounds(mainHeight: main.height)
    }

    /// The name of the display with this number, where the system gave it one.
    func name(ofDisplay displayID: UInt32) -> String? {
        let numbered = values.filter { $0.displayID == displayID }
        return numbered.count == 1 ? numbered[0].name : nil
    }

    func name(of window: WindowValue) -> String? {
        let mainHeight = values.first(where: \.isMain)?.height
        let found = matches(window.displayID) { display in
            guard let mainHeight, let bounds = window.bounds else { return false }
            return display.bounds(mainHeight: mainHeight).contains(CGPoint(x: bounds.midX, y: bounds.midY))
        }
        return found.count == 1 ? found[0].name : nil
    }
}
