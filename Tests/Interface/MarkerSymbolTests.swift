import AppKit
import Testing
@testable import App

@MainActor struct MarkerSymbolTests {
    /// Adding and deleting a marker show one drawing that differs only in its colours, so a
    /// place found from the drawing is the same for both.
    @Test func addingAndDeletingHaveOneOpticalCentre() throws {
        let configuration = NSImage.SymbolConfiguration(pointSize: 46, weight: .medium)
        let add = try #require(MarkerSymbol.add.withSymbolConfiguration(MarkerSymbol.add.symbolConfiguration.applying(configuration)))
        let delete = try #require(MarkerSymbol.delete.withSymbolConfiguration(MarkerSymbol.delete.symbolConfiguration.applying(configuration)))
        #expect(add.size == delete.size)
        #expect(abs(add.opticalCentre.x - delete.opticalCentre.x) < 0.01)
        #expect(abs(add.opticalCentre.y - delete.opticalCentre.y) < 0.01)
    }
}
