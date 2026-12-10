import Foundation

public struct GXBilling: Sendable, Equatable {
    public let creditTotalUSD: Double
    public let creditRemainingUSD: Double
    public let creditExpires: Date
    public let monthCostUSD: Double?
    public let monthCreditsUSD: Double?
    public let asOf: Date
    public let source: String

    public var creditUsedPercent: Double {
        100 * ((self.creditTotalUSD - self.creditRemainingUSD) / self.creditTotalUSD)
    }

    private static let cache = StatCachedFile<Self>()

    public static func load(environment: [String: String] = ProcessInfo.processInfo.environment) -> Self? {
        let url = environment["GX_BILLING_PATH"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? GXSpendLedger.ledgerURL(environment: environment).deletingLastPathComponent()
            .appendingPathComponent("gx-billing.json")
        return self.cache.load(url: url) { data in
            guard let record = try? JSONDecoder().decode(Record.self, from: data),
                  record.creditTotalUSD.isFinite, record.creditTotalUSD > 0,
                  record.creditRemainingUSD.isFinite, record.creditRemainingUSD >= 0,
                  let asOf = GXSpendLedger.parseTimestamp(record.asOf)
            else { return nil }

            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd"
            guard let expires = formatter.date(from: record.creditExpires),
                  formatter.string(from: expires) == record.creditExpires
            else { return nil }

            return Self(
                creditTotalUSD: record.creditTotalUSD,
                creditRemainingUSD: min(record.creditRemainingUSD, record.creditTotalUSD),
                creditExpires: expires,
                monthCostUSD: record.monthCostUSD,
                monthCreditsUSD: record.monthCreditsUSD,
                asOf: asOf,
                source: record.source)
        }
    }

    private struct Record: Decodable {
        let creditTotalUSD: Double
        let creditRemainingUSD: Double
        let creditExpires: String
        let monthCostUSD: Double?
        let monthCreditsUSD: Double?
        let asOf: String
        let source: String

        private enum CodingKeys: String, CodingKey {
            case creditTotalUSD = "credit_total_usd"
            case creditRemainingUSD = "credit_remaining_usd"
            case creditExpires = "credit_expires"
            case monthCostUSD = "month_cost_usd"
            case monthCreditsUSD = "month_credits_usd"
            case asOf = "as_of"
            case source
        }
    }
}
