import SwiftUI

/// What the agent remembers, as plain text.
///
/// MVP: global items only. A goal's own memory gets its place with the goal.
struct MemorySettingsView: View {
    @State private var text = ""
    @State private var saved = ""
    @State private var failure: String?

    private var hasChanges: Bool { text != saved }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Memory")
                        .font(.system(size: 15, weight: .semibold))
                    Text("The agent reads this in every chat. One item per line, newest first, up to \(MemoryItemRecord.maximumLength) characters each.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Revert") { text = saved; failure = nil }
                    .controlSize(.small)
                    .disabled(!hasChanges)
                Button("Save") { Task { await save() } }
                    .controlSize(.small)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!hasChanges)
            }

            TextEditor(text: $text)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(BindStyle.Color.hover))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(BindStyle.Color.hairline, lineWidth: 1))
                .accessibilityLabel("Memory, one item per line")

            if let failure {
                Text(failure)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await load() }
        .onDisappear { if hasChanges { Task { await save() } } }
    }

    private func load() async {
        let lines = (try? await BindMetadataStore.shared.globalMemoryLines()) ?? []
        saved = lines.joined(separator: "\n")
        text = saved
    }

    private func save() async {
        do {
            try await BindMetadataStore.shared.editGlobalMemory(
                from: saved.components(separatedBy: .newlines),
                to: text.components(separatedBy: .newlines)
            )
            failure = nil
            await load()
        } catch {
            failure = error.localizedDescription
        }
    }
}
