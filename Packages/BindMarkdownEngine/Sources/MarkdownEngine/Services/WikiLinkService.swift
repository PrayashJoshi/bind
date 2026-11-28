// Modified by Bind from swift-markdown-engine (Apache-2.0).
// See Packages/BindMarkdownEngine/FORK.md for the changes.

//
//  WikiLinkService.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 16.03.26.
//
//  Generic wiki-link transformer used by the editor engine.
//
//  Wiki-links live in two forms:
//    Storage form    [[Name|<opaque-id>]]
//    Display form    [[Name]]
//
//  This service converts between the two and maintains a metadata map
//  that lets callers look up the storage range and identifier for any
//  display occurrence. The identifier is opaque to the engine — it can
//  be a UUID, a slug, a database key, anything an embedder hands out
//  via the ``WikiLinkResolver`` protocol.
//

import AppKit
import Foundation
import os

/// Bidirectional transform between the storage and display forms of wiki-links.
public enum WikiLinkService {

    /// Hashable wrapper around `NSRange` so we can use it as a dictionary key.
    public struct RangeKey: Hashable, Sendable {
        public let location: Int
        public let length: Int

        public init(_ range: NSRange) {
            self.location = range.location
            self.length = range.length
        }
    }

    /// Identifier and storage-side range associated with a display occurrence.
    public struct LinkMetadata: Sendable {
        public let id: String?
        public let storageRange: NSRange

        public init(id: String?, storageRange: NSRange) {
            self.id = id
            self.storageRange = storageRange
        }
    }

    /// Regex pattern matching the storage form `[[Name|optional-id]]`.
    public static let storagePattern = #"!?\[\[([^\|\]\r\n]*)(?:\|([^\]\r\n]+))?\]\]"#
    /// Regex pattern matching the display form `[[Name]]` (no `|`).
    public static let displayPattern = #"(?<!!)\[\[([^\]\r\n]*)\]\]"#

    private static let storageLinkRegex = try! NSRegularExpression(pattern: storagePattern)
    private static let displayLinkRegex = try! NSRegularExpression(pattern: displayPattern)
    private static let logger = Logger(subsystem: "com.markdownengine.wikilinks", category: "WikiLink")

    /// Convert storage form `[[Name|<id>]]` to display `[[Name]]`, returning a display-range metadata map.
    ///
    /// When `nameForID` is supplied, each matched link's stored label is replaced in the
    /// DISPLAY text by the target's current name looked up via the opaque suffix's uuid
    /// (the suffix itself — uuid for links, uuid|width for images — is preserved unchanged
    /// in the metadata). Unknown/empty/unsafe live names fall back to the stored label.
    public static func makeDisplayState(
        from storageText: String,
        nameForID: ((String) -> String?)? = nil
    ) -> (display: String, metadata: [RangeKey: LinkMetadata]) {
        // Bind fork: storage == display. See FORK.md.
        (storageText, [:])
    }

    /// Convert display `[[Name]]` back to storage `[[Name|<id>]]`, preferring the `.wikiLinkID` attribute.
    public static func makeStorageState(
        from displayText: String,
        existingMetadata: [RangeKey: LinkMetadata],
        textStorage: NSTextStorage?
    ) -> (storage: String, metadata: [RangeKey: LinkMetadata]) {
        // Bind fork: storage == display. See FORK.md.
        (displayText, [:])
    }

    /// Incremental counterpart to `makeStorageState`: splice a single contiguous
    /// edit into the previous storage form in O(edit + #links).
    ///
    /// Outside link syntax, display and storage text are identical, so an edit
    /// that provably cannot create, destroy, or touch a link maps 1:1 into the
    /// storage string; links after the edit just shift by the length delta.
    /// Returns nil whenever that proof fails — callers fall back to the full
    /// `makeStorageState` rebuild.
    public static func updatedStorageState(
        displayText: String,
        editedRange: NSRange,
        changeInLength delta: Int,
        previousStorage: String,
        previousMetadata: [RangeKey: LinkMetadata]
    ) -> (storage: String, metadata: [RangeKey: LinkMetadata])? {
        // Bind fork: storage == display. See FORK.md.
        (displayText, [:])
    }

    /// Hand scan for display-form wiki links `(?<!!)\[\[...\]\]`, replacing the slow regex lookbehind.
    static func displayLinkRanges(_ s: NSString) -> [(range: NSRange, isImage: Bool)] {
        let len = s.length
        guard len >= 4 else { return [] }
        var buf = [unichar](repeating: 0, count: len)   // one bulk extract, then array access
        s.getCharacters(&buf, range: NSRange(location: 0, length: len))
        var result: [(range: NSRange, isImage: Bool)] = []
        var i = 0
        while i + 1 < len {
            guard buf[i] == 0x5B, buf[i + 1] == 0x5B else { i += 1; continue }   // [[
            let isImage = i > 0 && buf[i - 1] == 0x21                            // preceded by ! → image embed
            let start = isImage ? i - 1 : i
            var j = i + 2
            var matched = false
            while j < len {
                let c = buf[j]
                if c == 0x0A || c == 0x0D { break }                             // newline → no match
                if c == 0x5D {                                                  // ]
                    if j + 1 < len, buf[j + 1] == 0x5D {                        // ]]
                        result.append((NSRange(location: start, length: (j + 2) - start), isImage))
                        i = j + 2
                        matched = true
                    }
                    break
                }
                j += 1
            }
            if !matched { i += 1 }
        }
        return result
    }

    /// Resolve a clicked link's id from the caret's `.wikiLinkID` attribute, else its display string.
    public static func resolveIdentifier(link: Any, textView: NSTextView, at charIndex: Int) -> String? {
        if let idAttr = textView.textStorage?.attribute(.wikiLinkID, at: charIndex, effectiveRange: nil) as? String {
            return idAttr
        }
        if let name = link as? String {
            return name
        }
        return nil
    }

    /// Split a storage fragment `[[Name|<id>]]` into its display form and the opaque id.
    public static func displayFragmentAndID(from storageFragment: String) -> (display: String, id: String?) {
        let displayState = makeDisplayState(from: storageFragment)
        return (displayState.display, displayState.metadata.values.first?.id)
    }

    /// Zero-length caret range following replacement of `displayRange` with `storageFragment`.
    public static func caretRangeAfterReplacing(
        displayRange: NSRange,
        with storageFragment: String
    ) -> NSRange {
        let displayFragment = makeDisplayState(from: storageFragment).display as NSString
        return NSRange(location: displayRange.location + displayFragment.length, length: 0)
    }
}

