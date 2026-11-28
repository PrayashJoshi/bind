import SwiftUI

/// Adds an OpenAI-compatible provider, in the column where providers are set up. The backend
/// writes its endpoint and model list to models.json and its keys to the credential store.
struct CustomProviderForm: View {
    let catalog: AIProviderCatalog
    let onSaved: (String) -> Void
    let onCancel: () -> Void

    @State private var name = ""
    @State private var baseUrl = ""
    @State private var apiKey = ""
    @State private var backupKey = ""
    @State private var modelsText = ""
    @State private var isSaving = false
    @State private var errorMessage: String?
    @FocusState private var isNameFocused: Bool

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedBaseUrl: String { baseUrl.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedKey: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedBackupKey: String { backupKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var models: [String] {
        modelsText
            .components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// The backend accepts only http and https; checking here keeps raw validation text off the screen.
    private var isValidBaseUrl: Bool {
        guard let url = URL(string: trimmedBaseUrl),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return false }
        return true
    }

    private var backupKeyProblem: String? {
        guard !trimmedBackupKey.isEmpty else { return nil }
        if trimmedKey.isEmpty { return "A backup needs a main API key." }
        if trimmedKey == trimmedBackupKey { return "This is the same as the main key." }
        return nil
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && isValidBaseUrl && !models.isEmpty && backupKeyProblem == nil && !isSaving
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Add Custom Provider")
                    .font(.system(size: 16, weight: .semibold))
                Text("Any service with an OpenAI-compatible chat endpoint. Use the endpoint and model IDs from its documentation.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            separator

            field("Name") {
                TextField("Name", text: $name, prompt: Text("My Provider"))
                    .focused($isNameFocused)
            }

            field(
                "Server Endpoint URL",
                problem: !trimmedBaseUrl.isEmpty && !isValidBaseUrl
                    ? "Start with https:// (or http:// for a local server)."
                    : nil
            ) {
                TextField("Server Endpoint URL", text: $baseUrl, prompt: Text("https://api.example.com/v1"))
            }

            field("Models") {
                TextField("Models", text: $modelsText, prompt: Text("Model IDs, separated by commas"), axis: .vertical)
                    .lineLimit(1...4)
            }

            field("API Key") {
                SecureField("API Key", text: $apiKey, prompt: Text("Paste API key..."))
            }

            field("Backup Key", problem: backupKeyProblem) {
                SecureField("Backup Key", text: $backupKey, prompt: Text("Paste a second key (optional)"))
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            separator

            HStack(spacing: 8) {
                Text("Keys are stored in Bind's credential file (chmod 0600).")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", action: onCancel)
                    .disabled(isSaving)
                Button("Add Provider") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }
        }
        .textFieldStyle(.roundedBorder)
        .labelsHidden()
        .onSubmit { if canSave { save() } }
        // Not a `.cancelAction` shortcut: that would take Esc from the whole window, Chat included.
        .onExitCommand { if !isSaving { onCancel() } }
        .onAppear { isNameFocused = true }
    }

    private var separator: some View {
        Rectangle()
            .fill(BindStyle.Color.hairline)
            .frame(height: BindStyle.Size.hairline)
    }

    private func field(_ title: String, problem: String? = nil, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .accessibilityHidden(true)
            content()
            if let problem {
                Text(problem)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
            }
        }
    }

    private func save() {
        isSaving = true
        errorMessage = nil
        Task {
            let result = await catalog.addCustomProvider(
                name: trimmedName,
                baseUrl: trimmedBaseUrl,
                models: models,
                apiKey: trimmedKey.isEmpty ? nil : trimmedKey,
                backupApiKey: trimmedBackupKey.isEmpty ? nil : trimmedBackupKey
            )
            isSaving = false
            switch result {
            case .success(let id):
                onSaved(id)
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }
}
