import AppKit
import Foundation
import Testing

@testable import PhaslitApp

@Suite("AboutPanelConfiguration Tests")
@MainActor
struct AboutPanelConfigurationTests {
    @Test("makeCreditsAttributedString includes clickable GitHub and MIT License links without duplicating copyright")
    func creditsAttributedStringLinksAndText() {
        let credits = AboutPanelConfiguration.makeCreditsAttributedString()
        let text = credits.string as NSString

        #expect(credits.string == "GitHub Repository  ·  MIT License")
        #expect(!credits.string.contains("Copyright"))
        #expect(!credits.string.contains("Shota Kamezawa"))

        let expectedLinks: [(title: String, urlString: String)] = [
            ("GitHub Repository", "https://github.com/shota-kamezawa/phaslit"),
            ("MIT License", "https://github.com/shota-kamezawa/phaslit/blob/main/LICENSE"),
        ]

        for expected in expectedLinks {
            let range = text.range(of: expected.title)
            #expect(range.location != NSNotFound)

            var effectiveRange = NSRange(location: 0, length: 0)
            let linkValue = credits.attribute(.link, at: range.location, effectiveRange: &effectiveRange)
            let linkURL = linkValue as? URL
            #expect(linkURL?.absoluteString == expected.urlString)
            #expect(effectiveRange == range)

            let color = credits.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
            #expect(color == NSColor.linkColor)
        }

        let separatorRange = text.range(of: AboutPanelConfiguration.separator)
        #expect(separatorRange.location != NSNotFound)
        #expect(credits.attribute(.link, at: separatorRange.location, effectiveRange: nil) == nil)
        let separatorColor =
            credits.attribute(.foregroundColor, at: separatorRange.location, effectiveRange: nil) as? NSColor
        #expect(separatorColor == NSColor.secondaryLabelColor)
    }

    @Test("makeCreditsAttributedString applies centered alignment and small system font across the full string")
    func creditsAttributedStringTypographyAndAlignment() {
        let credits = AboutPanelConfiguration.makeCreditsAttributedString()
        let fullRange = NSRange(location: 0, length: credits.length)
        let expectedFont = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)

        var coveredLength = 0
        credits.enumerateAttributes(in: fullRange, options: []) { attributes, range, _ in
            coveredLength += range.length

            let paragraphStyle = attributes[.paragraphStyle] as? NSParagraphStyle
            #expect(paragraphStyle?.alignment == .center)

            let font = attributes[.font] as? NSFont
            #expect(font == expectedFont)
        }
        #expect(coveredLength == credits.length)
    }

    @Test("standardOptions supplies only credits so Info.plist version and copyright remain intact")
    func standardOptionsContainsOnlyCredits() {
        let options = AboutPanelConfiguration.standardOptions()

        #expect(options.count == 1)
        let credits = options[.credits] as? NSAttributedString
        #expect(credits != nil)
        #expect(credits?.string == "GitHub Repository  ·  MIT License")
    }

    @Test("showStandardAboutPanel forwards standardOptions to the presenter")
    func showStandardAboutPanelForwardsOptions() {
        var capturedOptions: [NSApplication.AboutPanelOptionKey: Any]?
        AboutPanelConfiguration.showStandardAboutPanel { options in
            capturedOptions = options
        }

        #expect(capturedOptions?.count == 1)
        let credits = capturedOptions?[.credits] as? NSAttributedString
        #expect(credits?.string == "GitHub Repository  ·  MIT License")
    }
}
