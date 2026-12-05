import Foundation

public struct AgentMeterPhoneAgents: Codable, Equatable, Sendable {
    public struct Engine: Codable, Equatable, Sendable {
        public let working: Int
        public let open: Int
        public let subagents: Int

        public init(working: Int, open: Int, subagents: Int) {
            self.working = working
            self.open = open
            self.subagents = subagents
        }
    }

    public let claude: Engine
    public let codex: Engine
    public let partial: Bool

    public init(claude: Engine, codex: Engine, partial: Bool) {
        self.claude = claude
        self.codex = codex
        self.partial = partial
    }
}

public struct AgentMeterPhoneWorkSeat: Codable, Equatable, Identifiable, Sendable {
    public enum Role: String, Codable, Sendable {
        case active, next, spent, noSeat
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
