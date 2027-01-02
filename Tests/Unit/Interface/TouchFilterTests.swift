import AppKit
import Testing
@testable import App

@MainActor @Suite struct TouchFilterTests {
    /// An update of macOS that renames or removes them shows here, not only in the log.
    @Test func appKitStillHasTheFilterAndTheFunctionThatEndsIt() throws {
        let clock = ContinuousClock()
        var result: [String: UnsafeRawPointer]?
        let took = clock.measure { result = AppKitSymbols.addresses(of: ["__clearCommandeeringFilterBlock", "_gFilterBlock"]) }
        print("TouchFilterTests: AppKit's symbols looked up in \(took)")
        let found = try #require(result)
        #expect(found.count == 2)
        #expect(!TouchFilter.isHolding)
    }

    @Test func aNameAppKitDoesNotHaveIsNotFound() throws {
        let found = try #require(AppKitSymbols.addresses(of: ["_noSuchSymbolInAppKit"]))
        #expect(found.isEmpty)
    }
}
