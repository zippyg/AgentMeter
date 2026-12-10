import Foundation

/// Overflow routing and history deliberately have different lifetimes: history ends only on removal.
public struct CodexOverflowConfiguration: Decodable, Sendable {
    public let home: String
    public let accountEmail: String?
    private let until: String?
    private let enabled: Bool?
    public var switchAt: Double { self.threshold ?? 95 }
    private let threshold: Double?

    private enum CodingKeys: String, CodingKey {
        case home, until, enabled
        case accountEmail = "account_email"
        case threshold = "switch_at"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.home = try values.decode(String.self, forKey: .home)
        self.accountEmail = try? values.decode(String.self, forKey: .accountEmail)
        self.until = try? values.decode(String.self, forKey: .until)
        self.enabled = try? values.decode(Bool.self, forKey: .enabled)
        if values.contains(.threshold) {
            self.threshold = (try? values.decode(Double.self, forKey: .threshold))
                ?? (try? values.decode(String.self, forKey: .threshold)).flatMap(Double.init) ?? .nan
        } else {
            self.threshold = nil
        }
    }

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/codex-overflow.json")
    }

    public static func configurationURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        environment["CODEX_OVERFLOW_CONFIG"].map { URL(fileURLWithPath: $0) } ?? Self.defaultURL
    }

    private static let cache = StatCachedFile<Self>()

    public static func load(
        from url: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) -> Self?
    {
        let resolvedURL = url ?? Self.configurationURL(environment: environment)
        return self.cache.load(url: resolvedURL) { data in
            guard let config = try? JSONDecoder().decode(Self.self, from: data),
                  !config.home.isEmpty else { return nil }
            return config
        }
    }

    public var homeURL: URL {
        URL(fileURLWithPath: (self.home as NSString).expandingTildeInPath, isDirectory: true)
    }

    public func allowsOverflow(now: Date, calendar: Calendar = .current) -> Bool {
        guard self.enabled != false, let until else { return false }
        let bytes = Array(until.utf8)
        guard bytes.count == 10, bytes[4] == 0x2D, bytes[7] == 0x2D else { return false }
        func digit(_ b: UInt8) -> Int? { (b >= 0x30 && b <= 0x39) ? Int(b - 0x30) : nil }
        guard let y0 = digit(bytes[0]), let y1 = digit(bytes[1]), let y2 = digit(bytes[2]), let y3 = digit(bytes[3]),
              let m0 = digit(bytes[5]), let m1 = digit(bytes[6]),
              let d0 = digit(bytes[8]), let d1 = digit(bytes[9])
        else { return false }
        let year = y0 * 1000 + y1 * 100 + y2 * 10 + y3
        let month = m0 * 10 + m1
        let day = d0 * 10 + d1
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        var comps = DateComponents()
        comps.calendar = gregorian
        comps.timeZone = calendar.timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        guard let end = gregorian.date(from: comps) else { return false }
        let check = gregorian.dateComponents([.year, .month, .day], from: end)
        guard check.year == year, check.month == month, check.day == day else { return false }
        return calendar.startOfDay(for: now) <= end
    }
}
