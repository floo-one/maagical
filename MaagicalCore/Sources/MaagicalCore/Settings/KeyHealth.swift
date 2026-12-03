import Foundation
import Observation

extension SecretKey {
    /// User-entered API keys shown in Settings > Accounts (excludes OAuth tokens).
    public static let apiKeys: [SecretKey] = [.elevenLabs, .anthropic, .groq]

    public var displayName: String {
        switch self {
        case .elevenLabs: return "ElevenLabs"
        case .anthropic: return "Anthropic"
        case .groq: return "Groq"
        case .googleRefreshToken: return "Google"
        }
    }

    public var usedBy: String {
        switch self {
        case .elevenLabs: return "Read and Smart Read"
        case .anthropic: return "Smart Read"
        case .groq: return "Dictation"
        case .googleRefreshToken: return "Meetings"
        }
    }

    /// Direct URL to create or manage this provider's API key; nil for OAuth tokens.
    public var apiKeyURL: URL? {
        switch self {
        case .elevenLabs: URL(string: "https://elevenlabs.io/app/developers/api-keys")
        case .anthropic: URL(string: "https://platform.claude.com/settings/keys")
        case .groq: URL(string: "https://console.groq.com/keys")
        case .googleRefreshToken: nil
        }
    }
}

/// A recorded authentication failure for one stored API key.
public struct KeyFailure: Sendable, Equatable, Identifiable {
    public var id: SecretKey { key }
    public let key: SecretKey
    public let reason: String
    public let failedAt: Date

    public init(key: SecretKey, reason: String, failedAt: Date = Date()) {
        self.key = key
        self.reason = reason
        self.failedAt = failedAt
    }
}

/// Live health state of one API key for Settings > Accounts.
public enum KeyCheckState: Sendable, Equatable {
    case unchecked
    case checking
    case valid
    case failed(KeyFailure)
}

/// Tracks which API keys have failed authentication so the menu bar, popover panel, notch
/// alert banner, and Settings > Accounts all show failures unmistakably until resolved.
@MainActor
@Observable
public final class KeyHealth {
    /// How long the notch drop-down banner stays visible after a key fails.
    public static let alertDuration: Duration = .seconds(10)

    public private(set) var failures: [SecretKey: KeyFailure] = [:]
    public private(set) var verified: Set<SecretKey> = []
    public private(set) var checking: Set<SecretKey> = []
    /// Most recent key failure for the transient notch drop-down alert; nil once dismissed or timed out.
    public private(set) var recentAlert: KeyFailure?

    /// Fires whenever a key failure is reported (used by the app to play a subtle alert sound).
    @ObservationIgnored public var onNewFailure: (@MainActor (KeyFailure) -> Void)?

    @ObservationIgnored private let clock: any SessionClock
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var alertTask: Task<Void, Never>?

    public init(clock: any SessionClock = ContinuousSessionClock(), now: @escaping @Sendable () -> Date = Date.init) {
        self.clock = clock
        self.now = now
    }

    /// Failed keys in stable UI order (`SecretKey.apiKeys`).
    public var failedKeys: [KeyFailure] {
        SecretKey.apiKeys.compactMap { failures[$0] }
    }

    public var hasFailures: Bool { !failures.isEmpty }
    public var isCheckingAny: Bool { !checking.isEmpty }

    public func state(for key: SecretKey) -> KeyCheckState {
        if checking.contains(key) { return .checking }
        if let failure = failures[key] { return .failed(failure) }
        if verified.contains(key) { return .valid }
        return .unchecked
    }

    public func markChecking(_ key: SecretKey) {
        checking.insert(key)
    }

    public func finishChecking(_ key: SecretKey) {
        checking.remove(key)
    }

    public func reportFailure(_ key: SecretKey, reason: String) {
        checking.remove(key)
        verified.remove(key)
        let cleaned = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let failure = KeyFailure(
            key: key,
            reason: cleaned.isEmpty ? "\(key.displayName) rejected this key" : cleaned,
            failedAt: now()
        )
        failures[key] = failure
        recentAlert = failure
        scheduleAlertDismissal(for: failure)
        onNewFailure?(failure)
    }

    public func reportSuccess(_ key: SecretKey) {
        checking.remove(key)
        failures.removeValue(forKey: key)
        verified.insert(key)
        if recentAlert?.key == key {
            dismissAlert()
        }
    }

    /// Clears all state for `key` (e.g. when the user deletes or edits the key).
    public func clear(_ key: SecretKey) {
        checking.remove(key)
        failures.removeValue(forKey: key)
        verified.remove(key)
        if recentAlert?.key == key {
            dismissAlert()
        }
    }

    public func dismissAlert() {
        alertTask?.cancel()
        alertTask = nil
        recentAlert = nil
    }

    private func scheduleAlertDismissal(for failure: KeyFailure) {
        alertTask?.cancel()
        let clock = clock
        alertTask = Task { [weak self] in
            do {
                try await clock.sleep(for: Self.alertDuration)
            } catch {
                return
            }
            guard let self, self.recentAlert == failure else { return }
            self.recentAlert = nil
            self.alertTask = nil
        }
    }

    // MARK: Shared display copy

    /// Concise label shown next to the red warning icon in the macOS menu bar.
    public var menuBarTitle: String {
        Self.menuBarTitle(for: failedKeys)
    }

    /// Short bold headline for cards, banners, and Settings.
    public var headline: String {
        Self.headline(for: failedKeys)
    }

    /// Plain explanation of what failed and what is affected.
    public var detailLine: String {
        Self.detailLine(for: failedKeys)
    }

    public nonisolated static func menuBarTitle(for failed: [KeyFailure]) -> String {
        failed.count > 1 ? "\(failed.count) keys failed" : "Key failed"
    }

    public nonisolated static func headline(for failed: [KeyFailure]) -> String {
        guard let first = failed.first else { return "" }
        if failed.count == 1 {
            return "\(first.key.displayName) key failed"
        }
        return "\(failed.count) API keys failed"
    }

    public nonisolated static func detailLine(for failed: [KeyFailure]) -> String {
        guard let first = failed.first else { return "" }
        if failed.count == 1 {
            let reason = first.reason.hasSuffix(".") ? String(first.reason.dropLast()) : first.reason
            return "\(reason). \(first.key.usedBy) won't work until you update it."
        }
        let names = failed.map(\.key.displayName).joined(separator: ", ")
        return "\(names) keys were rejected. Update them in Accounts."
    }
}
