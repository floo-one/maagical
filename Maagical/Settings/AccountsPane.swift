import SwiftUI
import MaagicalCore

/// Every key and sign-in Maagical uses, each with the features that need it: the API keys
/// and Google Calendar (for Meetings).
struct AccountsPane: View {
    @Environment(AppContainer.self) private var container
    @State private var elevenLabs = ""
    @State private var anthropic = ""
    @State private var groq = ""
    @State private var saved = false
    @State private var error: String?

    var body: some View {
        Form {
            PaneHeader(.accounts, subtitle: "Every key and sign-in in one place, kept in your Keychain.")
            if container.keyHealth.hasFailures {
                failureBanner
            }
            Section("API keys") {
                keyField(.elevenLabs, text: $elevenLabs)
                keyField(.anthropic, text: $anthropic)
                keyField(.groq, text: $groq)
                HStack {
                    if container.keyHealth.isCheckingAny {
                        ProgressView().controlSize(.small)
                        Text("Checking keys…").foregroundStyle(.secondary)
                    } else if saved {
                        Text("Saved").foregroundStyle(.secondary)
                    }
                    if let error { Text(error).foregroundStyle(.red) }
                    Spacer()
                    Button("Test Keys") {
                        if container.secrets.read(.elevenLabs) != nil {
                            container.catalogs.refresh()
                        }
                        Task { await container.validateKeys([.anthropic, .groq]) }
                    }
                    .disabled(container.keyHealth.isCheckingAny || !hasAnyStoredKey)
                    Button("Save Keys") { save() }
                        .keyboardShortcut(.defaultAction)
                }
            }
            GoogleAccountSection()
        }
        .formStyle(.grouped)
        .onAppear {
            elevenLabs = container.secrets.read(.elevenLabs) ?? ""
            anthropic = container.secrets.read(.anthropic) ?? ""
            groq = container.secrets.read(.groq) ?? ""
        }
    }

    private var hasAnyStoredKey: Bool {
        SecretKey.apiKeys.contains { container.secrets.read($0) != nil }
    }

    private var failureBanner: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white, .red)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 4) {
                    Text(container.keyHealth.headline)
                        .font(.headline)
                        .foregroundStyle(.red)
                    ForEach(container.keyHealth.failedKeys) { failure in
                        Text("\(failure.key.displayName): \(failure.reason) (\(failure.key.usedBy))")
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
        }
        .listRowBackground(Color.red.opacity(0.10))
    }

    private func keyField(_ key: SecretKey, text: Binding<String>) -> some View {
        let state = container.keyHealth.state(for: key)
        let service = key.displayName
        return VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                HStack(spacing: 8) {
                    SecureField(service, text: text, prompt: Text("API key"))
                        .labelsHidden()
                    statusBadge(for: key, state: state)
                    if let url = key.apiKeyURL {
                        keyLink(for: service, url: url)
                    }
                }
            } label: {
                Text(service)
                Text("Used by \(key.usedBy)")
            }
            if case .failed(let failure) = state {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                    Text(failure.reason)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if key == .elevenLabs, case .limited(let note) = container.catalogs.voicesState {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func keyLink(for service: String, url: URL) -> some View {
        Link(destination: url) {
            HStack(spacing: 3) {
                Text("Get key")
                Image(systemName: "arrow.up.right")
                    .font(.caption2.weight(.semibold))
            }
        }
        .fixedSize()
        .help("Open \(service) API keys (\(url.host() ?? url.absoluteString))")
        .accessibilityLabel("Get \(service) API key")
    }

    @ViewBuilder
    private func statusBadge(for key: SecretKey, state: KeyCheckState) -> some View {
        switch state {
        case .checking:
            ProgressView()
                .controlSize(.small)
                .frame(width: 16, height: 16)
                .help("Checking \(key.displayName) key…")
        case .failed(let failure):
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.white, .red)
                .help(failure.reason)
                .accessibilityLabel("\(key.displayName) key failed: \(failure.reason)")
        case .valid:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .help("\(key.displayName) key verified")
                .accessibilityLabel("\(key.displayName) key verified")
        case .unchecked:
            if container.secrets.read(key) != nil {
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(.secondary)
                    .help("\(key.displayName) key saved (not tested yet)")
                    .accessibilityLabel("\(key.displayName) key saved")
            } else {
                Image(systemName: "circle.dashed")
                    .foregroundStyle(.secondary)
                    .help("No \(key.displayName) key saved")
                    .accessibilityLabel("No \(key.displayName) key saved")
            }
        }
    }

    private func save() {
        let entries: [(SecretKey, String)] = [
            (.elevenLabs, elevenLabs),
            (.anthropic, anthropic),
            (.groq, groq),
        ]
        var toValidate: [SecretKey] = []
        do {
            for (key, raw) in entries {
                let previous = container.secrets.read(key)
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                try container.secrets.write(trimmed, for: key)
                if trimmed.isEmpty {
                    container.keyHealth.clear(key)
                } else if trimmed != previous || container.keyHealth.failures[key] != nil {
                    container.keyHealth.clear(key)
                    toValidate.append(key)
                }
            }
            saved = true
            error = nil
            // RemoteCatalogs validates the ElevenLabs key as part of loading voices, avoiding a duplicate request.
            container.catalogs.refresh()
            let nonElevenLabs = toValidate.filter { $0 != .elevenLabs }
            if !nonElevenLabs.isEmpty {
                Task { await container.validateKeys(nonElevenLabs) }
            }
        } catch {
            self.error = "Could not save: \(error.localizedDescription)"
        }
    }
}
