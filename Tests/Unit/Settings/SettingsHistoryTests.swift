import Testing
@testable import App

/// The places Back and Forward go through in Settings.
struct SettingsHistoryTests {
    @Test func backAndForwardGoThroughThePlacesVisited() {
        var history = SettingsHistory()
        #expect(history.current == nil && !history.canGoBack && !history.canGoForward)
        let general = SettingsDestination(.general), storage = SettingsDestination(.screen), row = SettingsDestination(.screen, row: "storage.retention")
        history.visit(general)
        history.visit(storage)
        history.visit(row)
        #expect(history.backList == [storage, general] && history.forwardList.isEmpty)
        #expect(history.go(-1) == storage)
        #expect(history.go(-1) == general)
        #expect(history.go(-1) == nil && history.current == general)
        #expect(history.forwardList == [storage, row])
        #expect(history.go(2) == row && !history.canGoForward)
    }

    @Test func aPlaceVisitedAfterGoingBackDropsWhatWasAhead() {
        var history = SettingsHistory()
        history.visit(SettingsDestination(.general))
        history.visit(SettingsDestination(.screen))
        _ = history.go(-1)
        history.visit(SettingsDestination(.search))
        #expect(history.places == [SettingsDestination(.general), SettingsDestination(.search)])
        #expect(!history.canGoForward)
    }

    @Test func thePlaceShownIsNotVisitedTwiceInARow() {
        var history = SettingsHistory()
        history.visit(SettingsDestination(.general))
        history.visit(SettingsDestination(.general))
        #expect(history.places.count == 1)
    }
}
