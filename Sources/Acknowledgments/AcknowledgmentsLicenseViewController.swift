import AppKit

/// One licence of a component, as that component's notice: text that wraps to the window, can
/// be selected and copied, and that Find searches.
final class AcknowledgmentsLicenseViewController: NSViewController {
    let textView: NSTextView

    init(license: Acknowledgments.License, component: Acknowledgments.Component) {
        let scroll = NSTextView.scrollableTextView()
        textView = scroll.documentView as! NSTextView
        super.init(nibName: nil, bundle: nil)
        title = license.name
        textView.isEditable = false
        textView.isSelectable = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = false
        let margin = SettingsPageViewController.margin
        textView.textContainerInset = NSSize(width: margin - textView.textContainer!.lineFragmentPadding, height: margin)
        textView.setAccessibilityLabel(license.name)
        textView.textStorage?.setAttributedString(Self.text(of: license, for: component))
        scroll.backgroundColor = .controlBackgroundColor
        scroll.hasVerticalScroller = true
        scroll.findBarPosition = .aboveContent
        view = scroll
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// A component's licence as the licence asks it to be passed on: the component's copyright
    /// lines under this licence and its notice, then the terms. The terms are stored once for
    /// every component under them; the copyright lines are the component's own. Each line of
    /// the source stays a line, so that a copy reads as the licence file does; a gap parts its
    /// paragraphs.
    static func text(of license: Acknowledgments.License, for component: Acknowledgments.Component) -> NSAttributedString {
        var copyright: [String] = []
        for line in component.terms.filter({ $0.license == license.id }).flatMap(\.copyright) where !copyright.contains(line) {
            copyright.append(line)
        }
        var blocks: [String] = []
        if !copyright.isEmpty { blocks.append(copyright.joined(separator: "\n")) }
        if let notice = component.notice { blocks += notice.components(separatedBy: "\n\n") }
        blocks += license.paragraphs
        let text = NSMutableAttributedString()
        let font = NSFont.preferredFont(forTextStyle: .body)
        for (index, block) in blocks.enumerated() {
            let lines = block.components(separatedBy: "\n")
            for (number, line) in lines.enumerated() {
                let style = NSMutableParagraphStyle()
                style.paragraphSpacing = number == lines.count - 1 ? 10 : 0
                let isLast = index == blocks.count - 1 && number == lines.count - 1
                text.append(NSAttributedString(string: isLast ? line : line + "\n", attributes: [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: style]))
            }
        }
        return text
    }
}
