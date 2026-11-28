import Foundation
import PDFKit
import Testing
@testable import Bind
import BindMarkdownUI

@MainActor
@Suite(.serialized)
struct ChatToolsAndCitationsTests {

    /// Opens a tab whose text is injected through `DocumentTextProvider` (tabs carry no document text).
    @discardableResult
    private func openFixture(
        _ layout: LayoutState,
        title: String,
        kind: DocumentKind,
        fileURL: URL? = nil,
        text: String? = nil,
        pageTexts: [Int: String]? = nil,
        totalPages: Int = 1
    ) -> TabModel {
        let sid = UUID()
        DocumentTextProvider.shared.inject(text: text, pageTexts: pageTexts, for: sid)
        return layout.openDocumentTab(
            title: title, kind: kind, fileURL: fileURL, sourceID: sid,
            totalPages: max(totalPages, (pageTexts?.keys.max()).map { $0 + 1 } ?? 1))
    }

    // MARK: - CitationSourceRegistry Splitting, Folding, & Fingerprinting

    @Test func citationSourceRegistryPassageSplittingAndDeduplication() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindCitationSplitTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sessionId = UUID()
        let registry = CitationSourceRegistry(sessionId: sessionId, directory: tempDir)

        let rawText = """
        # Section 3.2: Attention

        An attention function can be described as mapping a query and a set of key-value pairs to an output, where the query, keys, values, and output are all vectors.

        Short line one.

        The output is computed as a weighted sum of the values, where the weight assigned to each value is computed by a compatibility function of the query with the corresponding key.
        """

        let numbered = registry.numbered(
            rawText,
            itemId: "tab-attention",
            title: "Attention Is All You Need",
            page: 3
        )

        // Markdown heading should be preserved unnumbered
        #expect(numbered.contains("# Section 3.2: Attention"))
        #expect(!numbered.contains("[1] # Section"))

        // First paragraph should be numbered [1] and have Short line one folded into it (< 80 chars)
        #expect(numbered.contains("[1] An attention function can be described"))
        #expect(numbered.contains("[2] The output is computed as a weighted sum"))

        // Verify resolved sources carry heading, page, and title
        let s1 = registry.source(for: 1)
        #expect(s1?.itemId == "tab-attention")
        #expect(s1?.title == "Attention Is All You Need")
        #expect(s1?.page == 3)
        #expect(s1?.heading == "Section 3.2: Attention")
        #expect(s1?.text?.contains("Short line one.") == true)

        // Re-numbering identical text on the same page should reuse IDs 1 and 2 via fingerprint deduplication
        let renumbered = registry.numbered(
            rawText,
            itemId: "tab-attention",
            title: "Attention Is All You Need",
            page: 3
        )
        #expect(renumbered == numbered)
        #expect(registry.count == 2)

        // Long paragraph (> 800 chars) should split at sentence boundaries
        let longSentence = "Transformers replace recurrence with multi-head self-attention across all sequence positions. "
        let longParagraph = String(repeating: longSentence, count: 12) // ~1128 chars
        let splitChunks = CitationSourceRegistry.splitIntoPassages(longParagraph)
        #expect(splitChunks.count >= 2)
        #expect(splitChunks.allSatisfy { $0.count <= 800 })
    }

    // MARK: - LLMContextProvider & <workspace-state> XML

    @Test func workspaceSnapshotAndStateXMLGeneration() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindWorkspaceXMLTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let layout = LayoutState()
        layout.showSidebar = true
        layout.rightPanelMode = .chat

        // Configure open PDF tab
        let pdfTab = openFixture(layout,
            title: "Attention Is All You Need.pdf",
            kind: .pdf,
            fileURL: URL(fileURLWithPath: "/tmp/attention.pdf"),
            pageTexts: [
                0: "Abstract: The dominant sequence transduction models are based on complex recurrent or convolutional neural networks.",
                1: "Introduction: Recurrent models typically factor computation along the symbol positions of the input and output sequences.",
                3: "Scaled Dot-Product Attention: We compute the dot products of the query with all keys, divide each by sqrt(d_k), and apply a softmax function to obtain the weights on the values."
            ],
            totalPages: 15
        )
        layout.jumpToPage(4, tabQuery: pdfTab.id.uuidString)
        DocumentTextProvider.shared.setSelection("divide each by sqrt(d_k)", for: try #require(pdfTab.sourceID))

        let snapshot = await LLMContextProvider.buildSnapshot(from: layout, documentCharBudget: 12_000)
        #expect(snapshot.layout.sidebarOpen == true)
        #expect(snapshot.openTabs.count == layout.tabs.count)
        #expect(snapshot.activeDocument?.title == "Attention Is All You Need.pdf")
        #expect(snapshot.activeDocument?.currentPage == 4)
        #expect(snapshot.activeDocument?.totalPages == 15)
        #expect(snapshot.activeDocument?.selectedText == "divide each by sqrt(d_k)")

        let registry = CitationSourceRegistry(sessionId: UUID(), directory: tempDir)
        let xml = LLMContextProvider.renderWorkspaceStateXML(
            snapshot: snapshot,
            sources: registry,
            documentCharBudget: 12_000
        )

        #expect(xml.contains("<workspace-state>"))
        #expect(xml.contains("<layout sidebar-open=\"true\""))
        #expect(!xml.contains("toolbar-visible"))
        #expect(xml.contains("<open-tabs>"))
        #expect(xml.contains("title=\"Attention Is All You Need.pdf\""))
        #expect(xml.contains("page=\"4\" total-pages=\"15\" active=\"true\""))
        #expect(xml.contains("<selected-text page=\"4\">divide each by sqrt(d_k)</selected-text>"))
        #expect(xml.contains("<current-page-content page=\"4\">"))
        #expect(xml.contains("[1] Scaled Dot-Product Attention:"))

        // Verify passage [1] is registered in CitationSourceRegistry at 0-based page 3 (1-based page 4)
        let source1 = registry.source(for: 1)
        #expect(source1?.itemId == pdfTab.id.uuidString)
        #expect(source1?.page == 3)
        #expect(registry.documentTitle(for: pdfTab.id.uuidString) == "Attention Is All You Need.pdf")
    }

    // MARK: - ReadDocumentTool & SearchDocumentTool

    @Test func readAndSearchDocumentTools() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindDocToolsTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let layout = LayoutState()
        let paperTab = openFixture(layout,
            title: "TransformerPaper.pdf",
            kind: .pdf,
            pageTexts: [
                0: "Page 1: The Transformer is the first transduction model relying entirely on self-attention to compute representations.",
                1: "Page 2: Encoder and Decoder Stacks. The encoder is composed of a stack of N = 6 identical layers.",
                2: "Page 3: Multi-Head Attention allows the model to jointly attend to information from different representation subspaces."
            ],
            totalPages: 3
        )
        let notesTab = openFixture(layout,
            title: "StudyNotes.md",
            kind: .markdown,
            text: """
            # Architecture Notes

            Multi-Head Attention runs h = 8 parallel attention layers, or heads, with d_k = d_v = d_model / h = 64.
            """
        )
        // Select paperTab as active
        layout.selectTab(id: paperTab.id)

        let snapshot = await LLMContextProvider.buildSnapshot(from: layout)
        let registry = CitationSourceRegistry(sessionId: UUID(), directory: tempDir)
        let ctx = ToolExecutionContext(workingDirectory: tempDir)

        // 1. ReadDocumentTool on active PDF pages "1,3"
        let readTool = ReadDocumentTool(snapshot: snapshot, sources: registry)
        let readOut = try await readTool.execute(input: ["pages": "1,3"], context: ctx)
        #expect(!readOut.isError)
        #expect(readOut.content.contains("--- Page 1 ---"))
        #expect(readOut.content.contains("--- Page 3 ---"))
        #expect(!readOut.content.contains("--- Page 2 ---"))
        #expect(readOut.content.contains("[1]"))
        #expect(readOut.content.contains("[2]"))

        // Read secondary tab by title
        let readNotesOut = try await readTool.execute(input: ["tab_id": "StudyNotes.md"], context: ctx)
        #expect(!readNotesOut.isError)
        #expect(readNotesOut.content.contains("# Architecture Notes"))
        #expect(readNotesOut.content.contains("[3] Multi-Head Attention runs h = 8"))
        #expect(registry.source(for: 3)?.itemId == notesTab.id.uuidString)
        #expect(registry.source(for: 3)?.heading == "Architecture Notes")

        // 2. SearchDocumentTool across all open tabs
        let searchTool = SearchDocumentTool(snapshot: snapshot, sources: registry)
        let searchOut = try await searchTool.execute(
            input: ["query": "Multi-Head Attention", "scope": "all_tabs"],
            context: ctx
        )
        #expect(!searchOut.isError)
        #expect(searchOut.content.contains("=== TransformerPaper.pdf ==="))
        #expect(searchOut.content.contains("=== StudyNotes.md ==="))
        #expect(searchOut.content.contains("Page 3:"))
        #expect(searchOut.content.contains("Line 3:"))
    }

    // MARK: - NavigateWorkspaceTool & PresentArtifactTool

    @Test func navigateWorkspaceAndPresentArtifactTools() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindWorkspaceToolsTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let layout = LayoutState()
        let pdfURL = tempDir.appendingPathComponent("ResNet.pdf")
        let pdf = PDFDocument()
        for page in 0..<5 { pdf.insert(PDFPage(), at: page) }
        #expect(pdf.write(to: pdfURL))
        let pdfTab = openFixture(layout,
            title: "ResNet.pdf",
            kind: .pdf,
            fileURL: pdfURL,
            pageTexts: [0: "P1", 1: "P2", 2: "P3", 3: "P4", 4: "P5"],
            totalPages: 5
        )
        let ctx = ToolExecutionContext(workingDirectory: tempDir)
        let navTool = NavigateWorkspaceTool(layoutState: layout)

        // 1. jump_to_page
        let jumpOut = try await navTool.execute(
            input: ["action": "jump_to_page", "page": .int(4)],
            context: ctx
        )
        #expect(!jumpOut.isError)
        #expect(layout.activeTab?.id == pdfTab.id)
        #expect(layout.activeTab?.currentPage == 4)

        // 2. open_tab can't make a tab out of thin air
        let tabCount = layout.tabs.count
        let openOut = try await navTool.execute(
            input: ["action": "open_tab", "name": "No such document anywhere", "path": "/etc/hosts"],
            context: ctx
        )
        #expect(openOut.isError)
        #expect(layout.tabs.count == tabCount)

        // 3. select_tab back to ResNet.pdf
        let selectOut = try await navTool.execute(
            input: ["action": "select_tab", "title": "ResNet.pdf"],
            context: ctx
        )
        #expect(!selectOut.isError)
        #expect(layout.activeTab?.id == pdfTab.id)

        // 4. toggle_sidebar
        let initialSidebar = layout.showSidebar
        _ = try await navTool.execute(input: ["action": "toggle_sidebar"], context: ctx)
        #expect(layout.showSidebar == !initialSidebar)

        // 5. PresentArtifactTool
        let artifactTool = PresentArtifactTool(layoutState: layout)
        let artifactOut = try await artifactTool.execute(
            input: [
                "kind": "quiz",
                "title": "Residual Networks Quiz",
                "destination": "tab",
                "content": "1. Why do deeper networks degrade without residual connections?"
            ],
            context: ctx
        )
        #expect(!artifactOut.isError)
        #expect(layout.presentedArtifacts.count == 1)
        #expect(layout.presentedArtifacts.first?.kind == .quiz)
        #expect(layout.activeTab?.title == "Residual Networks Quiz")
        #expect(layout.activeTab?.documentKind == .artifact)
    }

    // MARK: - ChatCitedSources & Clickable Citation Navigation

    @Test func chatCitedSourcesAndNavigationResolution() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindCitationNavTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let layout = LayoutState()
        let pdfTab = openFixture(layout,
            title: "Attention.pdf",
            kind: .pdf,
            pageTexts: [
                0: "Page 1 intro",
                3: "Scaled Dot-Product Attention divides by sqrt(d_k) to prevent large dot products."
            ],
            totalPages: 10
        )
        let secondTab = openFixture(layout,
            title: "OtherTab.md",
            kind: .markdown,
            text: "Some other note"
        )
        #expect(layout.selectedTabID == secondTab.id)

        let vm = ChatViewModel(chatsDirectory: tempDir, layoutState: layout)

        // Register passage #14 on 0-based page 3 (1-based page 4) of pdfTab
        for i in 1..<14 {
            _ = vm.citationSources.register(CitationSourceRegistry.Source(
                itemId: "filler",
                page: 0,
                text: "Filler passage \(i)"
            ))
        }
        let id14 = vm.citationSources.register(CitationSourceRegistry.Source(
            itemId: pdfTab.id.uuidString,
            title: "Attention.pdf",
            page: 3,
            heading: "3.2.1 Scaled Dot-Product Attention",
            text: "Scaled Dot-Product Attention divides by sqrt(d_k) to prevent large dot products."
        ))
        #expect(id14 == 14)

        // Parse assistant markdown containing [p. 4](bind:14)
        let markdown = "The scaling factor `1/sqrt(d_k)` counteracts large dot products [p. 4](bind:14)."
        let cited = ChatCitedSources(
            markdown: markdown,
            resolve: { vm.resolveCitation($0) },
            title: { vm.sourceTitle(for: $0) }
        )

        #expect(cited.passageCount == 1)
        #expect(cited.documents.count == 1)
        #expect(cited.documents.first?.title == "Attention.pdf")
        #expect(cited.documents.first?.passages.first?.id == 14)
        #expect(cited.documents.first?.passages.first?.anchor.page == 3)

        // Clicking the citation should switch LayoutState to pdfTab, jump to 1-based page 4, and set highlightedAnchor
        if let (itemId, anchor) = vm.resolveCitation(URL(string: "bind:14")!) {
            vm.openCitation(itemId: itemId, anchor: anchor)
        } else {
            Issue.record("Failed to resolve bind:14")
        }

        #expect(layout.selectedTabID == pdfTab.id)
        #expect(layout.activeTab?.currentPage == 4)
        #expect(layout.activeTab?.highlightedAnchor?.page == 3)
        #expect(layout.activeTab?.highlightedAnchor?.text?.contains("sqrt(d_k)") == true)
    }

    // MARK: - HTMLTextExtractor, PageRangeParser, SnippetExtractor, & SystemPrompt Assembly

    @Test func htmlExtractorPageRangeParserAndSystemPromptComposition() async throws {
        // 1. PageRangeParser edge cases
        #expect(PageRangeParser.parse("1-3, 5, 7-8", maxPage: 10) == [0, 1, 2, 4, 6, 7])
        #expect(PageRangeParser.parse("2-2, 2", maxPage: 5) == [1]) // deduplicates
        #expect(PageRangeParser.parse("8-12", maxPage: 10) == [7, 8, 9]) // clamps to maxPage
        #expect(PageRangeParser.parse("invalid, 0, -2, 5-3", maxPage: 10).isEmpty)

        // 2. HTMLTextExtractor strips script/style and preserves block structure
        let html = """
        <html>
        <head><style>body { color: red; }</style><script>alert(1);</script></head>
        <body>
            <h1>Transformer Architecture</h1>
            <p>The encoder maps an input sequence of symbol representations to continuous representations.</p>
        </body>
        </html>
        """
        let extracted = HTMLTextExtractor.extractText(from: Data(html.utf8))
        #expect(extracted.contains("Transformer Architecture"))
        #expect(extracted.contains("The encoder maps an input sequence"))
        #expect(!extracted.contains("alert(1)"))
        #expect(!extracted.contains("color: red"))

        // 3. SnippetExtractor extracts bounded contextual windows
        let bodyText = String(repeating: "context before ", count: 15)
            + "Scaled Dot-Product Attention"
            + String(repeating: " context after", count: 15)
        let snippets = SnippetExtractor.extractSnippets(from: bodyText, query: "dot-product", maxSnippets: 1, windowRadius: 30)
        #expect(snippets.count == 1)
        #expect(snippets[0].contains("Scaled Dot-Product Attention"))
        #expect(snippets[0].hasPrefix("..."))
        #expect(snippets[0].hasSuffix("..."))

        // 4. Full system prompt composition with bind-backend prompts/compose + <workspace-state> + <workspace-tools>
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindPromptComposeTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let running = await NodeBackend.shared.ensureRunning()
        #expect(running == true)
        let composed = try await NodeBackend.shared.call(
            RPCMethod.promptsCompose,
            params: PromptsComposeParams(mixins: ["citations", "math-formatting"], hasReadTool: true),
            as: PromptsComposeResult.self
        )

        let layout = LayoutState()
        _ = openFixture(layout,
            title: "DeepLearning.pdf",
            kind: .pdf,
            pageTexts: [0: "Chapter 1: Deep feedforward networks, also often called feedforward neural networks, or multilayer perceptrons (MLPs), are the quintessential deep learning models."],
            totalPages: 4
        )
        let snapshot = await LLMContextProvider.buildSnapshot(from: layout)
        let registry = CitationSourceRegistry(sessionId: UUID(), directory: tempDir)
        let fullPrompt = LLMContextProvider.buildSystemPrompt(
            basePrompt: composed.prompt,
            snapshot: snapshot,
            sources: registry
        )

        #expect(fullPrompt.contains("bind:"))
        #expect(fullPrompt.contains("<workspace-state>"))
        #expect(fullPrompt.contains("title=\"DeepLearning.pdf\""))
        #expect(fullPrompt.contains("[1] Chapter 1: Deep feedforward networks"))
        #expect(fullPrompt.contains("<workspace-tools>"))
        #expect(fullPrompt.contains("`read`"))
        #expect(fullPrompt.contains("search_document"))
        #expect(fullPrompt.contains("navigate_workspace"))
        #expect(fullPrompt.contains("present_artifact"))
    }

    // MARK: - In-App Settings Tab & Category Deduplication

    @Test func openSettingsTabCreatesAndDeduplicatesTab() async {
        let layout = LayoutState()
        let initialTabCount = layout.tabs.count

        // 1. First call creates a new tab with kind .settings, sidebar open at start, General first
        let tab1 = layout.openSettingsTab()
        #expect(layout.tabs.count == initialTabCount + 1)
        #expect(tab1.documentKind == .settings)
        #expect(tab1.title == "Settings")
        #expect(tab1.icon == "gearshape")
        #expect(tab1.showSidebar == true)
        #expect(layout.selectedTabID == tab1.id)
        #expect(layout.selectedSettingsCategory == .general)
        #expect(SettingsCategory.allCases == [.general, .aiModels, .skills, .pet, .memory, .keybindings, .storage])

        // Optionally can be closed
        layout.toggleSidebar()
        #expect(layout.showSidebar == false)

        // Opening settings again respects user choice and keeps sidebar closed
        let tab1Reopened = layout.openSettingsTab()
        #expect(tab1Reopened.id == tab1.id)
        #expect(layout.showSidebar == false)

        // 2. Second call with category: .storage reuses existing tab and updates category
        let tab2 = layout.openSettingsTab(category: .storage)
        #expect(layout.tabs.count == initialTabCount + 1)
        #expect(tab2.id == tab1.id)
        #expect(tab2.documentKind == .settings)
        #expect(layout.selectedTabID == tab1.id)
        #expect(layout.selectedSettingsCategory == .storage)

        // 3. Document tools and context snapshots exclude .settings tabs from active readable document
        let snapshot = await LLMContextProvider.buildSnapshot(from: layout)
        let openSettingsTabSnap = snapshot.openTabs.first { $0.id == tab1.id.uuidString }
        #expect(openSettingsTabSnap?.kind == .settings)
        #expect(snapshot.activeDocument == nil)
    }
}
