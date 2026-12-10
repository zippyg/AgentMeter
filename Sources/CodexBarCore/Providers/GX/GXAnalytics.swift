import Foundation

public struct GXAnalytics: Sendable {
    public struct Calls: Codable, Equatable, Sendable {
        public var count = 0
        public var tokens = 0
        public var costUSD = 0.0
        public var unpriced = 0

        public init(count: Int = 0, tokens: Int = 0, costUSD: Double = 0, unpriced: Int = 0) {
            self.count = count
            self.tokens = tokens
            self.costUSD = costUSD
            self.unpriced = unpriced
        }

        mutating func add(_ other: Self) {
            self.count += other.count
            self.tokens += other.tokens
            self.costUSD += other.costUSD
            self.unpriced += other.unpriced
        }
    }

    public struct Day: Codable, Equatable, Sendable {
        public let date: String
        public private(set) var ultra = Calls()
        public private(set) var api = Calls()
        /// Included in API, with its own count and estimated cost for the overflow readout.
        public private(set) var overflow = Calls()
        public internal(set) var completedLanes = 0
        public internal(set) var successfulLanes = 0

        public init(date: String) {
            self.date = date
        }

        mutating func record(_ calls: Calls, ultra: Bool, overflow: Bool) {
            if ultra {
                self.ultra.add(calls)
            } else {
                self.api.add(calls)
                if overflow { self.overflow.add(calls) }
            }
        }

        public mutating func add(_ other: Self) {
            self.ultra.add(other.ultra)
            self.api.add(other.api)
            self.overflow.add(other.overflow)
            self.completedLanes += other.completedLanes
            self.successfulLanes += other.successfulLanes
        }

        public var laneSuccessRate: Double? {
            self.completedLanes > 0 ? Double(self.successfulLanes) / Double(self.completedLanes) : nil
        }
    }

    public struct History: Codable, Equatable, Sendable {
        public let daily: [Day]
        public let spendLedgerAvailable: Bool
        public let laneLedgerAvailable: Bool
        public let skippedSpendLines: Int
        public let skippedLaneLines: Int

        public init(
            daily: [Day], spendLedgerAvailable: Bool, laneLedgerAvailable: Bool,
            skippedSpendLines: Int, skippedLaneLines: Int)
        {
            self.daily = daily
            self.spendLedgerAvailable = spendLedgerAvailable
            self.laneLedgerAvailable = laneLedgerAvailable
            self.skippedSpendLines = skippedSpendLines
            self.skippedLaneLines = skippedLaneLines
        }
    }

    public let tokens: CostUsageTokenSnapshot
    public let history: History
}
