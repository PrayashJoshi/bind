import AppKit
import SwiftUI

/// One run of a provider's browser sign-in. The sidecar drives it and says what to show.
@MainActor
@Observable
private final class ProviderSignIn {
    struct Prompt {
        let id: String
        let params: OAuthPromptParams
    }

    private(set) var isRunning = false
    private(set) var authURL: URL?
    private(set) var deviceCode: (code: String, uri: String)?
    private(set) var prompt: Prompt?
    private(set) var progress: String?
    private(set) var error: String?
    var pastedAnswer = ""
    private var task: Task<Void, Never>?

    func start(providerId: String, onSuccess: @escaping @MainActor () async -> Void) {
        cancel()
        isRunning = true
        task = Task {
            do {
                let events = await NodeBackend.shared.stream(RPCMethod.oauthLogin, params: OAuthLoginParams(providerId: providerId))
                for try await event in events { handle(event) }
                // A cancelled stream ends quietly, the same as a finished one.
                guard !Task.isCancelled else { return }
                reset()
                await onSuccess()
            } catch is CancellationError {
                reset()
            } catch {
                guard !Task.isCancelled else { return }
                reset()
                self.error = error.localizedDescription
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        reset()
    }

    func answer(_ value: String) {
        guard let prompt, !value.isEmpty else { return }
        self.prompt = nil
        pastedAnswer = ""
        Task { await NodeBackend.shared.respond(to: prompt.id, with: OAuthPromptResult(value: value)) }
    }

    private func reset() {
        isRunning = false
        authURL = nil
        deviceCode = nil
        prompt = nil
        progress = nil
        pastedAnswer = ""
        error = nil
    }

    private func handle(_ event: RPCStreamEvent) {
        switch event {
        case .notification(RPCMethod.oauthNotify, let raw):
            guard let notice = try? RPCCoding.decode(OAuthNotifyParams.self, from: raw) else { return }
            switch notice.kind {
            case "auth_url":
                guard let url = notice.url.flatMap(URL.init(string:)), url.scheme == "https" else { return }
                authURL = url
                NSWorkspace.shared.open(url)
            case "device_code":
                guard let code = notice.userCode, let uri = notice.verificationUri else { return }
                deviceCode = (code, uri)
                if let url = URL(string: uri), url.scheme == "https" { NSWorkspace.shared.open(url) }
            default:
                progress = notice.message
            }
        // The sidecar is blocked on this answer, so its rpc id is what to reply to.
        case .request(let id, RPCMethod.oauthPrompt, let raw):
            guard let params = try? RPCCoding.decode(OAuthPromptParams.self, from: raw) else { return }
            prompt = Prompt(id: id, params: params)
            pastedAnswer = ""
        default:
            break
        }
    }
}

/// The subscription sign-in section of a provider's settings.
struct ProviderSignInView: View {
    let provider: BackendProviderSummary
    let catalog: AIProviderCatalog
    @State private var signIn = ProviderSignIn()

    private var buttonTitle: String { provider.auth.oauthLabel ?? "Sign in with \(provider.name)" }
    private var isSignedIn: Bool { provider.auth.signedIn == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Subscription")
                .font(.system(size: 12, weight: .medium))

            if signIn.isRunning {
                running
            } else if isSignedIn {
                HStack(spacing: 8) {
                    Label("Signed in", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.green)
                    Spacer()
                    Button("Sign Out") { Task { _ = await catalog.deleteCredential(providerId: provider.id) } }
                }
            } else {
                Button(buttonTitle) { begin() }
                Text("Opens your browser. Bind stores the sign-in in its own credentials file, and it replaces any API key saved here.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            if let error = signIn.error {
                HStack(spacing: 8) {
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Try Again") { begin() }.controlSize(.small)
                }
            }
        }
        .onDisappear { signIn.cancel() }
    }

    private func begin() {
        let catalog = catalog
        let providerId = provider.id
        signIn.start(providerId: providerId) {
            await catalog.refresh()
            if catalog.selectedProviderId == nil {
                catalog.selectedProviderId = providerId
                catalog.selectedModelId = catalog.provider(for: providerId)?.defaultModel
            }
        }
    }

    @ViewBuilder
    private var running: some View {
        if let device = signIn.deviceCode {
            VStack(alignment: .leading, spacing: 4) {
                Text("Enter this code in your browser")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Text(device.code)
                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                if let url = URL(string: device.uri) {
                    Link(device.uri, destination: url).font(.system(size: 11.5))
                }
            }
        }
        if let prompt = signIn.prompt {
            promptView(prompt)
        }
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(signIn.progress ?? "Waiting for your browser…")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            if let url = signIn.authURL {
                Link("Open again", destination: url).font(.system(size: 11.5))
            }
            Spacer()
            Button("Cancel") { signIn.cancel() }.controlSize(.small)
        }
    }

    private func promptView(_ prompt: ProviderSignIn.Prompt) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(prompt.params.message)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            if let options = prompt.params.options, !options.isEmpty {
                HStack(spacing: 6) {
                    ForEach(options) { option in
                        Button(option.label) { signIn.answer(option.id) }.controlSize(.small)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    TextField(prompt.params.placeholder ?? "", text: $signIn.pastedAnswer)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { signIn.answer(signIn.pastedAnswer.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    Button("Submit") { signIn.answer(signIn.pastedAnswer.trimmingCharacters(in: .whitespacesAndNewlines)) }
                        .disabled(signIn.pastedAnswer.isEmpty)
                }
            }
        }
    }
}
