import AppKit
import Testing
@testable import App

/// The notices of the open-source software in the app, as the build writes them and the About
/// panel shows them.
@MainActor
struct AcknowledgmentsTests {
    @Test func theNoticesNameThePackagesAndCarryTheirTexts() {
        let text = Acknowledgments.credits().string
        #expect(text.contains("tantivy"))
        #expect(text.contains("Permission is hereby granted, free of charge"))
        #expect(text.contains("Apache License"))
        // A package's NOTICE file is passed on with it.
        #expect(text.contains("Apache DataSketches"))
    }

    @Test func theNoticesReadInLightAndDarkAppearance() {
        let credits = Acknowledgments.credits()
        var colors: [NSColor] = []
        credits.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: credits.length)) { value, _, _ in
            colors.append(value as? NSColor ?? .black)
        }
        #expect(!colors.isEmpty)
        #expect(colors.allSatisfy { $0 == .labelColor })
    }
}
