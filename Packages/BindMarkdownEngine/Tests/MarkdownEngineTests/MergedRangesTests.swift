import Foundation
import Testing
@testable import MarkdownEngine

@Suite("MergedRanges")
struct MergedRangesTests {
    private func oldAnswer(_ ranges: [NSRange], _ hit: NSRange) -> Bool {
        ranges.contains { NSIntersectionRange($0, hit).length > 0 }
    }

    @Test func matchesTheLinearScanOnUnsortedNestedAndEmptyRanges() {
        let ranges = [NSRange(location: 40, length: 5), NSRange(location: 10, length: 20), NSRange(location: 12, length: 3),
                      NSRange(location: 30, length: 2), NSRange(location: 60, length: 0), NSRange(location: 100, length: 1)]
        let merged = MarkdownASTStyler.MergedRanges(ranges)
        for location in 0..<110 {
            for length in 0..<12 {
                let hit = NSRange(location: location, length: length)
                #expect(merged.intersects(hit) == oldAnswer(ranges, hit), "\(hit)")
            }
        }
    }

    @Test func emptySetNeverIntersects() {
        #expect(!MarkdownASTStyler.MergedRanges([]).intersects(NSRange(location: 0, length: 10)))
    }
}
