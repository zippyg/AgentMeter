import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum ClaudeOAuthFetchError: LocalizedError, Sendable {
    case unauthorized
    case rateLimited(retryAfter: Date?)
    case invalidResponse
    case serverError(Int, String?)
    case networkError(Error)

    public static let usageRateLimitDescription =
        "Claude OAuth usage endpoint is rate limited by Anthropic right now. Wait a few minutes, "
            + "then click Refresh. If it keeps happening, run `claude logout && claude login`, then try again."

    public static func isUsageRateLimitDescription(_ description: String?) -> Bool {
        description == self.usageRateLimitDescription
    }

    public var errorDescription: String? {
        switch self {
        case .unauthorized:
            return "Claude OAuth request unauthorized. Run `claude` to re-authenticate."
        case .rateLimited:
            return Self.usageRateLimitDescription
        case .invalidResponse:
            return "Claude OAuth response was invalid."
        case let .serverError(code, body):
            if let body, !body.isEmpty {
                let cleaned = body
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let shortened = cleaned.count > 400 ? String(cleaned.prefix(400)) + "…" : cleaned
                return "Claude OAuth error: HTTP \(code) – \(shortened)"
            }
            return "Claude OAuth error: HTTP \(code)"
        case let .networkError(error):
            return "Claude OAuth network error: \(error.localizedDescription)"
        }
    }
}

struct ClaudeGrantRequestError: Error {
    let status: Int
    let retryAfter: Date?
    let noSeat: Bool
}

enum ClaudeOAuthUsageFetcher {
    private static let baseURL = "https://api.anthropic.com"
    private static let usagePath = "/api/oauth/usage"
    private static let betaHeader = "oauth-2025-04-20"
    private static let fallbackClaudeCodeVersion = "2.1.0"

    static func fetchUsage(
        accessToken: String,
        includeLimitResets: Bool = false,
        detectClaudeVersion: Bool = true,
        now: Date = Date(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        transport: any ProviderHTTPTransport = ProviderHTTPClient.shared) async throws -> OAuthUsageResponse {
        if let blockedUntil = includeLimitResets
            ? ClaudeOAuthUsageRateLimitGate.currentBlockedUntil(accessToken: accessToken, now: now)
            : ClaudeOAuthUsageRateLimitGate.blockedUntil(accessToken: accessToken) {
            throw ClaudeOAuthFetchError.rateLimited(retryAfter: blockedUntil)
        }

        let path = usagePath + (includeLimitResets ? "?cedar_ember=1&skip_spend=1" : "")
        guard let url = URL(string: baseURL + path) else {
            throw ClaudeOAuthFetchError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        if includeLimitResets { request.cachePolicy = .reloadIgnoringLocalCacheData }
        request.timeoutInterval = 30
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if includeLimitResets { request.setValue("cli", forHTTPHeaderField: "x-app") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // OAuth usage endpoint currently requires the beta header.
        request.setValue(Self.betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue(
            Self.claudeCodeUserAgent(
                detectClaudeVersion: detectClaudeVersion && ProviderInteractionContext.current == .userInitiated,
                versionDetector: { ProviderVersionDetector.claudeVersion(environment: environment) }),
            forHTTPHeaderField: "User-Agent")
        if includeLimitResets {
            // The grant surface is gated on the CLI identity as well as x-app, unlike plain usage.
            // Keep this protocol identity aligned with the bundle used to verify the grant schema.
            request.setValue("claude-cli/2.1.322 (external, cli)", forHTTPHeaderField: "User-Agent")
        }

        do {
            let response = try await transport.response(for: request)
            let data = response.data
            if includeLimitResets, [401, 403, 429].contains(response.statusCode) {
                throw ClaudeGrantRequestError(
                    status: response.statusCode,
                    retryAfter: Self.retryAfterDate(from: response.response, now: now),
                    noSeat: response.statusCode == 403)
            }
            if includeLimitResets, response.statusCode != 200,
               ClaudeSwapUsage.ReadFailure.isNoSeat(String(data: data, encoding: .utf8))
            {
                throw ClaudeGrantRequestError(
                    status: response.statusCode,
                    retryAfter: Self.retryAfterDate(from: response.response, now: now),
                    noSeat: true)
            }
            switch response.statusCode {
            case 200:
                let usage = try Self.decodeUsageResponse(data)
                if !includeLimitResets { ClaudeOAuthUsageRateLimitGate.recordSuccess(accessToken: accessToken) }
                return usage
            case 401:
                throw ClaudeOAuthFetchError.unauthorized
            case 429:
                let retryAfter = Self.retryAfterDate(from: response.response)
                ClaudeOAuthUsageRateLimitGate.recordRateLimit(accessToken: accessToken, retryAfter: retryAfter)
                throw ClaudeOAuthFetchError.rateLimited(
                    retryAfter: ClaudeOAuthUsageRateLimitGate.currentBlockedUntil(accessToken: accessToken) ?? retryAfter)
            case 403:
                let body = String(data: data, encoding: .utf8)
                throw ClaudeOAuthFetchError.serverError(response.statusCode, body)
            default:
                let body = String(data: data, encoding: .utf8)
                throw ClaudeOAuthFetchError.serverError(response.statusCode, body)
            }
        } catch let error as ClaudeGrantRequestError {
            throw error
        } catch let error as ClaudeOAuthFetchError {
            throw error
        } catch {
            throw ClaudeOAuthFetchError.networkError(error)
        }
    }

    static func decodeUsageResponse(_ data: Data) throws -> OAuthUsageResponse {
        let decoder = JSONDecoder()
        return try decoder.decode(OAuthUsageResponse.self, from: data)
    }

    static func parseISO8601Date(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    private static func retryAfterDate(from response: HTTPURLResponse, now: Date = Date()) -> Date? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        else { return nil }

        if let seconds = TimeInterval(raw), seconds >= 0 {
            return now.addingTimeInterval(seconds)
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss zzz"
        return formatter.date(from: raw)
    }

    private static func claudeCodeUserAgent(
        detectClaudeVersion: Bool,
        versionDetector: () -> String? = { ProviderVersionDetector.claudeVersion() }) -> String
    {
        self.claudeCodeUserAgent(versionString: detectClaudeVersion ? versionDetector() : nil)
    }

    private static func claudeCodeUserAgent(versionString: String?) -> String {
        let version = self.normalizedClaudeCodeVersion(versionString) ?? self.fallbackClaudeCodeVersion
        return "claude-code/\(version)"
    }

    private static func normalizedClaudeCodeVersion(_ versionString: String?) -> String? {
        guard let raw = versionString?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let token = raw.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? raw
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct OAuthUsageResponse: Decodable {
    let fiveHour: OAuthUsageWindow?
    let sevenDay: OAuthUsageWindow?
    let sevenDayOAuthApps: OAuthUsageWindow?
    let sevenDayOpus: OAuthUsageWindow?
    let sevenDaySonnet: OAuthUsageWindow?
    let sevenDayRoutines: OAuthUsageWindow?
    let sevenDayRoutinesSourceKey: String?
    let iguanaNecktie: OAuthUsageWindow?
    let limits: [OAuthUsageLimit]
    let extraUsage: OAuthExtraUsage?
    let limitResets: ClaudeLimitResets?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        self.fiveHour = Self.decodeWindow(in: container, keys: ["five_hour"])
        self.sevenDay = Self.decodeWindow(in: container, keys: ["seven_day"])
        self.sevenDayOAuthApps = Self.decodeWindow(in: container, keys: ["seven_day_oauth_apps"])
        self.sevenDayOpus = Self.decodeWindow(in: container, keys: ["seven_day_opus"])
        self.sevenDaySonnet = Self.decodeWindow(in: container, keys: ["seven_day_sonnet"])
        let routines = Self.decodeWindowWithSource(in: container, keys: [
            "seven_day_routines",
            "seven_day_claude_routines",
            "claude_routines",
            "routines",
            "routine",
            "seven_day_cowork",
            "cowork",
        ])
        self.sevenDayRoutines = routines.window
        self.sevenDayRoutinesSourceKey = routines.sourceKey
        self.iguanaNecktie = Self.decodeWindow(in: container, keys: ["iguana_necktie"])
        self.limits = Self.decodeValue(in: container, keys: ["limits"]) ?? []
        self.extraUsage = Self.decodeValue(in: container, keys: ["extra_usage"])
        self.limitResets = Self.decodeValue(in: container, keys: ["cedar_ember"])
    }

    private static func decodeWindow(
        in container: KeyedDecodingContainer<DynamicCodingKey>,
        keys: [String]) -> OAuthUsageWindow?
    {
        self.decodeValue(in: container, keys: keys)
    }

    private static func decodeWindowWithSource(
        in container: KeyedDecodingContainer<DynamicCodingKey>,
        keys: [String]) -> (window: OAuthUsageWindow?, sourceKey: String?)
    {
        var firstNullKey: String?
        for keyName in keys {
            guard let key = DynamicCodingKey(stringValue: keyName) else { continue }
            guard container.contains(key) else { continue }
            if let value = try? container.decodeIfPresent(OAuthUsageWindow.self, forKey: key) {
                return (value, keyName)
            }
            if firstNullKey == nil {
                firstNullKey = keyName
            }
        }
        return (nil, firstNullKey)
    }

    private static func decodeValue<T: Decodable>(
        in container: KeyedDecodingContainer<DynamicCodingKey>,
        keys: [String]) -> T?
    {
        for keyName in keys {
            guard let key = DynamicCodingKey(stringValue: keyName) else { continue }
            if let value = try? container.decodeIfPresent(T.self, forKey: key) {
                return value
            }
        }
        return nil
    }
}

private struct DynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        nil
    }
}

struct OAuthUsageWindow: Decodable {
    let utilization: Double?
    let resetsAt: String?

    enum CodingKeys: String, CodingKey {
        case utilization
        case resetsAt = "resets_at"
    }
}

struct OAuthUsageLimit: Decodable {
    let group: String?
    let percent: Double?
    let resetsAt: String?
    let scope: Scope?

    struct Scope: Decodable {
        let model: Model?
    }

    struct Model: Decodable {
        let displayName: String?

        enum CodingKeys: String, CodingKey {
            case displayName = "display_name"
        }
    }

    enum CodingKeys: String, CodingKey {
        case group
        case percent
        case resetsAt = "resets_at"
        case scope
    }
}

extension OAuthUsageLimit {
    var scopedModelName: String? {
        let name = self.scope?.model?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (name?.isEmpty ?? true) ? nil : name
    }

    func scopedWeeklyWindow() -> NamedRateWindow? {
        guard self.group == "weekly",
              let name = self.scopedModelName,
              let percent
        else {
            return nil
        }
        let usedPercent = min(100, max(0, percent))
        let resetDate = ClaudeOAuthUsageFetcher.parseISO8601Date(self.resetsAt)
        let resetDescription = resetDate.map(Self.formatResetDate)
        return NamedRateWindow(
            id: "claude-\(Self.windowIDSlug(name))",
            title: name,
            window: RateWindow(
                usedPercent: usedPercent,
                windowMinutes: 7 * 24 * 60,
                resetsAt: resetDate,
                resetDescription: resetDescription))
    }

    private static func windowIDSlug(_ value: String) -> String {
        let scalars = value.lowercased().unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "-"
        }
        let collapsed = String(scalars)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return collapsed.isEmpty ? "scoped" : collapsed
    }

    private static func formatResetDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d 'at' h:mma"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: date)
    }
}

struct OAuthExtraUsage: Decodable {
    let isEnabled: Bool?
    let monthlyLimit: Double?
    let usedCredits: Double?
    let utilization: Double?
    let currency: String?

    enum CodingKeys: String, CodingKey {
        case isEnabled = "is_enabled"
        case monthlyLimit = "monthly_limit"
        case usedCredits = "used_credits"
        case utilization
        case currency
    }
}

#if DEBUG
extension ClaudeOAuthUsageFetcher {
    static func _decodeUsageResponseForTesting(_ data: Data) throws -> OAuthUsageResponse {
        try self.decodeUsageResponse(data)
    }

    static func _userAgentForTesting(versionString: String?) -> String {
        self.claudeCodeUserAgent(versionString: versionString)
    }

    static func _userAgentForTesting(
        detectClaudeVersion: Bool,
        versionDetector: () -> String?) -> String
    {
        self.claudeCodeUserAgent(
            detectClaudeVersion: detectClaudeVersion,
            versionDetector: versionDetector)
    }

    static func _retryAfterDateForTesting(from response: HTTPURLResponse, now: Date) -> Date? {
        self.retryAfterDate(from: response, now: now)
    }
}
#endif
