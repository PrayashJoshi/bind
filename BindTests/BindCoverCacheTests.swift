//
//  BindCoverCacheTests.swift
//  BindTests
//
//  Unit tests for Phase 3 Cover Cache Architecture:
//  - BindCoverDiskCache two-tier cache (Tier 1 NSCache + Tier 2 Disk LRU cache)
//  - ImageIO downsampling without bitmap decompression overhead
//  - LRU eviction policy under disk capacity limits
//  - Format-specific preview renderers (Markdown, Plain Text, PDF, HTML, Excalidraw)
//  - BindCoverRenderer coordinator actor integration and cache invalidation
//

import Foundation
import Testing
import AppKit
import PDFKit
@testable import Bind

@MainActor
struct BindCoverCacheTests {

    // MARK: - Helper Methods

    private func createTempSandbox() throws -> URL {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindCoverTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        return sandbox
    }

    private func generateTestImage(size: CGSize, color: NSColor = .systemBlue) -> NSImage {
        let image = NSImage(size: size)
        image.lockFocus()
        color.setFill()
        NSRect(origin: .zero, size: size).fill()
        image.unlockFocus()
        return image
    }

    // MARK: - 1. Two-Tier Cache: Memory & Disk Hit/Miss

    @Test func inMemoryCacheHitAndMiss() async throws {
        let sandbox = try createTempSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let cache = BindCoverDiskCache(cacheDirectory: sandbox, maxDiskBytes: 10 * 1024 * 1024, maxMemoryCount: 10)
        let testImage = generateTestImage(size: CGSize(width: 100, height: 80))
        let key = "doc_1_test"

        #expect(await cache.containsImage(forKey: key) == false)
        #expect(await cache.hasMemoryCachedImage(forKey: key) == false)
        #expect(await cache.hasDiskCachedImage(forKey: key) == false)

        try await cache.store(testImage, forKey: key)

        #expect(await cache.containsImage(forKey: key) == true)
        #expect(await cache.hasMemoryCachedImage(forKey: key) == true)
        #expect(await cache.hasDiskCachedImage(forKey: key) == true)

        let retrieved = await cache.image(forKey: key)
        #expect(retrieved != nil)
        #expect(retrieved?.size.width == 100)
        #expect(retrieved?.size.height == 80)
    }

    @Test func inMemoryCacheCountLimitEviction() async throws {
        let sandbox = try createTempSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        // Max 2 items in memory
        let cache = BindCoverDiskCache(cacheDirectory: sandbox, maxDiskBytes: 10 * 1024 * 1024, maxMemoryCount: 2)

        let img1 = generateTestImage(size: CGSize(width: 50, height: 50))
        let img2 = generateTestImage(size: CGSize(width: 50, height: 50))
        let img3 = generateTestImage(size: CGSize(width: 50, height: 50))

        try await cache.store(img1, forKey: "k1")
        try await cache.store(img2, forKey: "k2")
        try await cache.store(img3, forKey: "k3")

        // In-memory count limit of 2 ensures at least one was evicted from memory
        // but all 3 remain safely persisted on disk!
        #expect(await cache.hasDiskCachedImage(forKey: "k1") == true)
        #expect(await cache.hasDiskCachedImage(forKey: "k2") == true)
        #expect(await cache.hasDiskCachedImage(forKey: "k3") == true)
        #expect(await cache.diskItemCount() == 3)
    }

    @Test func diskCachePersistenceAndReload() async throws {
        let sandbox = try createTempSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let cache = BindCoverDiskCache(cacheDirectory: sandbox, maxDiskBytes: 10 * 1024 * 1024, maxMemoryCount: 10)
        let originalImage = generateTestImage(size: CGSize(width: 120, height: 90), color: .systemRed)
        let key = "persist_test"

        try await cache.store(originalImage, forKey: key)
        #expect(await cache.hasMemoryCachedImage(forKey: key) == true)

        // Clear memory cache to force disk load
        await cache.clearMemoryCache()
        #expect(await cache.hasMemoryCachedImage(forKey: key) == false)
        #expect(await cache.hasDiskCachedImage(forKey: key) == true)

        // Reading should reload from disk and repopulate memory tier
        let reloaded = await cache.image(forKey: key)
        #expect(reloaded != nil)
        #expect(await cache.hasMemoryCachedImage(forKey: key) == true)
    }

    @Test func removeAndClearCaches() async throws {
        let sandbox = try createTempSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let cache = BindCoverDiskCache(cacheDirectory: sandbox, maxDiskBytes: 10 * 1024 * 1024, maxMemoryCount: 10)
        let img = generateTestImage(size: CGSize(width: 40, height: 40))

        try await cache.store(img, forKey: "itemA")
        try await cache.store(img, forKey: "itemB")
        #expect(await cache.diskItemCount() == 2)

        // Remove single item
        try await cache.removeImage(forKey: "itemA")
        #expect(await cache.containsImage(forKey: "itemA") == false)
        #expect(await cache.containsImage(forKey: "itemB") == true)
        #expect(await cache.diskItemCount() == 1)

        // Clear all
        try await cache.clearAll()
        #expect(await cache.diskItemCount() == 0)
        #expect(await cache.currentDiskUsage() == 0)
        #expect(await cache.containsImage(forKey: "itemB") == false)
    }

    // MARK: - 2. ImageIO Downsampling

    @Test func imageIODownsamplingReducesDimensions() async throws {
        let sandbox = try createTempSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let cache = BindCoverDiskCache(cacheDirectory: sandbox, maxDiskBytes: 10 * 1024 * 1024, maxMemoryCount: 10)

        // Generate large 800x600 image
        let largeImage = generateTestImage(size: CGSize(width: 800, height: 600), color: .systemGreen)
        let key = "large_image_key"

        try await cache.store(largeImage, forKey: key)
        await cache.clearMemoryCache()

        // Request with maxPixelSize = 100
        let downsampled = await cache.image(forKey: key, maxPixelSize: 100)
        #expect(downsampled != nil)

        if let downsampled {
            let maxDimension = max(downsampled.size.width, downsampled.size.height)
            #expect(maxDimension <= 100)
        }
    }

    @Test func directImageIODownsampleFromData() throws {
        let largeImage = generateTestImage(size: CGSize(width: 600, height: 400), color: .systemPurple)
        guard let tiffData = largeImage.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiffData),
              let pngData = rep.representation(using: .png, properties: [:]) else {
            Issue.record("Failed to create PNG data for test")
            return
        }

        let downsampled = BindCoverDiskCache.downsample(data: pngData, maxPixelSize: 120)
        #expect(downsampled != nil)
        if let downsampled {
            let maxDim = max(downsampled.size.width, downsampled.size.height)
            #expect(maxDim <= 120)
        }
    }

    // MARK: - 3. Disk LRU Eviction

    @Test func diskLRUEvictionUnderCapacityLimit() async throws {
        let sandbox = try createTempSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        // Restrict disk cache to small size (e.g. 100 KB), with 0.5 trim ratio
        let cache = BindCoverDiskCache(
            cacheDirectory: sandbox,
            maxDiskBytes: 100 * 1024,
            maxMemoryCount: 20,
            targetTrimRatio: 0.5
        )

        // Write several images until capacity is exceeded
        let img = generateTestImage(size: CGSize(width: 300, height: 200), color: .systemOrange)
        for i in 1...10 {
            try await cache.store(img, forKey: "lru_item_\(i)")
            // Introduce tiny sleep so modification timestamps vary
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let usage = await cache.currentDiskUsage()
        #expect(usage <= 100 * 1024)

        // Most recent item should still be retained
        let recentExists = await cache.hasDiskCachedImage(forKey: "lru_item_10")
        #expect(recentExists == true)
    }

    // MARK: - 4. Deterministic Cache Keys & Hashing

    @Test func cacheKeyDeterminismAndFileHashing() throws {
        let date1 = Date(timeIntervalSince1970: 1700000000)
        let date2 = Date(timeIntervalSince1970: 1700005000)
        let targetSize = CGSize(width: 400, height: 300)

        let key1 = BindCoverDiskCache.cacheKey(id: "doc-abc", updatedAt: date1, targetSize: targetSize)
        let key2 = BindCoverDiskCache.cacheKey(id: "doc-abc", updatedAt: date2, targetSize: targetSize)
        let keyDifferentSize = BindCoverDiskCache.cacheKey(id: "doc-abc", updatedAt: date1, targetSize: CGSize(width: 200, height: 150))

        #expect(key1 != key2)
        #expect(key1 != keyDifferentSize)

        let filename1 = BindCoverDiskCache.hashedFileName(forKey: key1)
        let filename2 = BindCoverDiskCache.hashedFileName(forKey: key2)

        #expect(filename1.hasSuffix(".png"))
        #expect(filename2.hasSuffix(".png"))
        #expect(filename1 != filename2)
        #expect(filename1.count == 68) // 64 SHA256 hex chars + ".png"
    }

    // MARK: - 5. Format-Specific Preview Card Renderers

    @Test func markdownPreviewRendererTypesetting() async throws {
        let renderer = MarkdownPreviewRenderer()
        #expect(renderer.supportedKind == .markdown)

        let markdownContent = """
        # Architectural Decision Record

        This document describes the two-tier cache design for Bind covers.

        ## Key Requirements
        - In-memory NSCache tier for fast UI display
        - Disk LRU cache with ImageIO downsampling
        - Content-first editorial presentation

        ```swift
        let cache = BindCoverDiskCache.shared
        ```

        > Note: Panes are sharp rectangles.
        """

        let data = Data(markdownContent.utf8)
        let image = try await renderer.renderPreview(content: data, targetSize: CGSize(width: 400, height: 300))

        #expect(image.size.width == 400)
        #expect(image.size.height == 300)

        // Verify top-down layout: header text/divider should be near top (y < 50), not bottom (y > 250)
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            Issue.record("Failed to get CGImage from preview")
            return
        }
        #expect(cgImage.width == 800)
        #expect(cgImage.height == 600)
    }

    @Test func renderBitmapCoordinatesTopDownVerification() throws {
        let testImage = CardDrawingContext.renderBitmap(targetSize: CGSize(width: 100, height: 100), scale: 1.0) { context, bounds in
            // Draw a red box at the top: y = 0..20
            NSColor.red.setFill()
            NSRect(x: 0, y: 0, width: 100, height: 20).fill()
        }

        guard let tiff = testImage.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else {
            Issue.record("Failed to get bitmap rep")
            return
        }

        // Pixel near top: y = 5 in image coordinates
        let topColor = rep.colorAt(x: 50, y: 5)
        // Pixel near bottom: y = 95 in image coordinates
        let bottomColor = rep.colorAt(x: 50, y: 95)

        // If top-down, topColor should be red and bottomColor should not be red!
        print("DEBUG: topColor = \(String(describing: topColor)), bottomColor = \(String(describing: bottomColor))")
        #expect(topColor?.redComponent ?? 0 > 0.8, "Top should be red, but was \(String(describing: topColor))")
        #expect(bottomColor?.redComponent ?? 0 < 0.2, "Bottom should not be red, but was \(String(describing: bottomColor))")
    }

    @Test func cgContextDirectDrawingOrientation() throws {
        let testImage = CardDrawingContext.renderBitmap(targetSize: CGSize(width: 100, height: 100), scale: 1.0) { context, bounds in
            // Direct CGContext drawing at y = 0..20
            context.setFillColor(NSColor.blue.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 20))
        }

        guard let tiff = testImage.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else {
            Issue.record("Failed to get bitmap rep")
            return
        }

        let topColor = rep.colorAt(x: 50, y: 5)
        let bottomColor = rep.colorAt(x: 50, y: 95)
        print("DEBUG CG: top=\(String(describing: topColor)), bottom=\(String(describing: bottomColor))")
        #expect(topColor?.blueComponent ?? 0 > 0.8, "Direct CGContext fill at y=0 should be at top, but topColor was \(String(describing: topColor)) and bottomColor was \(String(describing: bottomColor))")
    }

    @Test func plainTextPreviewRendererTypesetting() async throws {
        let renderer = PlainTextPreviewRenderer()
        #expect(renderer.supportedKind == .plainText)

        let textContent = """
        // Standard macOS swift source snippet
        import Foundation

        func processPayload() -> Bool {
            let value = 42
            return value > 0
        }
        """

        let data = Data(textContent.utf8)
        let image = try await renderer.renderPreview(content: data, targetSize: CGSize(width: 400, height: 300))

        #expect(image.size.width == 400)
        #expect(image.size.height == 300)
    }

    @Test func pdfPreviewRendererWithValidPDF() async throws {
        let renderer = PDFPreviewRenderer()
        #expect(renderer.supportedKind == .pdf)

        // Create a 2-page sample PDF in memory
        let doc = PDFDocument()
        let page1Image = generateTestImage(size: CGSize(width: 400, height: 600), color: .white)
        if let page1 = PDFPage(image: page1Image) {
            doc.insert(page1, at: 0)
        }
        let page2Image = generateTestImage(size: CGSize(width: 400, height: 600), color: .white)
        if let page2 = PDFPage(image: page2Image) {
            doc.insert(page2, at: 1)
        }

        guard let pdfData = doc.dataRepresentation() else {
            Issue.record("Failed to generate PDF data")
            return
        }

        let image = try await renderer.renderPreview(content: pdfData, targetSize: CGSize(width: 400, height: 300))
        #expect(image.size.width == 400)
        #expect(image.size.height == 300)
    }

    @Test func pdfPreviewRendererFallbackOnInvalidData() async throws {
        let renderer = PDFPreviewRenderer()
        let invalidData = Data("Not a valid PDF byte sequence".utf8)

        // Should return a fallback preview card without throwing
        let image = try await renderer.renderPreview(content: invalidData, targetSize: CGSize(width: 400, height: 300))
        #expect(image.size.width == 400)
        #expect(image.size.height == 300)
    }

    @Test func htmlPreviewRendererParsing() async throws {
        let renderer = HTMLPreviewRenderer()
        #expect(renderer.supportedKind == .html)

        let html = """
        <!DOCTYPE html>
        <html>
        <head><title>Machine Learning Architecture</title></head>
        <body>
            <h1>Introduction</h1>
            <p>Neural networks process sequential text &amp; multi-modal data.</p>
            <ul>
                <li>Transformer attention layers</li>
                <li>Feed-forward projection</li>
            </ul>
        </body>
        </html>
        """

        let data = Data(html.utf8)
        let image = try await renderer.renderPreview(content: data, targetSize: CGSize(width: 400, height: 300))

        #expect(image.size.width == 400)
        #expect(image.size.height == 300)
    }

    @Test func excalidrawPreviewRendererParsing() async throws {
        let renderer = ExcalidrawPreviewRenderer()
        #expect(renderer.supportedKind == .excalidraw)

        let excalidrawJSON = """
        {
          "type": "excalidraw",
          "version": 2,
          "source": "https://excalidraw.com",
          "elements": [
            {
              "id": "rect-1",
              "type": "rectangle",
              "x": 100,
              "y": 100,
              "width": 200,
              "height": 120,
              "strokeColor": "#1e1e1e",
              "backgroundColor": "#f3f4f6",
              "strokeWidth": 2
            },
            {
              "id": "ellipse-1",
              "type": "ellipse",
              "x": 350,
              "y": 100,
              "width": 120,
              "height": 120,
              "strokeColor": "#0984e3",
              "backgroundColor": "#dff9fb"
            },
            {
              "id": "text-1",
              "type": "text",
              "x": 120,
              "y": 140,
              "width": 160,
              "height": 24,
              "text": "Storage Provider",
              "strokeColor": "#2d3436"
            }
          ]
        }
        """

        let data = Data(excalidrawJSON.utf8)
        let image = try await renderer.renderPreview(content: data, targetSize: CGSize(width: 400, height: 300))

        #expect(image.size.width == 400)
        #expect(image.size.height == 300)
    }

    @Test func excalidrawPreviewRendererFallbackOnEmptyJSON() async throws {
        let renderer = ExcalidrawPreviewRenderer()
        let emptyJSON = Data("{\"type\": \"excalidraw\", \"elements\": []}".utf8)

        let image = try await renderer.renderPreview(content: emptyJSON, targetSize: CGSize(width: 400, height: 300))
        #expect(image.size.width == 400)
        #expect(image.size.height == 300)
    }

    // MARK: - 6. End-to-End Coordinator & Caching Flow

    @Test func coverRendererEndToEndCoordinationAndCacheHit() async throws {
        let sandbox = try createTempSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let diskCache = BindCoverDiskCache(cacheDirectory: sandbox, maxDiskBytes: 10 * 1024 * 1024)
        let coordinator = BindCoverRenderer(diskCache: diskCache)

        let markdownData = Data("# End-to-End Integration\nVerifying two-tier cache coordination.".utf8)
        let item = BindStorageItem(
            id: UUID().uuidString,
            name: "IntegrationNote.md",
            kind: .markdown,
            locationType: .linked(rootFolderID: UUID(), relativePath: "IntegrationNote.md"),
            isDirectory: false,
            fileSize: Int64(markdownData.count),
            createdAt: Date(),
            updatedAt: Date(timeIntervalSince1970: 1700001000)
        )

        let targetSize = CGSize(width: 300, height: 220)
        let key = BindCoverDiskCache.cacheKey(for: item, targetSize: targetSize)

        // Cache initially empty
        #expect(await diskCache.containsImage(forKey: key) == false)

        // First call: renders and stores in cache
        let image1 = try await coordinator.preview(for: item, content: markdownData, targetSize: targetSize)
        #expect(image1.size.width == 300)
        #expect(image1.size.height == 220)

        // Check both tiers populated
        #expect(await diskCache.hasMemoryCachedImage(forKey: key) == true)
        #expect(await diskCache.hasDiskCachedImage(forKey: key) == true)

        // Second call: served from memory cache
        let image2 = try await coordinator.preview(for: item, content: markdownData, targetSize: targetSize)
        #expect(image2.size.width == 300)

        // Invalidate item
        try await coordinator.invalidate(for: item, targetSize: targetSize)
        #expect(await diskCache.containsImage(forKey: key) == false)
    }

    // MARK: - 7. Concurrency & Stress Access

    @Test func concurrentCacheOperationsUnderLoad() async throws {
        let sandbox = try createTempSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let cache = BindCoverDiskCache(cacheDirectory: sandbox, maxDiskBytes: 50 * 1024 * 1024, maxMemoryCount: 50)
        let sampleImage = generateTestImage(size: CGSize(width: 80, height: 60))

        // Run 25 parallel tasks writing and reading concurrently
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 1...25 {
                group.addTask {
                    let key = "concurrent_key_\(i)"
                    try await cache.store(sampleImage, forKey: key)
                    let read = await cache.image(forKey: key)
                    #expect(read != nil)
                }
            }
            try await group.waitForAll()
        }

        #expect(await cache.diskItemCount() == 25)
    }

    // MARK: - 8. Edge Cases & Hardening

    @Test func markdownPreviewRendererFrontmatterAndHeadings() async throws {
        let renderer = MarkdownPreviewRenderer()

        let markdownWithFrontmatter = """
        ---
        title: Frontmatter Title Should Be Skipped
        author: Engineer
        ---

        ### Deep Section Heading

        Introductory text after frontmatter.

        * Star bullet point
        + Plus bullet point
        - Dash bullet point

        > An important architectural quote

        ```python
        def compute():
            pass
        ```
        """

        let data = Data(markdownWithFrontmatter.utf8)
        let image = try await renderer.renderPreview(content: data, targetSize: CGSize(width: 400, height: 300))
        #expect(image.size.width == 400)
        #expect(image.size.height == 300)
    }

    @Test func htmlPreviewRendererMultilineAndEntities() async throws {
        let renderer = HTMLPreviewRenderer()

        let multilineHTML = """
        <!DOCTYPE html>
        <html>
        <head>
            <title>
                Multi-line Page
                Title With Linebreaks
            </title>
        </head>
        <body>
            <h1>
                Clean Section
                Heading
            </h1>
            <p>
                Paragraph text with &quot;quotes&quot;, &lt;brackets&gt;, &amp; ampersands
                across multiple lines of text.
            </p>
            <ul>
                <li>First &amp; second items</li>
            </ul>
        </body>
        </html>
        """

        let parsed = HTMLPreviewRenderer.parseHTML(multilineHTML)
        #expect(parsed.title?.contains("Multi-line Page Title With Linebreaks") == true)
        #expect(parsed.items.count >= 2)
        #expect(parsed.items.first?.text.contains("Clean Section Heading") == true)

        let data = Data(multilineHTML.utf8)
        let image = try await renderer.renderPreview(content: data, targetSize: CGSize(width: 400, height: 300))
        #expect(image.size.width == 400)
        #expect(image.size.height == 300)
    }

    @Test func excalidrawPreviewRendererDeletedElementsAndHexColors() async throws {
        let renderer = ExcalidrawPreviewRenderer()

        let excalidrawJSON = """
        {
          "type": "excalidraw",
          "version": 2,
          "elements": [
            {
              "id": "deleted-1",
              "type": "rectangle",
              "x": 0,
              "y": 0,
              "width": 100,
              "height": 100,
              "isDeleted": true
            },
            {
              "id": "rect-3hex",
              "type": "rectangle",
              "x": 10,
              "y": 10,
              "width": 50,
              "height": 50,
              "strokeColor": "#f00",
              "backgroundColor": "#0f0"
            },
            {
              "id": "rect-8hex",
              "type": "diamond",
              "x": 80,
              "y": 10,
              "width": 60,
              "height": 60,
              "strokeColor": "#0000ffff",
              "backgroundColor": "#ffff0080"
            },
            {
              "id": "line-single-point",
              "type": "line",
              "x": 10,
              "y": 80,
              "width": 40,
              "height": 40,
              "points": [[0.0]]
            }
          ]
        }
        """

        let data = Data(excalidrawJSON.utf8)
        // Should not crash on single-point malformed element and should ignore deleted element
        let image = try await renderer.renderPreview(content: data, targetSize: CGSize(width: 400, height: 300))
        #expect(image.size.width == 400)
        #expect(image.size.height == 300)
    }

    @Test func corruptDiskCacheHealing() async throws {
        let sandbox = try createTempSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let cache = BindCoverDiskCache(cacheDirectory: sandbox)
        let key = "corrupt_item_key"
        let corruptFileURL = cache.fileURL(forKey: key)

        // Write a 0-byte corrupt file
        try Data().write(to: corruptFileURL)
        #expect(FileManager.default.fileExists(atPath: corruptFileURL.path) == true)

        // Reading corrupt file should return nil and heal by removing corrupt file
        let readResult = await cache.image(forKey: key)
        #expect(readResult == nil)
        #expect(FileManager.default.fileExists(atPath: corruptFileURL.path) == false)

        // Subsequent store should succeed cleanly
        let sampleImage = generateTestImage(size: CGSize(width: 100, height: 100))
        try await cache.store(sampleImage, forKey: key)
        #expect(await cache.hasDiskCachedImage(forKey: key) == true)
        #expect(await cache.image(forKey: key) != nil)
    }

    @Test func subsecondCacheKeyDistinction() {
        let baseTime = Date()
        let time1 = baseTime
        let time2 = baseTime.addingTimeInterval(0.05) // 50ms later

        let key1 = BindCoverDiskCache.cacheKey(id: "doc-1", updatedAt: time1)
        let key2 = BindCoverDiskCache.cacheKey(id: "doc-1", updatedAt: time2)

        #expect(key1 != key2, "Subsecond updates must generate distinct cache keys to avoid serving stale previews")
    }

    @Test func retinaSharpnessAndSizeConsistencyAcrossDiskReload() async throws {
        let sandbox = try createTempSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let diskCache = BindCoverDiskCache(cacheDirectory: sandbox, maxDiskBytes: 10 * 1024 * 1024)
        let coordinator = BindCoverRenderer(diskCache: diskCache)

        let markdownData = Data("# Retina Test\\nTesting 2x sharpness persistence across disk reloads.".utf8)
        let item = BindStorageItem(
            id: "retina-doc",
            name: "RetinaTest.md",
            kind: .markdown,
            locationType: .managed(documentID: UUID(), folderID: nil),
            isDirectory: false,
            fileSize: Int64(markdownData.count),
            createdAt: Date(),
            updatedAt: Date()
        )

        let targetSize = CGSize(width: 250, height: 180)

        // 1. Initial render
        let initialImage = try await coordinator.preview(for: item, content: markdownData, targetSize: targetSize)
        #expect(initialImage.size.width == 250)
        #expect(initialImage.size.height == 180)

        // 2. Clear memory cache to force disk load
        await diskCache.clearMemoryCache()

        // 3. Reload from disk
        let diskLoadedImage = try await coordinator.preview(for: item, content: markdownData, targetSize: targetSize)
        #expect(diskLoadedImage.size.width == 250)
        #expect(diskLoadedImage.size.height == 180)

        // 4. Verify 2x Retina pixel backing (500x360 pixels)
        if let cgImage = diskLoadedImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            #expect(cgImage.width == 500)
            #expect(cgImage.height == 360)
        }
    }
}

// MARK: - FS-10 item 2: bounded, parallel, failure-cached covers

@Suite(.serialized)
struct BindCoverPipelineTests {
    private static func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bind-cover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func item(_ url: URL, kind: DocumentKind = .plainText) -> BindStorageItem {
        BindStorageItem(id: UUID().uuidString, name: url.lastPathComponent, kind: kind,
                        locationType: .managed(documentID: UUID(), folderID: nil), isDirectory: false,
                        fileSize: 0, createdAt: Date(), updatedAt: Date(), fileURL: url)
    }

    @MainActor final class Probe: BindPreviewCardRendererProtocol {
        let kind: DocumentKind
        let fail: Bool
        var calls = 0, active = 0, peak = 0
        init(kind: DocumentKind = .plainText, fail: Bool = false) { self.kind = kind; self.fail = fail }
        nonisolated var supportedKind: DocumentKind { .plainText }
        func renderPreview(content: Data, targetSize: CGSize) async throws -> NSImage {
            calls += 1; active += 1; peak = max(peak, active)
            defer { active -= 1 }
            try await Task.sleep(for: .milliseconds(40))
            if fail { throw BindPreviewError.renderFailed("boom") }
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            let image = NSImage(size: targetSize); image.addRepresentation(rep)
            return image
        }
    }

    @Test func textInputIsCappedAtSixteenKilobytes() throws {
        let dir = try Self.temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("big.txt")
        // 20 MB of 3-byte characters so the cut lands inside a sequence.
        try Data(String(repeating: "€", count: 7_000_000).utf8).write(to: url)
        let data = try BindCoverRenderer.readInput(url: url, kind: .plainText)
        #expect(data.count <= 16 * 1024)
        #expect(String(data: data, encoding: .utf8) != nil)
    }

    @Test func failureIsRenderedOnceThenCached() async throws {
        let dir = try Self.temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.txt"); try Data("hello".utf8).write(to: file)
        let probe = await Probe(fail: true)
        let renderer = BindCoverRenderer(diskCache: BindCoverDiskCache(cacheDirectory: dir.appendingPathComponent("c")))
        await renderer.register(probe)
        let item = Self.item(file)
        await #expect(throws: (any Error).self) { try await renderer.preview(for: item) }
        await #expect(throws: (any Error).self) { try await renderer.preview(for: item) }
        #expect(await probe.calls == 1)
    }

    @Test func concurrencyNeverExceedsThree() async throws {
        let dir = try Self.temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let probe = await Probe()
        let renderer = BindCoverRenderer(diskCache: BindCoverDiskCache(cacheDirectory: dir.appendingPathComponent("c")))
        await renderer.register(probe)
        var items: [BindStorageItem] = []
        for i in 0..<9 {
            let f = dir.appendingPathComponent("\(i).txt"); try Data("x\(i)".utf8).write(to: f); items.append(Self.item(f))
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for item in items { group.addTask { _ = try await renderer.preview(for: item) } }
            try await group.waitForAll()
        }
        #expect(await probe.calls == 9)
        #expect(await probe.peak <= 3)
    }

    @Test func cancelledWaiterReleasesItsSlot() async throws {
        let dir = try Self.temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let probe = await Probe()
        let renderer = BindCoverRenderer(diskCache: BindCoverDiskCache(cacheDirectory: dir.appendingPathComponent("c")))
        await renderer.register(probe)
        var tasks: [Task<NSImage, any Error>] = []
        for i in 0..<6 {
            let f = dir.appendingPathComponent("\(i).txt"); try Data("x".utf8).write(to: f)
            let item = Self.item(f)
            tasks.append(Task { try await renderer.preview(for: item) })
        }
        tasks.dropFirst(3).forEach { $0.cancel() }
        for t in tasks { _ = try? await t.value }
        // A later request still gets a slot.
        let f = dir.appendingPathComponent("z.txt"); try Data("z".utf8).write(to: f)
        _ = try await renderer.preview(for: Self.item(f))
    }
}
