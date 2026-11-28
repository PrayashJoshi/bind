import Foundation

/// One text-storage edit: `removedLength` units at `location` became `insertedLength` units.
/// Adapted from PageFlow `MarkdownTextEdit` (Apache-2.0).
nonisolated public struct TextEdit: Equatable, Sendable {
    public var location: Int
    public var removedLength: Int
    public var insertedLength: Int

    public init(location: Int, removedLength: Int, insertedLength: Int) {
        self.location = location; self.removedLength = removedLength; self.insertedLength = insertedLength
    }

    /// From `NSTextStorage`'s post-edit `editedRange` and `changeInLength`.
    public init(editedRange: NSRange, changeInLength: Int) {
        self.init(location: editedRange.location, removedLength: editedRange.length - changeInLength, insertedLength: editedRange.length)
    }

    var delta: Int { insertedLength - removedLength }
    var removedEnd: Int { location + removedLength }

    /// Insertion at the start shifts the anchor right and insertion at the end leaves it alone, so typing at an edge
    /// never grows it; deleting inside shrinks it; nil when all of it is gone.
    public func map(_ range: NSRange) -> NSRange? {
        let start = range.location, end = NSMaxRange(range)
        let mappedStart = start < location ? start : (start >= removedEnd ? start + delta : location + insertedLength)
        let mappedEnd = end <= location ? end : (end > removedEnd ? end + delta : location)
        guard mappedEnd > mappedStart else { return nil }
        return NSRange(location: mappedStart, length: mappedEnd - mappedStart)
    }
}

/// Keeps resolved ranges exact through live edits. Surfaces call `apply` on every edit for their visible
/// decorations; resolvers run only on open and after external changes.
nonisolated public struct AnchorRangeTracker: Sendable {
    public private(set) var ranges: [UUID: NSRange] = [:]

    public init(ranges: [UUID: NSRange] = [:]) { self.ranges = ranges }

    public mutating func set(_ range: NSRange, for id: UUID) { ranges[id] = range }
    public mutating func remove(_ id: UUID) { ranges[id] = nil }
    public mutating func removeAll() { ranges.removeAll() }

    /// Maps every tracked range; returns ids that were deleted (orphaned) by the edit.
    @discardableResult
    public mutating func apply(_ edit: TextEdit) -> [UUID] {
        var orphaned: [UUID] = []
        for (id, range) in ranges {
            if let mapped = edit.map(range) { ranges[id] = mapped } else { ranges[id] = nil; orphaned.append(id) }
        }
        return orphaned
    }
}
