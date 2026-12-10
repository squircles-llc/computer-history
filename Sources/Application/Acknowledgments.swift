import AppKit

/// The notices of the open-source software built into the app, which their licences require
/// to be passed on with it.
///
/// The build writes them into the app's resources from the packages it links
/// (`Scripts/Acknowledgments/build.sh`), and fails when a package has no licence it can show,
/// so the page is always there and complete.
enum Acknowledgments {
    /// The page in the app's resources.
    static func url(in bundle: Bundle = .main) -> URL {
        guard let url = bundle.url(forResource: "Acknowledgments", withExtension: "html") else {
            preconditionFailure("The build writes Acknowledgments.html into the app's resources")
        }
        return url
    }

    /// The page as the About panel's credits. A page read from HTML is black wherever it does
    /// not say otherwise, so its text is given the label color, which reads in light and dark
    /// appearance.
    static func credits(in bundle: Bundle = .main) -> NSAttributedString {
        let options: [NSAttributedString.DocumentReadingOptionKey: Any] = [
            .documentType: NSAttributedString.DocumentType.html,
            .characterEncoding: String.Encoding.utf8.rawValue,
        ]
        let credits: NSMutableAttributedString
        do {
            credits = try NSMutableAttributedString(url: url(in: bundle), options: options, documentAttributes: nil)
        } catch {
            preconditionFailure("Acknowledgments.html could not be read: \(error)")
        }
        credits.addAttribute(.foregroundColor, value: NSColor.labelColor, range: NSRange(location: 0, length: credits.length))
        return credits
    }
}
