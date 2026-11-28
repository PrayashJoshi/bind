import Foundation
import Testing
@testable import MarkdownEngine

@Suite("Wiki links are verbatim (Bind fork)")
struct WikiLinkVerbatimTests {
    @Test("Display text equals the input", arguments: [
        "[[A]]", "[[A|b]]", "![[a.png|300]]", "[[A#H]]", "x [[A|id]] y ![[b.png]]",
    ])
    func displayIsVerbatim(_ text: String) {
        let display = WikiLinkService.makeDisplayState(from: text)
        #expect(display.display == text)
        #expect(display.metadata.isEmpty)
        let storage = WikiLinkService.makeStorageState(from: text, existingMetadata: [:], textStorage: nil)
        #expect(storage.storage == text)
    }

    @Test("An edit leaves storage equal to display")
    func editKeepsStorageEqual() {
        let edited = "Hello [[A|b]] world!"
        let r = WikiLinkService.updatedStorageState(
            displayText: edited, editedRange: NSRange(location: 19, length: 1), changeInLength: 1,
            previousStorage: "Hello [[A|b]] world", previousMetadata: [:])
        #expect(r?.storage == edited)
    }
}
