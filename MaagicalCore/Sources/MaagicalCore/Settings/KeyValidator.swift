import Foundation

/// Outcome of a zero-token API key validation ping.
public enum KeyValidationResult: Sendable, Equatable {
    case valid
    case invalid(reason: String)
    /// Offline, timed out, rate-limited, or server error: do not falsely accuse the key.
    case skipped
}

/// Validates stored API keys using lightweight zero-token list endpoints.
public enum KeyValidator {
    private static let timeout: TimeInterval = 10

    public static func validate(
        key: SecretKey,
        value: String,
        http: any HTTPClient,
        elevenLabsBaseURL: URL = URL(string: "https://api.elevenlabs.io")!,
        anthropicBaseURL: URL = URL(string: "https://api.anthropic.com")!,
        groqBaseURL: URL = URL(string: "https://api.groq.com")!
    ) async -> KeyValidationResult {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .skipped }
        guard let request = buildRequest(
            key: key,
            value: trimmed,
            elevenLabsBaseURL: elevenLabsBaseURL,
            anthropicBaseURL: anthropicBaseURL,
            groqBaseURL: groqBaseURL
        ) else {
            return .skipped
        }

        let response: HTTPResponse
        do {
            response = try await http.send(request)
        } catch {
            return .skipped
        }

        switch response.status {
        case 200:
            return .valid
        case 401, 403:
            let parsed = parseError(response.body)
            // ElevenLabs keys scoped to TTS without Voices:Read still speak fine.
            if key == .elevenLabs, parsed.status == "missing_permissions" {
                return .valid
            }
            return .invalid(reason: rejectionReason(parsed.message, for: key))
        case 400 where key == .elevenLabs && ElevenLabsError.isAuthError(status: response.status, data: response.body):
            let parsed = parseError(response.body)
            return .invalid(reason: rejectionReason(parsed.message, for: key))
        default:
            return .skipped
        }
    }

    private static func rejectionReason(_ raw: String?, for key: SecretKey) -> String {
        let message = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let message, !message.isEmpty { return message }
        return "\(key.displayName) rejected this key"
    }

    static func buildRequest(
        key: SecretKey,
        value: String,
        elevenLabsBaseURL: URL,
        anthropicBaseURL: URL,
        groqBaseURL: URL
    ) -> URLRequest? {
        switch key {
        case .elevenLabs:
            var request = URLRequest(url: elevenLabsBaseURL.appendingPathComponent("/v1/voices"))
            request.httpMethod = "GET"
            request.timeoutInterval = timeout
            request.setValue(value, forHTTPHeaderField: "xi-api-key")
            return request
        case .anthropic:
            var request = URLRequest(url: anthropicBaseURL.appendingPathComponent("/v1/models"))
            request.httpMethod = "GET"
            request.timeoutInterval = timeout
            request.setValue(value, forHTTPHeaderField: "x-api-key")
            request.setValue(AnthropicClient.apiVersion, forHTTPHeaderField: "anthropic-version")
            return request
        case .groq:
            var request = URLRequest(url: groqBaseURL.appendingPathComponent("/openai/v1/models"))
            request.httpMethod = "GET"
            request.timeoutInterval = timeout
            request.setValue("Bearer \(value)", forHTTPHeaderField: "Authorization")
            return request
        case .googleRefreshToken:
            return nil
        }
    }

    private struct ErrorBody: Decodable {
        struct Detail: Decodable {
            let message: String?
            let status: String?
        }
        let detail: Detail?
        let error: Detail?
    }

    private static func parseError(_ data: Data) -> (message: String?, status: String?) {
        guard let decoded = try? JSONDecoder().decode(ErrorBody.self, from: data) else {
            return (nil, nil)
        }
        let detail = decoded.detail ?? decoded.error
        return (detail?.message, detail?.status)
    }
}
