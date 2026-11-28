//
//  SettingsView.swift
//  Bind
//
//  In-app workspace Settings tab rendering inside MainColumn.
//

import AppKit
import SwiftUI

struct SettingsView: View {
    @Bindable var layout: LayoutState

    init(layout: LayoutState) {
        self.layout = layout
    }

    var body: some View {
        ZStack {
            switch layout.selectedSettingsCategory {
            case .general:
                GeneralSettingsPane(layout: layout, catalog: .shared)
            case .aiModels:
                AIModelsSettingsPane(catalog: .shared)
            case .skills:
                SkillsSettingsView(layout: layout)
            case .pet:
                PetSettingsView(layout: layout)
            case .memory:
                MemorySettingsView()
            case .keybindings:
                KeybindingsSettingsView()
            case .storage:
                StorageSettingsPane()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(BindStyle.Color.pane)
    }
}

// MARK: - Category 1: AI Models Pane

private struct AIModelsSettingsPane: View {
    @Bindable var catalog: AIProviderCatalog
    @State private var selectedProviderId: String
    @State private var apiKeyDraft: String = ""
    @State private var backupKeyDraft: String = ""
    @State private var isShowingApiKey: Bool = false
    @State private var localUrlDraft: String = "http://localhost:11434/v1"
    @State private var baseUrlDraft: String = ""
    @State private var isSaving: Bool = false
    @State private var statusMessage: String?
    @State private var statusIsError: Bool = false
    @State private var isAddingCustomProvider: Bool = false
    @State private var providerPendingRemoval: String?

    init(catalog: AIProviderCatalog) {
        self.catalog = catalog
        let initialId = catalog.selectedProviderId
            ?? catalog.configuredProviders.first?.id
            ?? catalog.providers.first?.id
            ?? ""
        _selectedProviderId = State(initialValue: initialId)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Backend Error Banner
            if let error = catalog.backendError {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                        .font(.system(size: 14))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("AI Backend Unavailable")
                            .font(.system(size: 12, weight: .semibold))
                        Text(error)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Spacer()

                    Button("Retry Backend") {
                        Task { await catalog.retryBackend() }
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.yellow.opacity(0.12))

                Rectangle()
                    .fill(BindStyle.Color.hairline)
                    .frame(height: BindStyle.Size.hairline)
            }

            // Default Model Bar across top
            BindToolbar { defaultModelBar }

            // Two-Column Provider Split
            HStack(spacing: 0) {
                // Left provider list (width: 200)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        providerSection(title: "Cloud Providers", providers: catalog.providers.filter { !$0.isLocal })
                        providerSection(title: "Local Providers", providers: catalog.providers.filter { $0.isLocal })

                        addProviderRow
                    }
                    .padding(8)
                }
                .frame(width: 200)
                .background(BindStyle.Color.pane)

                // 1pt hairline divider
                Rectangle()
                    .fill(BindStyle.Color.hairline)
                    .frame(width: BindStyle.Size.hairline)

                // Right provider detail
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if isAddingCustomProvider {
                            CustomProviderForm(
                                catalog: catalog,
                                onSaved: { id in
                                    selectedProviderId = id
                                    isAddingCustomProvider = false
                                },
                                onCancel: { isAddingCustomProvider = false }
                            )
                        } else if let provider = catalog.provider(for: selectedProviderId) {
                            providerDetailContent(provider)
                        } else {
                            ContentUnavailableView(
                                "No Provider Selected",
                                systemImage: "sparkles",
                                description: Text("Select a provider on the left to configure credentials and view models.")
                            )
                            .padding(.top, 40)
                        }
                    }
                    .padding(20)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(BindStyle.Color.pane)
            }
        }
        .confirmationDialog(
            "Remove this provider?",
            isPresented: Binding(
                get: { providerPendingRemoval != nil },
                set: { if !$0 { providerPendingRemoval = nil } }
            ),
            titleVisibility: .visible,
            presenting: providerPendingRemoval
        ) { id in
            Button("Remove Provider", role: .destructive) {
                removeCustomProvider(id)
            }
        } message: { _ in
            Text("Its endpoint, models and stored key are deleted from Bind. Nothing is deleted at the provider.")
        }
        .task {
            if catalog.providers.isEmpty {
                await catalog.refresh()
            }
            if selectedProviderId.isEmpty {
                if let active = catalog.selectedProviderId, !active.isEmpty {
                    selectedProviderId = active
                } else if let first = catalog.configuredProviders.first {
                    selectedProviderId = first.id
                } else if let first = catalog.providers.first {
                    selectedProviderId = first.id
                }
            }
            loadDrafts()
        }
        .onChange(of: selectedProviderId) { _, _ in
            loadDrafts()
        }
    }

    // Default Model Bar
    private var defaultModelBar: some View {
        HStack(spacing: 14) {
            Text("Default Model:")
                .font(.system(size: 12, weight: .medium))

            if catalog.availableModels.isEmpty {
                Text("No configured models — set up an API key below")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            } else {
                ModelMenu(catalog: catalog, selection: catalog.defaultModel) { catalog.setDefaultModel($0) }
            }

            Spacer()

            // Reasoning effort picker when the active model supports reasoning
            let activeProvider = catalog.resolvedProviderId(preferred: catalog.selectedProviderId)
            let activeModel = catalog.resolvedModelId(providerId: activeProvider, preferred: catalog.selectedModelId)
            if catalog.modelInfo(providerId: activeProvider, modelId: activeModel)?.reasoning == true {
                HStack(spacing: 6) {
                    Text("Reasoning Effort:")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)

                    Picker("", selection: $catalog.selectedThinkingLevel) {
                        ForEach(["off", "minimal", "low", "medium", "high"], id: \.self) { level in
                            Text(level.capitalized).tag(level)
                        }
                    }
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 95)
                }
            }
        }
    }

    // Left Provider Section
    private func providerSection(title: String, providers: [BackendProviderSummary]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(BindStyle.Font.sectionHeader)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)

            ForEach(providers, id: \.id) { provider in
                let isSelected = !isAddingCustomProvider && selectedProviderId == provider.id
                let isConfigured = provider.auth.configured && !provider.models.isEmpty

                Button {
                    selectedProviderId = provider.id
                    isAddingCustomProvider = false
                } label: {
                    HStack(spacing: 6) {
                        Text(provider.name)
                            .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)

                        Spacer()

                        if isConfigured {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.green)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                            .fill(isSelected ? BindStyle.Color.rowSelected : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var addProviderRow: some View {
        Button {
            isAddingCustomProvider = true
        } label: {
            Label("Add Custom Provider", systemImage: "plus")
                .font(.system(size: 12.5, weight: isAddingCustomProvider ? .medium : .regular))
                .foregroundStyle(isAddingCustomProvider ? Color.primary : Color.accentColor)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                        .fill(isAddingCustomProvider ? BindStyle.Color.rowSelected : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // Right Provider Detail Content
    @ViewBuilder
    private func providerDetailContent(_ provider: BackendProviderSummary) -> some View {
        // Provider title & active status
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(provider.name)
                    .font(.system(size: 16, weight: .semibold))
                Text(provider.id)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if catalog.selectedProviderId == provider.id {
                Text("Active Provider")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                    .foregroundStyle(Color.accentColor)
            } else if provider.auth.configured && !provider.models.isEmpty {
                Button("Make Active") {
                    catalog.selectedProviderId = provider.id
                    catalog.selectedModelId = provider.defaultModel ?? provider.models.first?.id
                }
                .controlSize(.small)
            }
        }

        Rectangle()
            .fill(BindStyle.Color.hairline)
            .frame(height: BindStyle.Size.hairline)

        if provider.isLocal {
            // Local server configuration (Ollama, LM Studio)
            VStack(alignment: .leading, spacing: 8) {
                Text("Server Endpoint URL")
                    .font(.system(size: 12, weight: .medium))

                HStack(spacing: 8) {
                    TextField("http://localhost:11434", text: $localUrlDraft)
                        .textFieldStyle(.roundedBorder)

                    Button("Connect & Refresh Models") {
                        saveLocalUrl(provider.id)
                    }
                    .disabled(isSaving || localUrlDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                Text("Connects to local inference daemon. Ensure the server has CORS enabled or is listening locally.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        } else {
            if provider.auth.oauthAvailable {
                ProviderSignInView(provider: provider, catalog: catalog)
                    .id(provider.id)
            }

            // Cloud API key configuration
            if provider.auth.kind != "oauth" {
                apiKeySection(provider)
            }

            // Optional Base URL override
            VStack(alignment: .leading, spacing: 6) {
                Text("Custom Base URL (Optional)")
                    .font(.system(size: 12, weight: .medium))

                HStack(spacing: 8) {
                    TextField(provider.baseUrlOverride ?? "Default provider endpoint", text: $baseUrlDraft)
                        .textFieldStyle(.roundedBorder)

                    Button("Save") {
                        saveBaseUrl(provider.id)
                    }
                    .disabled(isSaving)
                }
            }
        }

        // Available Models List
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Available Models (\(provider.models.count))")
                    .font(.system(size: 12, weight: .medium))

                Spacer()

                Button {
                    Task {
                        _ = await catalog.refreshModels(providerId: provider.id)
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                }
                .buttonStyle(.plain)
                .help("Refresh models from provider")
            }

            if provider.models.isEmpty {
                Text("No models registered yet. Enter an API key or refresh the server.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                LazyVStack(spacing: 4) {
                    ForEach(provider.models, id: \.id) { model in
                        let isSelected = catalog.selectedModelId == model.id && catalog.selectedProviderId == provider.id
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(model.name)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))

                                    if model.id == provider.defaultModel {
                                        Text("Default")
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(
                                                RoundedRectangle(cornerRadius: BindStyle.Radius.control / 2)
                                                    .fill(BindStyle.Color.hover)
                                            )
                                    }
                                }

                                Text(model.id)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            // Context window badge
                            if model.contextWindow > 0 {
                                Text(formatContextWindow(model.contextWindow))
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        RoundedRectangle(cornerRadius: BindStyle.Radius.control / 2)
                                            .fill(BindStyle.Color.hover)
                                    )
                            }

                            // Vision badge
                            if model.vision {
                                Text("Vision")
                                    .font(.system(size: 9.5, weight: .medium))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(BindStyle.Color.rowSelected))
                                    .foregroundStyle(.secondary)
                            }

                            // Reasoning badge
                            if model.reasoning {
                                Text("Reasoning")
                                    .font(.system(size: 9.5, weight: .medium))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                                    .foregroundStyle(Color.accentColor)
                            }

                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 24)
                            } else {
                                Button("Select") {
                                    catalog.selectedProviderId = provider.id
                                    catalog.selectedModelId = model.id
                                }
                                .controlSize(.small)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                                .fill(isSelected ? BindStyle.Color.rowSelected : Color.clear)
                        )
                    }
                }
            }
        }

        // Status Feedback
        if let statusMessage {
            Text(statusMessage)
                .font(.system(size: 11.5))
                .foregroundStyle(statusIsError ? .red : .green)
                .padding(.top, 2)
        }

        Rectangle()
            .fill(BindStyle.Color.hairline)
            .frame(height: BindStyle.Size.hairline)

        // Footer Button
        HStack {
            Button("Edit models.json") {
                Task {
                    if let result = await catalog.modelsFile(create: true) {
                        NSWorkspace.shared.open(URL(fileURLWithPath: result.path))
                    }
                }
            }
            .controlSize(.small)

            Spacer()

            if provider.custom {
                Button("Remove Provider", role: .destructive) {
                    providerPendingRemoval = provider.id
                }
                .controlSize(.small)
            }
        }
    }

    private func removeCustomProvider(_ providerId: String) {
        isSaving = true
        statusMessage = nil
        Task {
            let error = await catalog.deleteCustomProvider(id: providerId)
            isSaving = false
            if let error {
                statusMessage = "Error: \(error)"
                statusIsError = true
            } else {
                selectedProviderId = catalog.configuredProviders.first?.id
                    ?? catalog.providers.first?.id
                    ?? ""
            }
        }
    }

    private func apiKeySection(_ provider: BackendProviderSummary) -> some View {
        let hasMainKey = provider.auth.hasStoredKey == true
        let hasBackup = provider.auth.hasBackupKey == true
        return VStack(alignment: .leading, spacing: 8) {
            Text("API Key")
                .font(.system(size: 12, weight: .medium))

            keyRow(
                draft: $apiKeyDraft,
                prompt: hasMainKey ? "Key saved. Paste to replace it" : "Paste API key...",
                removeTitle: provider.auth.configured && provider.auth.signedIn != true ? "Remove Key" : nil,
                removeHelp: hasBackup ? "Removes this key and the backup" : "Removes this key",
                save: { saveApiKey(provider.id, slot: .primary) },
                remove: { deleteApiKey(provider.id, slot: .primary) }
            )

            Text("Backup Key")
                .font(.system(size: 12, weight: .medium))
                .padding(.top, 4)

            keyRow(
                draft: $backupKeyDraft,
                prompt: hasBackup ? "Backup saved. Paste to replace it" : "Paste a second key (optional)",
                removeTitle: hasBackup ? "Remove Backup" : nil,
                removeHelp: "Removes only the backup",
                save: { saveApiKey(provider.id, slot: .backup) },
                remove: { deleteApiKey(provider.id, slot: .backup) }
            )
            .disabled(!hasMainKey)

            Text(
                (hasMainKey
                    ? "If the main key is rate limited or rejected, Bind sends the request again with the backup."
                    : "Save the main key first to add a backup.")
                    + " Stored in Bind's credential file (chmod 0600)."
            )
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
        }
    }

    private func keyRow(
        draft: Binding<String>,
        prompt: String,
        removeTitle: String?,
        removeHelp: String,
        save: @escaping () -> Void,
        remove: @escaping () -> Void
    ) -> some View {
        let isEmpty = draft.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty
        return HStack(spacing: 8) {
            Group {
                if isShowingApiKey {
                    TextField(prompt, text: draft)
                } else {
                    SecureField(prompt, text: draft)
                }
            }
            .textFieldStyle(.roundedBorder)
            .onSubmit { if !isEmpty && !isSaving { save() } }

            Button {
                isShowingApiKey.toggle()
            } label: {
                Image(systemName: isShowingApiKey ? "eye.slash" : "eye")
                    .font(.system(size: 11))
            }
            .buttonStyle(.bordered)
            .help(isShowingApiKey ? "Hide what you type" : "Show what you type")

            Button("Save", action: save)
                .disabled(isEmpty || isSaving)

            if let removeTitle {
                Button(removeTitle, action: remove)
                    .disabled(isSaving)
                    .help(removeHelp)
            }
        }
    }

    private func formatContextWindow(_ tokens: Int) -> String {
        if tokens >= 1_000_000 {
            return "\(tokens / 1_000_000)M ctx"
        } else if tokens >= 1_000 {
            return "\(tokens / 1_000)K ctx"
        }
        return "\(tokens) ctx"
    }

    private func loadDrafts() {
        statusMessage = nil
        if let provider = catalog.provider(for: selectedProviderId) {
            baseUrlDraft = provider.baseUrlOverride ?? ""
            if let localUrl = provider.localUrl, !localUrl.isEmpty {
                localUrlDraft = localUrl
            } else if provider.id == "ollama" {
                localUrlDraft = "http://localhost:11434/v1"
            }
        }
        apiKeyDraft = ""
        backupKeyDraft = ""
        isShowingApiKey = false
    }

    private func saveApiKey(_ providerId: String, slot: APIKeySlot) {
        let key = (slot == .primary ? apiKeyDraft : backupKeyDraft)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        isSaving = true
        statusMessage = nil
        Task {
            let error = await catalog.setAPIKey(key, providerId: providerId, slot: slot)
            isSaving = false
            if let error {
                statusMessage = "Error: \(error)"
                statusIsError = true
            } else {
                statusMessage = slot == .primary ? "API key saved." : "Backup key saved."
                statusIsError = false
                if slot == .primary { apiKeyDraft = "" } else { backupKeyDraft = "" }
                if catalog.selectedProviderId == nil {
                    catalog.selectedProviderId = providerId
                }
                if catalog.selectedModelId == nil {
                    catalog.selectedModelId = catalog.provider(for: providerId)?.defaultModel ?? catalog.provider(for: providerId)?.models.first?.id
                }
            }
        }
    }

    private func deleteApiKey(_ providerId: String, slot: APIKeySlot) {
        isSaving = true
        statusMessage = nil
        Task {
            let error = await catalog.deleteCredential(providerId: providerId, slot: slot)
            isSaving = false
            if let error {
                statusMessage = "Error: \(error)"
                statusIsError = true
            } else {
                statusMessage = slot == .primary ? "Key removed." : "Backup key removed."
                statusIsError = false
            }
        }
    }

    private func saveBaseUrl(_ providerId: String) {
        let url = baseUrlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isSaving = true
        Task {
            let error = await catalog.setBaseUrl(url.isEmpty ? nil : url, providerId: providerId)
            isSaving = false
            if let error {
                statusMessage = "Error: \(error)"
                statusIsError = true
            } else {
                statusMessage = "Endpoint updated."
                statusIsError = false
            }
        }
    }

    private func saveLocalUrl(_ providerId: String) {
        var url = localUrlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        if providerId == "ollama" && !url.hasSuffix("/v1") {
            url = url.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1"
            localUrlDraft = url
        }
        isSaving = true
        statusMessage = nil
        Task {
            let error = await catalog.setLocalUrl(url, providerId: providerId)
            isSaving = false
            if let error {
                statusMessage = "Connection failed: \(error)"
                statusIsError = true
            } else {
                statusMessage = "Connected! Discovered models."
                statusIsError = false
                catalog.selectedProviderId = providerId
                if let first = catalog.provider(for: providerId)?.models.first {
                    catalog.selectedModelId = first.id
                }
            }
        }
    }
}

// MARK: - Category 3: General Pane

private struct GeneralSettingsPane: View {
    @Bindable var layout: LayoutState
    @Bindable var catalog: AIProviderCatalog
    @AppStorage("bind.appearance") private var appearanceSelection: String = "system"
    @AppStorage("bind.defaultSidebarVisible") private var defaultSidebarVisible: Bool = true
    @AppStorage(PDFDarkPages.key) private var darkensPDFPages: Bool = true
    @AppStorage(IndexingService.brokenTextKey) private var recognizesBrokenText: Bool = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                // Appearance Section
                VStack(alignment: .leading, spacing: 10) {
                    Text("Appearance")
                        .font(.system(size: 14, weight: .semibold))

                    Picker("Theme", selection: $appearanceSelection) {
                        Text("System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                    .onChange(of: appearanceSelection) { _, newValue in
                        applyAppearance(newValue)
                    }

                    Text("Overrides the macOS system appearance for the Bind workspace.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    Toggle("Darken PDF pages in Dark Mode", isOn: $darkensPDFPages)
                        .font(.system(size: 12.5))
                        .padding(.top, 4)

                    Text("Recolors pages on screen and keeps hues. Photos are recolored too. The file is never changed.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Rectangle()
                    .fill(BindStyle.Color.hairline)
                    .frame(height: BindStyle.Size.hairline)

                modelsSection

                Rectangle()
                    .fill(BindStyle.Color.hairline)
                    .frame(height: BindStyle.Size.hairline)

                // Workspace Defaults Section
                VStack(alignment: .leading, spacing: 12) {
                    Text("Workspace Defaults")
                        .font(.system(size: 14, weight: .semibold))

                    Toggle("Show sidebar by default on new tabs", isOn: $defaultSidebarVisible)
                        .font(.system(size: 12.5))

                    Text("Configures the initial pane layout when opening new document tabs.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Rectangle()
                    .fill(BindStyle.Color.hairline)
                    .frame(height: BindStyle.Size.hairline)

                VStack(alignment: .leading, spacing: 12) {
                    Text("PDF Text")
                        .font(.system(size: 14, weight: .semibold))

                    Toggle("Recognize broken text in the background", isOn: $recognizesBrokenText)
                        .font(.system(size: 12.5))
                        .onChange(of: recognizesBrokenText) { _, _ in
                            Task { await IndexingService.shared.brokenTextSettingChanged() }
                        }

                    Text("Scanned pages are always recognized. This also repairs books whose text comes out garbled, using Vision on this Mac; large books can take several minutes.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            if catalog.providers.isEmpty {
                await catalog.refresh()
            }
        }
    }

    private var modelsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Models")
                .font(.system(size: 14, weight: .semibold))

            if catalog.availableModels.isEmpty {
                HStack(spacing: 8) {
                    Text("No models are set up yet.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    Button("Open AI Models") { layout.selectedSettingsCategory = .aiModels }
                        .controlSize(.small)
                }
            } else {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        Text("Default model")
                            .font(.system(size: 12.5))
                        ModelMenu(catalog: catalog, selection: catalog.defaultModel) { catalog.setDefaultModel($0) }
                            .accessibilityLabel("Default model")
                    }
                    GridRow {
                        Toggle("Fallback model", isOn: $catalog.isFallbackEnabled)
                            .font(.system(size: 12.5))
                        ModelMenu(catalog: catalog, selection: catalog.fallbackModel) { catalog.fallbackModel = $0 }
                            .disabled(!catalog.isFallbackEnabled)
                            .accessibilityLabel("Fallback model")
                    }
                }

                Text(fallbackExplanation)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var fallbackExplanation: String {
        let purpose = "When the default model fails, even after a retry, the fallback answers the same message and the reply says so."
        guard catalog.isFallbackEnabled else { return purpose }
        guard let fallback = catalog.fallbackModel else { return "Choose the model to fall back to. \(purpose)" }
        if !catalog.isUsable(fallback) {
            return "The fallback isn't available now. Check its provider in AI Models."
        }
        if fallback == catalog.defaultModel {
            return "The fallback is the default model. Choose a different one."
        }
        return purpose
    }

    private func applyAppearance(_ mode: String) {
        switch mode {
        case "light":
            NSApp.appearance = NSAppearance(named: .aqua)
        case "dark":
            NSApp.appearance = NSAppearance(named: .darkAqua)
        default:
            NSApp.appearance = nil
        }
    }
}

// MARK: - Category 4: Storage Pane

private struct StorageSettingsPane: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Storage & Sandboxing")
                        .font(.system(size: 15, weight: .semibold))
                    Text("All local LLM state, conversations, credentials, and custom models are isolated here. No data is shared with or read from ~/.pi/.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Rectangle()
                    .fill(BindStyle.Color.hairline)
                    .frame(height: BindStyle.Size.hairline)

                storageRow(
                    title: "Application Support Base",
                    subtitle: "Root directory for Bind-Dev configuration, agent data, and conversation history.",
                    url: BindStoragePaths.baseDirectory
                )

                storageRow(
                    title: "Agent Directory",
                    subtitle: "Holds provider configurations, models.json, and user-installed skills.",
                    url: BindStoragePaths.agentDirectory
                )

                storageRow(
                    title: "Chats & Sessions",
                    subtitle: "Holds conversation JSONL transcripts, citations, and index.json.",
                    url: BindStoragePaths.chatsDirectory
                )

                storageRow(
                    title: "Credentials Storage",
                    subtitle: "Secure chmod 0600 provider API keys and OAuth tokens.",
                    url: BindStoragePaths.credentialsFile
                )
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func storageRow(title: String, subtitle: String, url: URL) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.system(size: 13, weight: .medium))

                Spacer()

                Button("Open in Finder") {
                    if FileManager.default.fileExists(atPath: url.path) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } else {
                        // Open parent directory if target file hasn't been created yet
                        let parent = url.deletingLastPathComponent()
                        NSWorkspace.shared.activateFileViewerSelecting([parent])
                    }
                }
                .controlSize(.small)
            }

            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            Text(url.path)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                        .fill(BindStyle.Color.hover)
                )
        }
        .padding(.vertical, 4)
    }
}
