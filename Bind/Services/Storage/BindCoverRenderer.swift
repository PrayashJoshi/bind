//
//  BindCoverRenderer.swift
//  Bind
//
//  Format-specific preview card renderers for:
//  - Markdown (.markdown)
//  - Plain Text (.plainText)
//  - PDF (.pdf)
//  - Excalidraw (.excalidraw)
//  - HTML (.html)
//  Coordinated by BindCoverRenderer Actor with two-tier caching.
//

import Foundation
import QuickLookThumbnailing
import AppKit
import PDFKit
import CoreGraphics
import os

// MARK: - Preview Renderer Error

public enum BindPreviewError: LocalizedError, Sendable, Equatable {
    case unreadableContent(String)
    case unsupportedFormat(String)
    case renderFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableContent(let reason):
            return "Unable to read content for preview: \(reason)"
        case .unsupportedFormat(let kind):
            return "Unsupported document kind for preview: \(kind)"
        case .renderFailed(let reason):
            return "Failed to render preview: \(reason)"
        }
    }
}

// MARK: - Preview Card Renderer Protocol

/// Contract for format-specific preview card renderers.
public protocol BindPreviewCardRendererProtocol: Sendable {
    nonisolated var supportedKind: DocumentKind { get }
    @MainActor func renderPreview(content: Data, targetSize: CGSize) async throws -> NSImage
}

// MARK: - Drawing Utility Helper

@MainActor
enum CardDrawingContext {
    /// Renders an offscreen 2x Retina NSImage using CoreGraphics bitmap context with top-down (flipped) coordinates.
    static func renderBitmap(
        targetSize: CGSize,
        scale: CGFloat = 2.0,
        draw: (CGContext, NSRect) -> Void
    ) -> NSImage {
        let width = max(1, Int(targetSize.width * scale))
        let height = max(1, Int(targetSize.height * scale))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return NSImage(size: targetSize)
        }

        // Invert Y axis so (0,0) is at top-left and positive Y points down
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)

        let bounds = NSRect(origin: .zero, size: targetSize)

        // Setup flipped NSGraphicsContext so text and shapes lay out top-to-bottom
        let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext

        // Default card base fill
        BindStyle.Color.paneNS.setFill()
        bounds.fill()

        // Outer hairline stroke
        BindStyle.Color.hairlineNS.setStroke()
        let borderPath = NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5))
        borderPath.lineWidth = 1.0
        borderPath.stroke()

        draw(context, bounds)

        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = context.makeImage() else {
            return NSImage(size: targetSize)
        }

        return NSImage(cgImage: cgImage, size: targetSize)
    }

    /// Draws standard Bind card header (kind badge + hairline divider).
    static func drawHeader(
        badge: String,
        accessory: String? = nil,
        in bounds: NSRect,
        topOffset: CGFloat = 10,
        height: CGFloat = 18
    ) -> CGFloat {
        let badgeFont = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: badgeFont,
            .foregroundColor: NSColor.secondaryLabelColor
        ]

        let badgeRect = NSRect(x: 14, y: topOffset, width: bounds.width - 28, height: height)
        badge.uppercased().draw(in: badgeRect, withAttributes: badgeAttrs)

        if let accessory {
            let accFont = NSFont.monospacedSystemFont(ofSize: 9.0, weight: .regular)
            let accAttrs: [NSAttributedString.Key: Any] = [
                .font: accFont,
                .foregroundColor: NSColor.tertiaryLabelColor
            ]
            let accSize = (accessory as NSString).size(withAttributes: accAttrs)
            let accRect = NSRect(
                x: bounds.width - 14 - accSize.width,
                y: topOffset + (height - accSize.height) / 2,
                width: accSize.width,
                height: accSize.height
            )
            accessory.draw(in: accRect, withAttributes: accAttrs)
        }

        let dividerY = topOffset + height + 6
        BindStyle.Color.hairlineNS.setStroke()
        let divider = NSBezierPath()
        divider.move(to: NSPoint(x: 14, y: dividerY))
        divider.line(to: NSPoint(x: bounds.width - 14, y: dividerY))
        divider.lineWidth = 1.0
        divider.stroke()

        return dividerY + 8 // Returns content top Y
    }
}

// MARK: - 1. Markdown Preview Renderer

public struct MarkdownPreviewRenderer: BindPreviewCardRendererProtocol {
    nonisolated public var supportedKind: DocumentKind { .markdown }

    nonisolated public init() {}

    @MainActor
    public func renderPreview(content: Data, targetSize: CGSize) async throws -> NSImage {
        let rawText = String(decoding: content, as: UTF8.self)
        let lines = rawText.components(separatedBy: .newlines)

        var title: String?
        var excerptItems: [(type: ItemType, text: String)] = []
        var inFrontmatter = false
        var frontmatterChecked = false

        enum ItemType {
            case heading
            case bullet
            case code
            case quote
            case text
        }

        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            // Detect YAML frontmatter (only at start of file)
            if !frontmatterChecked {
                if index == 0 && trimmed == "---" {
                    inFrontmatter = true
                    continue
                }
                if inFrontmatter {
                    if trimmed == "---" {
                        inFrontmatter = false
                        frontmatterChecked = true
                    }
                    continue
                }
                frontmatterChecked = true
            }

            // Title extraction: first line starting with # or first prominent text
            if title == nil {
                if trimmed.hasPrefix("#") {
                    let clean = trimmed.replacingOccurrences(of: "^#+\\s*", with: "", options: .regularExpression)
                    if !clean.isEmpty {
                        title = clean
                        continue
                    }
                } else if !trimmed.hasPrefix("```") &&
                          !trimmed.hasPrefix("-") &&
                          !trimmed.hasPrefix("*") &&
                          !trimmed.hasPrefix("+") &&
                          !trimmed.hasPrefix(">") &&
                          !trimmed.hasPrefix("---") &&
                          !trimmed.hasPrefix("___") {
                    title = trimmed
                    continue
                }
            }

            if trimmed.hasPrefix("#") {
                let clean = trimmed.replacingOccurrences(of: "^#+\\s*", with: "", options: .regularExpression)
                if !clean.isEmpty {
                    excerptItems.append((.heading, clean))
                }
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                excerptItems.append((.bullet, String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)))
            } else if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                excerptItems.append((.code, lang.isEmpty ? "code" : lang))
            } else if trimmed.hasPrefix("> ") {
                excerptItems.append((.quote, String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)))
            } else {
                excerptItems.append((.text, trimmed))
            }

            if excerptItems.count >= 8 { break }
        }

        let resolvedTitle = title ?? "Untitled Markdown"

        return CardDrawingContext.renderBitmap(targetSize: targetSize) { _, bounds in
            let contentTop = CardDrawingContext.drawHeader(badge: "MARKDOWN", in: bounds)
            var currentY = contentTop

            // 1. Title
            let titleFont = NSFont.systemFont(ofSize: 14.5, weight: .bold)
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: titleFont,
                .foregroundColor: NSColor.labelColor
            ]
            let titleRect = NSRect(x: 14, y: currentY, width: bounds.width - 28, height: 38)
            resolvedTitle.draw(with: titleRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: titleAttrs)
            currentY += 42

            // 2. Body excerpt items
            for item in excerptItems {
                guard currentY < bounds.height - 18 else { break }

                switch item.type {
                case .heading:
                    let font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: NSColor.labelColor
                    ]
                    let rect = NSRect(x: 14, y: currentY, width: bounds.width - 28, height: 16)
                    item.text.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
                    currentY += 19

                case .bullet:
                    let bulletFont = NSFont.systemFont(ofSize: 11.0, weight: .regular)
                    let bulletAttrs: [NSAttributedString.Key: Any] = [
                        .font: bulletFont,
                        .foregroundColor: NSColor.secondaryLabelColor
                    ]
                    "•".draw(at: NSPoint(x: 16, y: currentY), withAttributes: bulletAttrs)
                    let textRect = NSRect(x: 26, y: currentY, width: bounds.width - 40, height: 16)
                    item.text.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: bulletAttrs)
                    currentY += 18

                case .code:
                    let codeRect = NSRect(x: 14, y: currentY, width: bounds.width - 28, height: 20)
                    BindStyle.Color.hoverNS.setFill()
                    let codePath = NSBezierPath(roundedRect: codeRect, xRadius: 4, yRadius: 4)
                    codePath.fill()

                    let font = NSFont.monospacedSystemFont(ofSize: 10.0, weight: .regular)
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: NSColor.secondaryLabelColor
                    ]
                    let snippet = "  </> \(item.text)"
                    snippet.draw(at: NSPoint(x: 18, y: currentY + 3), withAttributes: attrs)
                    currentY += 24

                case .quote:
                    BindStyle.Color.hairlineActiveNS.setFill()
                    NSRect(x: 14, y: currentY, width: 2.5, height: 15).fill()
                    let font = NSFont.systemFont(ofSize: 11.0, weight: .regular)
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: NSColor.secondaryLabelColor,
                        .obliqueness: 0.15
                    ]
                    let rect = NSRect(x: 22, y: currentY, width: bounds.width - 36, height: 16)
                    item.text.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
                    currentY += 18

                case .text:
                    let font = NSFont.systemFont(ofSize: 11.0, weight: .regular)
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: NSColor.secondaryLabelColor
                    ]
                    let rect = NSRect(x: 14, y: currentY, width: bounds.width - 28, height: 16)
                    item.text.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
                    currentY += 18
                }
            }
        }
    }
}

// MARK: - 2. Plain Text Preview Renderer

public struct PlainTextPreviewRenderer: BindPreviewCardRendererProtocol {
    nonisolated public var supportedKind: DocumentKind { .plainText }

    nonisolated public init() {}

    @MainActor
    public func renderPreview(content: Data, targetSize: CGSize) async throws -> NSImage {
        let rawText = String(decoding: content, as: UTF8.self)
        let lines = rawText.components(separatedBy: .newlines)
        let lineCount = lines.count
        let visibleLines = Array(lines.prefix(14))

        return CardDrawingContext.renderBitmap(targetSize: targetSize) { _, bounds in
            let accessory = "\(lineCount) \(lineCount == 1 ? "line" : "lines")"
            let contentTop = CardDrawingContext.drawHeader(badge: "TEXT", accessory: accessory, in: bounds)

            let gutterWidth: CGFloat = 34
            let startY = contentTop + 4
            let lineHeight: CGFloat = 16

            // Gutter separator line
            BindStyle.Color.hairlineNS.setStroke()
            let gutterLine = NSBezierPath()
            gutterLine.move(to: NSPoint(x: gutterWidth + 8, y: startY))
            gutterLine.line(to: NSPoint(x: gutterWidth + 8, y: bounds.height - 12))
            gutterLine.lineWidth = 1.0
            gutterLine.stroke()

            let numFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
            let numAttrs: [NSAttributedString.Key: Any] = [
                .font: numFont,
                .foregroundColor: NSColor.tertiaryLabelColor
            ]

            let textFont = NSFont.monospacedSystemFont(ofSize: 10.0, weight: .regular)
            let textAttrs: [NSAttributedString.Key: Any] = [
                .font: textFont,
                .foregroundColor: NSColor.labelColor
            ]

            for (index, line) in visibleLines.enumerated() {
                let y = startY + CGFloat(index) * lineHeight
                guard y + lineHeight <= bounds.height - 8 else { break }

                // Line number (right-aligned in gutter)
                let numStr = "\(index + 1)"
                let numSize = (numStr as NSString).size(withAttributes: numAttrs)
                let numRect = NSRect(
                    x: gutterWidth + 2 - numSize.width,
                    y: y + (lineHeight - numSize.height) / 2,
                    width: numSize.width,
                    height: numSize.height
                )
                numStr.draw(in: numRect, withAttributes: numAttrs)

                // Line content
                let contentRect = NSRect(
                    x: gutterWidth + 14,
                    y: y,
                    width: bounds.width - gutterWidth - 22,
                    height: lineHeight
                )
                line.draw(with: contentRect, options: [.truncatesLastVisibleLine], attributes: textAttrs)
            }
        }
    }
}

// MARK: - 3. PDF Preview Renderer

public struct PDFPreviewRenderer: BindPreviewCardRendererProtocol {
    nonisolated public var supportedKind: DocumentKind { .pdf }

    nonisolated public init() {}

    @MainActor
    public func renderPreview(content: Data, targetSize: CGSize) async throws -> NSImage {
        guard let doc = PDFDocument(data: content) else {
            return renderFallback(targetSize: targetSize, reason: "Corrupted PDF")
        }

        if doc.isLocked {
            return renderFallback(targetSize: targetSize, reason: "Encrypted PDF")
        }

        guard doc.pageCount > 0, let page = doc.page(at: 0) else {
            return renderFallback(targetSize: targetSize, reason: "Empty or Unreadable PDF")
        }

        let pageCount = doc.pageCount
        let thumbImage = page.thumbnail(of: CGSize(width: targetSize.width * 1.5, height: targetSize.height * 1.5), for: .mediaBox)
        guard thumbImage.size.width > 0 && thumbImage.size.height > 0 else {
            return renderFallback(targetSize: targetSize, reason: "Unrenderable PDF Page")
        }

        return CardDrawingContext.renderBitmap(targetSize: targetSize) { context, bounds in
            let accessory = pageCount > 1 ? "\(pageCount) pages" : "1 page"
            let contentTop = CardDrawingContext.drawHeader(badge: "PDF", accessory: accessory, in: bounds)

            // Calculate paper aspect-fit rect within available card bounds
            let margin: CGFloat = 12
            let availableRect = NSRect(
                x: margin,
                y: contentTop,
                width: bounds.width - margin * 2,
                height: bounds.height - contentTop - margin
            )

            let thumbSize = thumbImage.size
            let scale = min(availableRect.width / thumbSize.width, availableRect.height / thumbSize.height)
            let drawW = max(10, thumbSize.width * scale)
            let drawH = max(10, thumbSize.height * scale)
            let drawX = availableRect.origin.x + (availableRect.width - drawW) / 2
            let drawY = availableRect.origin.y + (availableRect.height - drawH) / 2
            let paperRect = NSRect(x: drawX, y: drawY, width: drawW, height: drawH)

            // Paper shadow & fill
            NSColor.white.setFill()
            paperRect.fill()

            // Draw PDF thumbnail
            thumbImage.draw(in: paperRect)

            // Paper border
            NSColor.separatorColor.setStroke()
            let paperBorder = NSBezierPath(rect: paperRect.insetBy(dx: 0.5, dy: 0.5))
            paperBorder.lineWidth = 1.0
            paperBorder.stroke()

            // Page count indicator pill for multi-page documents
            if pageCount > 1 {
                let badgeText = "1 / \(pageCount)"
                let pillFont = NSFont.systemFont(ofSize: 9.0, weight: .semibold)
                let pillAttrs: [NSAttributedString.Key: Any] = [
                    .font: pillFont,
                    .foregroundColor: NSColor.white
                ]
                let textSize = (badgeText as NSString).size(withAttributes: pillAttrs)
                let pillW = textSize.width + 10
                let pillH = textSize.height + 4
                let pillRect = NSRect(
                    x: paperRect.maxX - pillW - 6,
                    y: paperRect.maxY - pillH - 6,
                    width: pillW,
                    height: pillH
                )

                NSColor.black.withAlphaComponent(0.65).setFill()
                let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 4, yRadius: 4)
                pillPath.fill()

                badgeText.draw(
                    at: NSPoint(x: pillRect.origin.x + 5, y: pillRect.origin.y + 2),
                    withAttributes: pillAttrs
                )
            }
        }
    }

    @MainActor
    private func renderFallback(targetSize: CGSize, reason: String) -> NSImage {
        CardDrawingContext.renderBitmap(targetSize: targetSize) { _, bounds in
            _ = CardDrawingContext.drawHeader(badge: "PDF", in: bounds)
            let font = NSFont.systemFont(ofSize: 12.0, weight: .medium)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.secondaryLabelColor
            ]
            let str = "📄 \(reason)"
            let size = (str as NSString).size(withAttributes: attrs)
            let rect = NSRect(
                x: (bounds.width - size.width) / 2,
                y: (bounds.height - size.height) / 2,
                width: size.width,
                height: size.height
            )
            str.draw(in: rect, withAttributes: attrs)
        }
    }
}

// MARK: - 4. HTML Preview Renderer

public struct HTMLPreviewRenderer: BindPreviewCardRendererProtocol {
    nonisolated public var supportedKind: DocumentKind { .html }

    nonisolated public init() {}

    @MainActor
    public func renderPreview(content: Data, targetSize: CGSize) async throws -> NSImage {
        let rawHtml = String(decoding: content, as: UTF8.self)
        let extracted = Self.parseHTML(rawHtml)

        return CardDrawingContext.renderBitmap(targetSize: targetSize) { _, bounds in
            let contentTop = CardDrawingContext.drawHeader(badge: "HTML", in: bounds)
            var currentY = contentTop

            // 1. Title
            let title = extracted.title ?? "HTML Document"
            let titleFont = NSFont.systemFont(ofSize: 14.5, weight: .bold)
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: titleFont,
                .foregroundColor: NSColor.labelColor
            ]
            let titleRect = NSRect(x: 14, y: currentY, width: bounds.width - 28, height: 36)
            title.draw(with: titleRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: titleAttrs)
            currentY += 40

            // 2. Sections / paragraphs
            for item in extracted.items {
                guard currentY < bounds.height - 18 else { break }

                if item.isHeading {
                    let font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: NSColor.labelColor
                    ]
                    let rect = NSRect(x: 14, y: currentY, width: bounds.width - 28, height: 16)
                    item.text.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
                    currentY += 19
                } else if item.isListItem {
                    let font = NSFont.systemFont(ofSize: 11.0, weight: .regular)
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: NSColor.secondaryLabelColor
                    ]
                    "•".draw(at: NSPoint(x: 16, y: currentY), withAttributes: attrs)
                    let rect = NSRect(x: 26, y: currentY, width: bounds.width - 40, height: 16)
                    item.text.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
                    currentY += 18
                } else {
                    let font = NSFont.systemFont(ofSize: 11.0, weight: .regular)
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: NSColor.secondaryLabelColor
                    ]
                    let rect = NSRect(x: 14, y: currentY, width: bounds.width - 28, height: 16)
                    item.text.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
                    currentY += 18
                }
            }
        }
    }

    struct HTMLStructure {
        var title: String?
        var items: [(isHeading: Bool, isListItem: Bool, text: String)]
    }

    nonisolated static func parseHTML(_ html: String) -> HTMLStructure {
        var title: String?

        // Extract <title>...</title> across newlines
        if let match = html.range(of: "(?is)<title[^>]*>(.*?)</title>", options: .regularExpression) {
            let fullMatch = String(html[match])
            let clean = decodeEntities(stripTags(fullMatch))
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                title = clean
            }
        }

        var items: [(isHeading: Bool, isListItem: Bool, text: String)] = []

        // Extract headings h1-h4, p, li across newlines
        let pattern = "(?is)<(h[1-4]|p|li)[^>]*>(.*?)</\\1>"
        if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
            let nsString = html as NSString
            let matches = regex.matches(in: html, options: [], range: NSRange(location: 0, length: nsString.length))

            for match in matches.prefix(12) {
                let tagRange = match.range(at: 1)
                let bodyRange = match.range(at: 2)
                let tag = nsString.substring(with: tagRange).lowercased()
                let cleanText = decodeEntities(stripTags(nsString.substring(with: bodyRange)))
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                if cleanText.isEmpty { continue }

                if title == nil && tag.starts(with: "h") {
                    title = cleanText
                    continue
                }

                let isH = tag.starts(with: "h")
                let isLi = tag == "li"
                items.append((isHeading: isH, isListItem: isLi, text: cleanText))
                if items.count >= 8 { break }
            }
        }

        // If no structured matches found, strip tags from raw html
        if items.isEmpty {
            let stripped = decodeEntities(stripTags(html))
            let lines = stripped.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            for line in lines.prefix(8) {
                items.append((isHeading: false, isListItem: false, text: line.trimmingCharacters(in: .whitespaces)))
            }
        }

        return HTMLStructure(title: title, items: items)
    }

    nonisolated private static func stripTags(_ str: String) -> String {
        str.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    }

    nonisolated private static func decodeEntities(_ str: String) -> String {
        str.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
    }
}

// MARK: - 5. Excalidraw Preview Renderer

public struct ExcalidrawPreviewRenderer: BindPreviewCardRendererProtocol {
    nonisolated public var supportedKind: DocumentKind { .excalidraw }

    nonisolated public init() {}

    @MainActor
    public func renderPreview(content: Data, targetSize: CGSize) async throws -> NSImage {
        guard let schema = try? JSONDecoder().decode(ExcalidrawSchema.self, from: content),
              let elements = schema.elements, !elements.isEmpty else {
            return renderFallback(targetSize: targetSize, elementCount: 0)
        }

        // Calculate bounding box of all valid elements
        var minX = Double.greatestFiniteMagnitude
        var minY = Double.greatestFiniteMagnitude
        var maxX = -Double.greatestFiniteMagnitude
        var maxY = -Double.greatestFiniteMagnitude
        var validElements: [ExcalidrawElement] = []

        for elem in elements {
            if elem.isDeleted == true { continue }
            guard let x = elem.x, let y = elem.y,
                  let w = elem.width, let h = elem.height else {
                continue
            }
            if w <= 0 && h <= 0 && (elem.points == nil || elem.points?.isEmpty == true) {
                continue
            }
            minX = min(minX, x)
            minY = min(minY, y)
            maxX = max(maxX, x + w)
            maxY = max(maxY, y + h)
            validElements.append(elem)
        }

        let bboxW = max(1.0, maxX - minX)
        let bboxH = max(1.0, maxY - minY)

        guard !validElements.isEmpty else {
            return renderFallback(targetSize: targetSize, elementCount: elements.count)
        }

        return CardDrawingContext.renderBitmap(targetSize: targetSize) { context, bounds in
            let accessory = "\(validElements.count) \(validElements.count == 1 ? "element" : "elements")"
            let contentTop = CardDrawingContext.drawHeader(badge: "EXCALIDRAW", accessory: accessory, in: bounds)

            // Drawing viewport
            let margin: CGFloat = 16
            let drawArea = NSRect(
                x: margin,
                y: contentTop + 4,
                width: bounds.width - margin * 2,
                height: bounds.height - contentTop - margin - 4
            )

            // Canvas dot pattern
            Self.drawCanvasGrid(in: drawArea)

            // Aspect-fit scale to fit drawArea
            let scale = min(drawArea.width / CGFloat(bboxW), drawArea.height / CGFloat(bboxH))
            let scaledW = CGFloat(bboxW) * scale
            let scaledH = CGFloat(bboxH) * scale
            let offsetX = drawArea.origin.x + (drawArea.width - scaledW) / 2
            let offsetY = drawArea.origin.y + (drawArea.height - scaledH) / 2

            context.saveGState()
            context.translateBy(x: offsetX, y: offsetY)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -CGFloat(minX), y: -CGFloat(minY))

            // Draw elements
            for elem in validElements {
                Self.drawElement(elem, in: context)
            }

            context.restoreGState()
        }
    }

    @MainActor
    private static func drawCanvasGrid(in rect: NSRect) {
        let dotSpacing: CGFloat = 18
        let dotColor = NSColor.secondaryLabelColor.withAlphaComponent(0.12)
        dotColor.setFill()

        var x = rect.origin.x + dotSpacing / 2
        while x < rect.maxX {
            var y = rect.origin.y + dotSpacing / 2
            while y < rect.maxY {
                NSRect(x: x, y: y, width: 1.5, height: 1.5).fill()
                y += dotSpacing
            }
            x += dotSpacing
        }
    }

    @MainActor
    private static func drawElement(_ elem: ExcalidrawElement, in context: CGContext) {
        let x = CGFloat(elem.x ?? 0)
        let y = CGFloat(elem.y ?? 0)
        let w = CGFloat(elem.width ?? 0)
        let h = CGFloat(elem.height ?? 0)
        let elemRect = CGRect(x: x, y: y, width: w, height: h)

        let strokeColor = parseColor(elem.strokeColor) ?? NSColor.labelColor
        let fillColor = parseColor(elem.backgroundColor)
        let strokeWidth = CGFloat(elem.strokeWidth ?? 1.5)

        context.setStrokeColor(strokeColor.cgColor)
        context.setLineWidth(max(1.0, strokeWidth))

        switch elem.type?.lowercased() {
        case "rectangle":
            if let fillColor, fillColor != .clear {
                context.setFillColor(fillColor.cgColor)
                context.fill(elemRect)
            }
            context.stroke(elemRect)

        case "ellipse":
            if let fillColor, fillColor != .clear {
                context.setFillColor(fillColor.cgColor)
                context.fillEllipse(in: elemRect)
            }
            context.strokeEllipse(in: elemRect)

        case "diamond":
            let midX = elemRect.midX
            let midY = elemRect.midY
            let path = CGMutablePath()
            path.move(to: CGPoint(x: midX, y: elemRect.minY))
            path.addLine(to: CGPoint(x: elemRect.maxX, y: midY))
            path.addLine(to: CGPoint(x: midX, y: elemRect.maxY))
            path.addLine(to: CGPoint(x: elemRect.minX, y: midY))
            path.closeSubpath()

            if let fillColor, fillColor != .clear {
                context.setFillColor(fillColor.cgColor)
                context.addPath(path)
                context.fillPath()
            }
            context.addPath(path)
            context.strokePath()

        case "line", "arrow", "freedraw":
            if let points = elem.points, points.count > 1, points[0].count >= 2 {
                let path = CGMutablePath()
                let start = CGPoint(x: x + CGFloat(points[0][0]), y: y + CGFloat(points[0][1]))
                path.move(to: start)
                for pt in points.dropFirst() {
                    if pt.count >= 2 {
                        path.addLine(to: CGPoint(x: x + CGFloat(pt[0]), y: y + CGFloat(pt[1])))
                    }
                }
                context.addPath(path)
                context.strokePath()
            } else {
                context.strokeLineSegments(between: [CGPoint(x: x, y: y), CGPoint(x: x + w, y: y + h)])
            }

        case "text":
            if let text = elem.text, !text.isEmpty {
                let font = NSFont.systemFont(ofSize: max(10, min(16, h > 0 ? h : 12)), weight: .medium)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: strokeColor
                ]
                text.draw(at: CGPoint(x: x, y: y), withAttributes: attrs)
            }

        default:
            context.stroke(elemRect)
        }
    }

    nonisolated private static func parseColor(_ hex: String?) -> NSColor? {
        guard let hex, hex.hasPrefix("#") else { return nil }
        let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var intVal: UInt64 = 0
        guard Scanner(string: clean).scanHexInt64(&intVal) else { return nil }

        let r, g, b, a: CGFloat
        switch clean.count {
        case 3:
            r = CGFloat((intVal >> 8) & 0xF) / 15.0
            g = CGFloat((intVal >> 4) & 0xF) / 15.0
            b = CGFloat(intVal & 0xF) / 15.0
            a = 1.0
        case 6:
            r = CGFloat((intVal >> 16) & 0xFF) / 255.0
            g = CGFloat((intVal >> 8) & 0xFF) / 255.0
            b = CGFloat(intVal & 0xFF) / 255.0
            a = 1.0
        case 8:
            r = CGFloat((intVal >> 24) & 0xFF) / 255.0
            g = CGFloat((intVal >> 16) & 0xFF) / 255.0
            b = CGFloat((intVal >> 8) & 0xFF) / 255.0
            a = CGFloat(intVal & 0xFF) / 255.0
        default:
            return nil
        }
        return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    @MainActor
    private func renderFallback(targetSize: CGSize, elementCount: Int) -> NSImage {
        CardDrawingContext.renderBitmap(targetSize: targetSize) { _, bounds in
            let accessory = elementCount > 0 ? "\(elementCount) elements" : "Empty canvas"
            let contentTop = CardDrawingContext.drawHeader(badge: "EXCALIDRAW", accessory: accessory, in: bounds)

            let drawArea = NSRect(x: 16, y: contentTop + 4, width: bounds.width - 32, height: bounds.height - contentTop - 20)
            Self.drawCanvasGrid(in: drawArea)

            let font = NSFont.systemFont(ofSize: 12.0, weight: .medium)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.secondaryLabelColor
            ]
            let str = "✏️ Excalidraw Diagram"
            let size = (str as NSString).size(withAttributes: attrs)
            let rect = NSRect(
                x: (bounds.width - size.width) / 2,
                y: (bounds.height - size.height) / 2,
                width: size.width,
                height: size.height
            )
            str.draw(in: rect, withAttributes: attrs)
        }
    }

    struct ExcalidrawSchema: Codable {
        var type: String?
        var version: Int?
        var elements: [ExcalidrawElement]?
    }

    struct ExcalidrawElement: Codable {
        var id: String?
        var type: String?
        var x: Double?
        var y: Double?
        var width: Double?
        var height: Double?
        var strokeColor: String?
        var backgroundColor: String?
        var strokeWidth: Double?
        var text: String?
        var points: [[Double]]?
        var isDeleted: Bool?
    }
}

// MARK: - Bind Cover Renderer Coordinator Actor

/// Central coordinator for document preview card rendering and caching.
///
/// Dispatches rendering to format-specific engines and handles two-tier caching
/// via `BindCoverDiskCache`.
public actor BindCoverRenderer {
    public static let shared = BindCoverRenderer()

    private let logger = Logger(subsystem: "com.bind.app", category: "BindCoverRenderer")

    public let diskCache: BindCoverDiskCache
    private var renderers: [DocumentKind: any BindPreviewCardRendererProtocol]

    public init(diskCache: BindCoverDiskCache? = nil) {
        self.diskCache = diskCache ?? .shared
        self.renderers = [
            .markdown: MarkdownPreviewRenderer(),
            .plainText: PlainTextPreviewRenderer(),
            .pdf: PDFPreviewRenderer(),
            .html: HTMLPreviewRenderer(),
            .excalidraw: ExcalidrawPreviewRenderer()
        ]
    }

    public func register(_ renderer: any BindPreviewCardRendererProtocol) {
        renderers[renderer.supportedKind] = renderer
    }

    // MARK: - Unified Preview API

    // MARK: - Bounded input

    nonisolated static let textInputLimit = 16 * 1024
    nonisolated static let excalidrawInputLimit = 2 * 1024 * 1024
    nonisolated static let maxConcurrent = 3

    /// Reads only what a renderer needs: a UTF-8-safe head of text, a mapped PDF, a size-capped Excalidraw file.
    nonisolated static func readInput(url: URL, kind: DocumentKind) throws -> Data {
        switch kind {
        case .pdf:
            return try Data(contentsOf: url, options: .alwaysMapped)
        case .excalidraw:
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= excalidrawInputLimit else { throw BindPreviewError.unreadableContent("file too large") }
            return try Data(contentsOf: url)
        default:
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return trimmedToUTF8(try handle.read(upToCount: textInputLimit) ?? Data())
        }
    }

    /// Drops a trailing partial UTF-8 sequence left by cutting at a byte limit (at most 3 bytes).
    nonisolated static func trimmedToUTF8(_ data: Data) -> Data {
        for cut in 0...min(3, data.count) {
            let head = data.prefix(data.count - cut)
            if String(data: head, encoding: .utf8) != nil { return Data(head) }
        }
        return data
    }

    // MARK: - Concurrency gate

    private var inFlight = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func acquire() async {
        if inFlight < Self.maxConcurrent { inFlight += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty { inFlight -= 1 } else { waiters.removeFirst().resume() }   // slot passes to the next waiter
    }

    // MARK: - Unified Preview API

    /// Retrieves or renders a preview image for a storage item.
    ///
    /// Cache hit (memory, disk) returns immediately. A miss reads a bounded input off the actor (at most
    /// `maxConcurrent` in flight), renders it and stores the result. Failures leave a `.none` marker next to the
    /// cache key so a bad file costs once, not on every launch; editing the file changes the key and clears it.
    public func preview(
        for item: BindStorageItem,
        content: Data? = nil,
        targetSize: CGSize = CGSize(width: 400, height: 300)
    ) async throws -> NSImage {
        let key = BindCoverDiskCache.cacheKey(for: item, targetSize: targetSize)
        let maxDim = Int(max(targetSize.width, targetSize.height) * 2.0)

        if let cached = await diskCache.image(forKey: key, maxPixelSize: maxDim) {
            if cached.size != targetSize { cached.size = targetSize }
            return cached
        }
        let marker = diskCache.fileURL(forKey: key).deletingPathExtension().appendingPathExtension("none")
        if FileManager.default.fileExists(atPath: marker.path) { throw BindPreviewError.renderFailed("previously failed") }

        await acquire()
        defer { release() }
        try Task.checkCancellation()

        do {
            let image: NSImage
            if item.kind == .other || item.kind == .image {
                guard let url = item.fileURL else { throw BindPreviewError.unsupportedFormat(item.kind.rawValue) }
                image = try await Self.systemThumbnail(url: url, size: targetSize)
            } else {
                let payload: Data
                if let content {
                    payload = item.kind == .pdf || item.kind == .excalidraw ? content : Self.trimmedToUTF8(content.prefix(Self.textInputLimit))
                } else if let fileURL = item.fileURL, FileManager.default.fileExists(atPath: fileURL.path) {
                    let kind = item.kind
                    payload = try await Task.detached(priority: .utility) { try Self.readInput(url: fileURL, kind: kind) }.value
                } else {
                    payload = try await BindStorageProvider.shared.readContent(of: item)
                }
                try Task.checkCancellation()
                image = try await render(data: payload, kind: item.kind, targetSize: targetSize)
            }
            try await diskCache.store(image, forKey: key)
            return image
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            FileManager.default.createFile(atPath: marker.path, contents: nil)
            throw error
        }
    }

    /// System thumbnail (images, fonts, archives, anything QuickLook knows); off the main thread.
    private nonisolated static func systemThumbnail(url: URL, size: CGSize) async throws -> NSImage {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: size, scale: 1, representationTypes: .thumbnail)
        let rep = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
        return rep.nsImage
    }

    /// Renders raw data directly using a format-specific renderer without touching the cache.
    public func render(
        data: Data,
        kind: DocumentKind,
        targetSize: CGSize = CGSize(width: 400, height: 300)
    ) async throws -> NSImage {
        if let renderer = renderers[kind] {
            return try await renderer.renderPreview(content: data, targetSize: targetSize)
        }
        // Fallback to plain text renderer
        if let fallback = renderers[.plainText] {
            return try await fallback.renderPreview(content: data, targetSize: targetSize)
        }
        throw BindPreviewError.unsupportedFormat(kind.rawValue)
    }

    /// Invalidates cached covers for a specific storage item.
    public func invalidate(for item: BindStorageItem, targetSize: CGSize = CGSize(width: 400, height: 300)) async throws {
        let key = BindCoverDiskCache.cacheKey(for: item, targetSize: targetSize)
        try await diskCache.removeImage(forKey: key)
    }
}
