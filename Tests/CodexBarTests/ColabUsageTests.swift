import Foundation
import Testing
@testable import AgentMeter

struct ColabUsageTests {
    private static let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
    private static let output = """
    Current balance: 2500.00 compute units
    Usage rate: 0.00/hr
    Active assignments: 0
    """

    @Test func parsesUsage() {
        #expect(ColabReading.parse(Self.output, timestamp: Self.timestamp) == .init(
            timestamp: Self.timestamp, balance: 2500, rate: 0, assignments: 0))
    }

    @Test func parsesGroupedNumbers() {
        let output = """
        Current balance: 2,499.56 compute units
        Usage rate: 1,234.50/hr
        Active assignments: 2
        """
        #expect(ColabReading.parse(output, timestamp: Self.timestamp) == .init(
            timestamp: Self.timestamp, balance: 2499.56, rate: 1234.5, assignments: 2))
    }

    @Test func rejectsMissingLinesAndJunk() {
        let lines = Self.output.split(separator: "\n")
        for index in lines.indices {
            var incomplete = lines
            incomplete.remove(at: index)
            #expect(ColabReading.parse(incomplete.joined(separator: "\n"), timestamp: Self.timestamp) == nil)
        }
        for output in ["unrelated output", "2,50.00", "2500junk", "nan", "-4", "500,00"] {
            let malformed = Self.output.replacingOccurrences(of: "2500.00", with: output)
            #expect(ColabReading.parse(malformed, timestamp: Self.timestamp) == nil)
        }
        #expect(ColabReading.parse(Self.output + "\nUsage rate: 9.80/hr", timestamp: Self.timestamp) == nil)
    }

    @Test func dailyUsageCountsDropsAndRetainsOnlySampledDays() {
        let calendar = Calendar(identifier: .iso8601)
        let start = calendar.startOfDay(for: Self.timestamp)
        func sample(day: Int, hour: Int, balance: Double) -> ColabReading {
            let date = calendar.date(byAdding: .day, value: day, to: start)!
            let timestamp = calendar.date(byAdding: .hour, value: hour, to: date)!
            return ColabReading(timestamp: timestamp, balance: balance, rate: 0, assignments: 0)
        }
        let readings = [
            sample(day: 0, hour: 8, balance: 2500),
            sample(day: 0, hour: 9, balance: 2496),
            sample(day: 0, hour: 10, balance: 2491),
            sample(day: 1, hour: 8, balance: 3000),
            sample(day: 1, hour: 9, balance: 2995),
            sample(day: 3, hour: 8, balance: 2993),
            sample(day: 4, hour: 8, balance: 2993),
            sample(day: 5, hour: 8, balance: 2990),
        ]
        let now = sample(day: 4, hour: 12, balance: 0).timestamp
        let days = ColabReading.dailyUsage(readings.reversed(), now: now, calendar: calendar)
        #expect(days.map(\.units) == [9, 5, 2, 0])
        #expect(days.map(\.id) == [0, 1, 3, 4].map {
            AllAccountsDashboardModel.dayKey(from: sample(day: $0, hour: 8, balance: 0).timestamp)
        })
    }

    @Test func keepsAnEarlierBaselineForTheFirstOfThirtyDays() {
        let calendar = Calendar.current
        let now = Self.timestamp
        let readings = [(day: -30, balance: 100.0), (-29, 93.0), (0, 90.0)].map { item in
            ColabReading(timestamp: calendar.date(byAdding: .day, value: item.day, to: now)!,
                         balance: item.balance, rate: 0, assignments: 0)
        }
        let days = ColabReading.dailyUsage(readings, now: now, calendar: calendar)
        #expect(days.map(\.units) == [7, 3])
    }

    @Test func roundTripsReadingsInHistoryStore() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = PlanUtilizationHistoryStore(directoryURL: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let reading = try #require(ColabReading.parse(Self.output, timestamp: Self.timestamp))
        #expect(store.loadColab().isEmpty)
        store.saveColab([reading])
        store.save([:])
        #expect(store.loadColab() == [reading])
    }
}
