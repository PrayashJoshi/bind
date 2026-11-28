import SwiftUI

/// The Info tab's line on how a PDF's text was obtained, with the Recognize Text button while pages need it.
struct PDFTextStatusRow: View {
    let sourceID: UUID
    let status: PDFTextStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let run = status.run {
                Text("Recognizing text… \(run.done.formatted()) of \(run.total.formatted()) pages")
                ProgressView(value: Double(run.done), total: Double(max(run.total, 1)))
            } else if status.failing > 0 {
                Text("Text: \(status.failing.formatted()) \(status.failing == 1 ? "page needs" : "pages need") recognizing")
                Button("Recognize Text") { PDFTextStates.shared.recognize(sourceID) }.controlSize(.small)
            } else if status.recognized == 0 {
                Text("Text: from the PDF")
            } else if status.recognized * 2 >= status.pages {
                Text("Text: recognized (OCR)")
            } else {
                Text("Text: from the PDF, \(status.recognized.formatted()) \(status.recognized == 1 ? "page" : "pages") recognized")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .padding(.vertical, 2)
    }
}

/// The context-menu item on a PDF row or card that still has failing pages.
struct RecognizeTextMenuItem: View {
    let sourceID: UUID?

    var body: some View {
        if let sourceID, PDFTextStates.shared.needing.contains(sourceID) {
            let running = PDFTextStates.shared.running.contains(sourceID)
            Button {
                PDFTextStates.shared.recognize(sourceID)
            } label: {
                Label(running ? "Recognizing Text…" : "Recognize Text", systemImage: "text.viewfinder")
            }
            .disabled(running)
        }
    }
}

/// The mark on a PDF row or card whose failing pages have all been recognized.
struct RecognizedBadge: View {
    let sourceID: UUID?

    var body: some View {
        if let sourceID, PDFTextStates.shared.recognized.contains(sourceID) {
            Image(systemName: "text.viewfinder")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .help("Text recognized")
                .accessibilityLabel("Text recognized")
        }
    }
}
