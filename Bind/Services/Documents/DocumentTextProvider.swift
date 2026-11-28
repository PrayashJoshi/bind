import Foundation

/// Read API for agent tools: document text without tabs carrying it. Text comes from open sessions;
/// PDF page text from `ReadableText`. Overrides let tests (and FS-8b selections) inject values.
@MainActor
public final class DocumentTextProvider {
    public static let shared = DocumentTextProvider()

    private let sessions: DocumentSessionStore
    private var textOverrides: [UUID: String] = [:]
    private var pageOverrides: [UUID: [Int: String]] = [:]
    private var selections: [UUID: String] = [:]

    public init(sessions: DocumentSessionStore? = nil) {
        self.sessions = sessions ?? .shared
    }

    public func text(for sourceID: UUID?) -> String? {
        guard let sourceID else { return nil }
        if let text = textOverrides[sourceID] { return text }
        guard let session = sessions.session(for: sourceID), session.state == .ready, session.isTextKind else { return nil }
        return session.text
    }

    public func pageText(sourceID: UUID?, fileURL: URL?, pageIndex: Int) async -> String? {
        if let sourceID, let text = pageOverrides[sourceID]?[pageIndex] { return text }
        guard let fileURL else { return nil }
        return await ReadableText.shared.page(sourceID: sourceID, url: fileURL, index: pageIndex)?.text
    }

    /// Injected page map (tests); real PDFs read their readable text.
    public func pageTexts(for sourceID: UUID?) -> [Int: String]? { sourceID.flatMap { pageOverrides[$0] } }

    public func selectedText(for sourceID: UUID?) -> String? { sourceID.flatMap { selections[$0] } }
    public func setSelection(_ text: String?, for sourceID: UUID) { selections[sourceID] = text }
    public func inject(text: String? = nil, pageTexts: [Int: String]? = nil, for sourceID: UUID) {
        if let text { textOverrides[sourceID] = text }
        if let pageTexts { pageOverrides[sourceID] = pageTexts }
    }
}
