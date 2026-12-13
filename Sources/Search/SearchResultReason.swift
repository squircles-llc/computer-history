import Foundation

/// How the interface says why a search result was found, where its picture does not mark the
/// words of the query: in a result of the search panel, and on the picture of the moment once
/// the result is opened.
nonisolated enum SearchResultReason {
    /// The words of a reason, in the words Settings uses for what each kind of preparation
    /// gives search, and for what plays, in the name of its pane.
    static func text(of reason: SearchResult.MatchReason) -> String {
        switch reason {
        case .picture: String(localized: "reason.picture", defaultValue: "Picture Contents", comment: "Why a search result was found: what a picture in it shows matched the search. Shown under the result and on the picture once it is opened. The same words as the kind of preparation in Settings, Search.")
        case .similarWording: String(localized: "reason.similarWording", defaultValue: "Similar Wording", comment: "Why a search result was found: text that means the same as the search, without its words. Shown under the result and on the picture once it is opened. The same words as the kind of preparation in Settings, Search.")
        case .speech: String(localized: "reason.speech", defaultValue: "Speech", comment: "Why a search result was found: what was said then matched the search. Shown under the result and on the picture once it is opened. The same word as the kind of preparation in Settings, Search.")
        case .hiddenWindowText: String(localized: "reason.hiddenWindowText", defaultValue: "Text Not on Screen", comment: "Why a search result was found: text the window held but did not show, such as part of a page not scrolled to, matched the search. Shown under the result and on the picture once it is opened. The counterpart of “Text on Screen” in Settings, Search.")
        case .nowPlaying: String(localized: "reason.nowPlaying", defaultValue: "Now Playing", comment: "Why a search result was found: the title, artist or album of what was playing then matched the search. Shown under the result and on the picture once it is opened. The name macOS gives what plays in Control Center, and of the pane of Settings that records it.")
        }
    }

    /// The symbol of a reason, at the start of the label on the picture.
    static func symbolName(of reason: SearchResult.MatchReason) -> String {
        switch reason {
        case .picture: "photo"
        case .similarWording: "text.magnifyingglass"
        case .speech: "waveform"
        case .hiddenWindowText: "eye.slash"
        case .nowPlaying: "music.note"
        }
    }

    /// The reasons as one text: facts side by side.
    static func text(of reasons: [SearchResult.MatchReason]) -> String? {
        reasons.isEmpty ? nil : LocalizedText.facts(reasons.map(text(of:)))
    }

    /// What the label on the picture says of an opened result; `nil` when its picture shows why.
    @MainActor static func content(of reasons: [SearchResult.MatchReason]) -> PictureLabel.Content? {
        guard let first = reasons.first, let text = text(of: reasons) else { return nil }
        return PictureLabel.Content(symbolName: symbolName(of: first), text: text)
    }
}
