import AppKit
import Foundation

/// Builds options and semantic-color credits for the standard macOS About panel.
@MainActor
enum AboutPanelConfiguration {
    struct CreditLink: Equatable, Sendable {
        let title: String
        let urlString: String
    }

    static let repositoryURLString = "https://github.com/shota-kamezawa/phaslit"
    static let licenseURLString = "https://github.com/shota-kamezawa/phaslit/blob/main/LICENSE"

    static let creditLinks: [CreditLink] = [
        CreditLink(title: "GitHub Repository", urlString: repositoryURLString),
        CreditLink(title: "MIT License", urlString: licenseURLString),
    ]

    static let separator = "  ·  "

    /// Generates centered, semantic-color attributed credits containing clickable repository and license links.
    static func makeCreditsAttributedString() -> NSAttributedString {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center

        let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let separatorAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraphStyle,
        ]

        let result = NSMutableAttributedString()
        for (index, item) in creditLinks.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: separator, attributes: separatorAttributes))
            }

            var linkAttributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.linkColor,
                .paragraphStyle: paragraphStyle,
            ]
            if let url = URL(string: item.urlString) {
                linkAttributes[.link] = url
            }
            result.append(NSAttributedString(string: item.title, attributes: linkAttributes))
        }

        return NSAttributedString(attributedString: result)
    }

    /// Returns standard About panel options containing only `.credits` so Info.plist metadata is preserved.
    static func standardOptions() -> [NSApplication.AboutPanelOptionKey: Any] {
        [
            .credits: makeCreditsAttributedString()
        ]
    }

    /// Displays the standard macOS About panel with the configured credits options.
    static func showStandardAboutPanel(
        using presenter: ([NSApplication.AboutPanelOptionKey: Any]) -> Void = { options in
            NSApplication.shared.orderFrontStandardAboutPanel(options: options)
        }
    ) {
        presenter(standardOptions())
    }
}
