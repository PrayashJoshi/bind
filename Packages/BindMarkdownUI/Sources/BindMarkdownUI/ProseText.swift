import AppKit

/// Lets the app ask about the package's internal text view without seeing it.
public enum ProseText {
    public static func isTranscript(_ responder: NSResponder?) -> Bool { responder is MarkdownTextView }
}
