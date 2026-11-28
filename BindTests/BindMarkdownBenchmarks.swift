import AppKit
import Foundation
import Testing
@testable import Bind

/// Opt-in (`BIND_RUN_BENCHMARKS=1`): the Markdown surface hosted in an off-screen window that is never ordered front.
/// Measured in Release.
@MainActor @Suite("Markdown benchmarks", .serialized)
struct BindMarkdownBenchmarks {
    /// Prose-heavy Markdown with a callout and code block every 4th section and a table every 8th, of roughly `bytes` size.
    static func fixture(bytes: Int) -> String {
        var out = "# Benchmark note\n\n"
        var i = 0
        let prose = "The quick brown fox jumps over the lazy dog while the river stone amber quiet lantern orchard signal drifts past the old harbor. "
        while out.utf8.count < bytes {
            out += "## Section \(i)\n\n"
            for p in 0..<3 { out += "Paragraph \(i).\(p) with **bold**, *italic*, `code`, a [link](https://example.com/\(i)) and [[Note \(i)]]. " + String(repeating: prose, count: 3) + "\n\n" }
            out += "- item one\n- [ ] task \(i)\n- [x] done \(i)\n\n"
            if i % 4 == 0 { out += "> [!tip] Tip \(i)\n> Callout body.\n\n```swift\nlet value\(i) = \(i) * 2\n```\n\n" }
            if i % 8 == 0 { out += "| a | b |\n|---|---|\n| \(i) | x |\n\n" }
            i += 1
        }
        return out
    }

    private func log(_ line: String) {
        print(line, terminator: "")
        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bind-bench.txt")
        if let h = try? FileHandle(forWritingTo: out) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: out) }
    }

    private func findTextView(in view: NSView) -> NSTextView? {
        if let tv = view as? NSTextView { return tv }
        for sub in view.subviews { if let tv = findTextView(in: sub) { return tv } }
        return nil
    }

    private func pump(_ seconds: TimeInterval) { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(seconds)) }

    private func spin(until cond: () -> Bool, timeout: TimeInterval = 20) {
        let end = Date().addingTimeInterval(timeout)
        while !cond(), Date() < end { pump(0.001) }
    }

    /// Time from attaching the surface to a window until the engine's text view holds the laid-out text.
    private func open(_ text: String) -> (ms: Double, surface: MarkdownSurface, window: NSWindow, textView: NSTextView)? {
        let session = DocumentSession(sourceID: UUID(), kind: .markdown)
        session.startEphemeral(text: text)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        let surface = MarkdownSurface(session: session)
        let clock = ContinuousClock()
        let start = clock.now
        window.contentView = surface.view
        surface.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        var found: NSTextView?
        spin(until: { found = findTextView(in: surface.view); return found?.string.utf16.count == text.utf16.count })
        guard let tv = found, tv.string == text else { return nil }
        let d = clock.now - start
        return (Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15, surface, window, tv)
    }

    @Test(.enabled(if: BindBenchmarks.enabled)) func openNote() async throws {
        for (label, bytes) in [("100 KB", 100_000), ("1 MB", 1_000_000)] {
            let text = Self.fixture(bytes: bytes)
            var samples: [Double] = []
            for i in 0..<5 {
                // Different words each time: the engine's block caches are keyed by text, so a repeat of the same note skips its parse.
                let opened = try #require(open(text.replacingOccurrences(of: "quick", with: "quick\(i)")))
                samples.append(opened.ms)
                await opened.surface.prepareForClose()
                opened.window.contentView = nil
            }
            samples.sort()
            log("BENCH markdown open \(label): min=\(String(format: "%.1f", samples[0])) ms p50=\(String(format: "%.1f", samples[2])) ms max=\(String(format: "%.1f", samples[4])) ms\n")
        }
    }

    /// A note with 10 embedded images opens, then pictures fill in. Uses
    /// Retina-screenshot sizes (3000 x 1900) to show the real cost. First open is cold, then warm.
    @Test(.enabled(if: BindBenchmarks.enabled)) func openNoteWithTenImages() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BindImgBench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir); SourceNameIndex.shared.replace(with: []) }
        var sources: [NamedSource] = []
        var text = "# Ten images\n\n"
        for i in 0..<10 {
            let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3000, pixelsHigh: 1900, bitsPerSample: 8, samplesPerPixel: 4,
                                                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let base = try #require(rep.bitmapData)
            for row in 0..<1900 { memset(base + row * rep.bytesPerRow, Int32((row * 7 + i * 31) & 0xFF), rep.bytesPerRow) }
            let url = dir.appendingPathComponent("Shot \(i).png")
            try #require(rep.representation(using: .png, properties: [:])).write(to: url)
            var source = NamedSource(id: UUID(), name: "Shot \(i)", ext: "png", kind: .image, folderKey: "f", rootKey: "r", lastOpenedAt: nil)
            source.fileURL = url
            sources.append(source)
            text += "Paragraph \(i) with some words around the picture.\n\n![[Shot \(i).png]]\n\n"
        }
        // Decode alone, one file, at three caps: tells whether the cost is the PNG itself or the engine.
        let probe = sources[0].fileURL!
        for cap in [2000, 1200, 600] {
            let clock = ContinuousClock(); let t0 = clock.now
            let src = CGImageSourceCreateWithURL(probe as CFURL, nil)!
            _ = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: cap] as CFDictionary)
            let d = clock.now - t0
            log("BENCH decode one 3000x1900 PNG, cap \(cap): \(String(format: "%.1f", Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)) ms\n")
        }
        SourceNameIndex.shared.replace(with: sources)
        for label in ["cold", "warm"] {
            let clock = ContinuousClock(); let t0 = clock.now
            let opened = try #require(open(text))
            // Not `spin`: a nested run loop inside a main-queue job never lets the decodes report back.
            for _ in 0..<2000 where BindImageProvider.isDecoding { try await Task.sleep(for: .milliseconds(1)) }
            let filled = clock.now - t0
            pump(0.2)
            log("BENCH markdown open with 10 images (\(label)): \(String(format: "%.1f", opened.ms)) ms, pictures in by \(String(format: "%.1f", Double(filled.components.seconds) * 1000 + Double(filled.components.attoseconds) / 1e15)) ms\n")
            await opened.surface.prepareForClose()
            opened.window.contentView = nil
        }
    }

    /// First open of a session, then four more notes of the same size with different text. Run alone so the process is cold.
    @Test(.enabled(if: BindBenchmarks.enabled)) func firstOpenOfASession() async throws {
        var times: [String] = []
        for i in 0..<5 {
            let opened = try #require(open("# Note \(i)\n\n" + Self.fixture(bytes: 21_000).replacingOccurrences(of: "quick", with: "quick\(i)")))
            times.append(String(format: "%.0f", opened.ms))
            await opened.surface.prepareForClose()
            opened.window.contentView = nil
        }
        log("BENCH markdown first open then four different 21 KB notes: \(times.joined(separator: ", ")) ms\n")
    }

    /// Opens a real note: `BIND_MD_FILE=/path/to/note.md`. Reports the first open and a second open of the same text.
    @Test(.enabled(if: BindBenchmarks.enabled && ProcessInfo.processInfo.environment["BIND_MD_FILE"] != nil))
    func openRealNote() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["BIND_MD_FILE"])
        let text = TextFileCodec.decode(try Data(contentsOf: URL(fileURLWithPath: path))).text
        var times: [String] = []
        for _ in 0..<3 {
            let opened = try #require(open(text))
            times.append(String(format: "%.0f", opened.ms))
            await opened.surface.prepareForClose()
            opened.window.contentView = nil
        }
        // App-like: dark, wide window, a restored deep position, then width changes (sidebar drags, window resizes).
        let session = DocumentSession(sourceID: UUID(), kind: .markdown)
        session.startEphemeral(text: text)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1500, height: 1000), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        let surface = MarkdownSurface(session: session)
        surface.restore(.text(utf16Offset: (text as NSString).length * 2 / 3))
        let clock = ContinuousClock()
        let start = clock.now
        window.contentView = surface.view
        var found: NSTextView?
        spin(until: { found = findTextView(in: surface.view); return found?.string == text })
        let restored = clock.now - start
        // Drawing is where table/code/callout fragments paint; an off-screen window never draws on its own.
        let drawStart = clock.now
        for _ in 0..<3 {
            if let rep = surface.view.bitmapImageRepForCachingDisplay(in: surface.view.bounds) { surface.view.cacheDisplay(in: surface.view.bounds, to: rep) }
        }
        let drawn = clock.now - drawStart
        log("BENCH markdown draw x3 (1500x1000): \(String(format: "%.0f", Double(drawn.components.seconds) * 1000 + Double(drawn.components.attoseconds) / 1e15)) ms\n")
        var resizes: [String] = []
        for w in [1400, 1300, 1200, 1100, 1000] {
            let t = clock.now
            window.setContentSize(NSSize(width: CGFloat(w), height: 1000))
            pump(0.01)
            let d = clock.now - t
            resizes.append(String(format: "%.0f", Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15))
        }
        log("BENCH markdown dark+restore open: \(String(format: "%.0f", Double(restored.components.seconds) * 1000 + Double(restored.components.attoseconds) / 1e15)) ms; resize steps: \(resizes.joined(separator: ", ")) ms\n")
        await surface.prepareForClose()
        window.contentView = nil
        log("BENCH markdown open real note \((path as NSString).lastPathComponent) (\(text.utf8.count / 1000) KB): \(times.joined(separator: ", ")) ms\n")
    }

    /// Reports the first keystroke apart: it pays once per opened note.
    @Test(.enabled(if: BindBenchmarks.enabled)) func keystrokes() async throws {
        for (label, bytes) in [("20 KB", 20_000), ("200 KB", 200_000), ("1 MB", 1_000_000)] {
            let text = Self.fixture(bytes: bytes)
            let opened = try #require(open(text))
            let tv = opened.textView
            tv.setSelectedRange(NSRange(location: (text as NSString).length / 2, length: 0))
            var samples: [Double] = []
            let clock = ContinuousClock()
            for _ in 0..<200 {
                let d = clock.measure { tv.insertText("a", replacementRange: tv.selectedRange()) }
                samples.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
                pump(0.002)
            }
            let first = samples.removeFirst()
            samples.sort()
            log("BENCH markdown keystroke \(label): first=\(String(format: "%.2f", first)) ms p50=\(String(format: "%.2f", samples[99])) ms p95=\(String(format: "%.2f", samples[188])) ms max=\(String(format: "%.2f", samples[198])) ms\n")
            await opened.surface.prepareForClose()
            opened.window.contentView = nil
        }
    }

    /// 4.5: marks in a 200 KB note (106: 51 around the caret, the rest spread). Open = resolve and paint them once the text is in (attach with the book
    /// loaded). Keystrokes: 50 marks around the caret, typing just before one and inside one, against the same note
    /// with no marks. The difference is what marks add to a keystroke (budget < 1 ms).
    @Test(.enabled(if: BindBenchmarks.enabled)) func keystrokesWithMarks() async throws {
        let text = Self.fixture(bytes: 200_000)
        let ns = text as NSString
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source, name: "Bench")
        var sections: [Int] = []
        for i in 0..<400 where ns.range(of: "Paragraph \(i).1 with").location != NSNotFound { sections.append(i) }
        let middle = sections.count / 2
        func anchor(_ phrase: String) -> MarkRecord {
            let range = ns.range(of: phrase)
            return MarkRecord(sourceID: source, anchor: MarkdownSurface.makeAnchor(sourceID: source, text: text, range: range)!, quote: phrase, intent: .explain)
        }
        // 51 near the middle (on screen around the caret), and every other section's elsewhere.
        for i in sections[(middle - 8)..<(middle + 9)] {
            for p in 0..<3 { try await store.addMark(anchor("Paragraph \(i).\(p) with")) }
        }
        for i in sections.enumerated().filter({ $0.offset % 2 == 0 && abs($0.offset - middle) > 9 }).prefix(150).map(\.element) {
            try await store.addMark(anchor("Paragraph \(i).2 with"))
        }

        func host(_ sourceID: UUID) -> (MarkdownSurface, NSWindow, NSTextView)? {
            let session = DocumentSession(sourceID: sourceID, kind: .markdown)
            session.startEphemeral(text: text)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            let surface = MarkdownSurface(session: session)
            window.contentView = surface.view
            surface.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
            var found: NSTextView?
            spin(until: { found = findTextView(in: surface.view); return found?.string == text })
            return found.map { (surface, window, $0) }
        }

        let book = MarkBook(sourceID: source, store: store)
        while !book.isLoaded { try await Task.sleep(for: .milliseconds(5)) }      // a main-actor task: pumping the run loop can't run it
        let (surface, window, tv) = try #require(host(source))
        let clock = ContinuousClock()
        let attach = clock.measure { surface.attach(book) }
        log("BENCH note 200 KB, \(book.marks.count) marks: resolve, paint and settle on attach: \(String(format: "%.2f", Double(attach.components.attoseconds) / 1e15 + Double(attach.components.seconds) * 1000)) ms\n")
        #expect(book.marks.count > 100 && book.marks.allSatisfy { surface.range(of: $0.id) != nil })
        let markedRange = (tv.string as NSString).range(of: "Paragraph \(sections[middle]).1 with")
        tv.scrollRangeToVisible(markedRange)
        pump(0.05)

        func type(_ tv: NSTextView, at location: () -> Int) -> [Double] {
            var samples: [Double] = []
            for _ in 0..<150 {
                let at = location()
                let d = clock.measure { tv.insertText("a", replacementRange: NSRange(location: at, length: 0)) }
                samples.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
                pump(0.002)
            }
            samples.removeFirst()
            return samples.sorted()
        }
        func line(_ label: String, _ s: [Double]) {
            log("BENCH \(label): p50=\(String(format: "%.2f", s[s.count / 2])) ms p95=\(String(format: "%.2f", s[Int(Double(s.count) * 0.95)])) ms\n")
        }
        let target = book.marks.first { ((tv.string as NSString).substring(with: surface.range(of: $0.id) ?? NSRange()) ) == "Paragraph \(sections[middle]).1 with" }!.id
        line("note keystroke 200 KB, \(book.marks.count) marks (51 on screen), just before a mark", type(tv) { surface.range(of: target)!.location - 1 })
        line("note keystroke 200 KB, \(book.marks.count) marks (51 on screen), inside a mark", type(tv) { surface.range(of: target)!.location + 3 })
        await surface.prepareForClose()
        window.contentView = nil
        book.stop()

        let (plain, plainWindow, plainView) = try #require(host(UUID()))
        let plainAt = (plainView.string as NSString).range(of: "Paragraph \(sections[middle]).1 with").location
        plainView.scrollRangeToVisible(NSRange(location: plainAt, length: 1))
        pump(0.05)
        line("note keystroke 200 KB, no marks (baseline), same place", type(plainView) { plainAt + 3 })
        await plain.prepareForClose()
        plainWindow.contentView = nil
    }
}
