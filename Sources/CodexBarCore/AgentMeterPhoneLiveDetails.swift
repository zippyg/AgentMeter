import Foundation

public struct AgentMeterPhoneAgents: Codable, Equatable, Sendable {
    public struct Engine: Codable, Equatable, Sendable {
        public let sessions: Int
        public let subagents: Int

        public var summary: String {
            "\(self.sessions.formatted()) + \(self.subagents.formatted())"
        }

        var accessibilitySummary: String {
            "Top-level sessions: \(self.sessions.formatted()), subagents: \(self.subagents.formatted())"
        }

        public init(sessions: Int, subagents: Int) {
            self.sessions = sessions
            self.subagents = subagents
        }

        private enum CodingKeys: String, CodingKey {
            case sessions, subagents
        }

        private enum LegacyKeys: String, CodingKey {
            case working
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.subagents = try container.decode(Int.self, forKey: .subagents)
            if let sessions = try container.decodeIfPresent(Int.self, forKey: .sessions) {
                self.sessions = sessions
            } else {
                let legacy = try decoder.container(keyedBy: LegacyKeys.self)
                let working = try legacy.decode(Int.self, forKey: .working)
                self.sessions = max(0, max(0, working) - max(0, self.subagents))
            }
        }
    }

    public let claude: Engine
    public let codex: Engine
    public let gemini: Engine
    public let partial: Bool

    public var total: Int {
        self.claude.sessions + self.claude.subagents + self.codex.sessions + self.codex.subagents +
            self.gemini.sessions + self.gemini.subagents
    }

    public init(claude: Engine, codex: Engine, gemini: Engine = .init(sessions: 0, subagents: 0), partial: Bool) {
        self.claude = claude
        self.codex = codex
        self.gemini = gemini
        self.partial = partial
    }

    private enum CodingKeys: String, CodingKey {
        case claude, codex, gemini, partial
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.claude = try container.decode(Engine.self, forKey: .claude)
        self.codex = try container.decode(Engine.self, forKey: .codex)
        self.gemini = try container.decodeIfPresent(Engine.self, forKey: .gemini) ?? .init(sessions: 0, subagents: 0)
        self.partial = try container.decode(Bool.self, forKey: .partial)
    }
}

public struct AgentMeterPhoneWorkSeat: Codable, Equatable, Identifiable, Sendable {
    public enum Role: String, Codable, Sendable {
        case active, next, spent, noSeat, unknown

        public init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer().decode(String.self)
            self = Self(rawValue: value) ?? .unknown
        }
    }

    public var id: Int { self.account }
    public let account: Int
    public let name: String
    public let role: Role
    public let fiveHour: Double?
    public let weekly: Double?
    public let fiveHourReset: Date?
    public let weeklyReset: Date?
    public let backAt: Date?

    public init(
        account: Int, name: String, role: Role, fiveHour: Double?, weekly: Double?,
        fiveHourReset: Date?, weeklyReset: Date?, backAt: Date?)
    {
        self.account = account
        self.name = name
        self.role = role
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.fiveHourReset = fiveHourReset
        self.weeklyReset = weeklyReset
        self.backAt = backAt
    }
}

public struct AgentMeterPhoneSwitch: Codable, Equatable, Sendable {
    public let at: TimeInterval
    public let from: String
    public let to: String
    public let reason: String

    public init(at: TimeInterval, from: String, to: String, reason: String) {
        self.at = at
        self.from = from
        self.to = to
        self.reason = reason
    }
}
