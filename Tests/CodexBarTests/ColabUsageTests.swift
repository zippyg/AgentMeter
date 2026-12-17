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

    @Test func longGapsSpreadDropsByTimeAcrossCalendarDays() throws {
        let calendar = Self.utcCalendar
        let start = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 18)))
        let readings = [
            ColabReading(timestamp: start, balance: 200, rate: 0, assignments: 0),
            ColabReading(timestamp: start.addingTimeInterval(40 * 3600), balance: 160, rate: 0, assignments: 0),
            ColabReading(timestamp: start.addingTimeInterval(42 * 3600), balance: 0, rate: 0, assignments: 0),
        ]
        let now = start.addingTimeInterval(41 * 3600)
        let days = ColabReading.dailyUsage(readings.reversed(), now: now, calendar: calendar)
        #expect(days.map(\.id) == ["2026-12-01", "2026-12-02", "2026-12-03"])
        #expect(days.map(\.units) == [6, 24, 10])
    }

    @Test func thirtyMinuteGapStillCreditsTheLaterReadingDay() throws {
        let calendar = Self.utcCalendar
        let midnight = calendar.startOfDay(for: Self.timestamp)
        let first = ColabReading(timestamp: midnight.addingTimeInterval(-900), balance: 100, rate: 0, assignments: 0)
        let last = ColabReading(timestamp: midnight.addingTimeInterval(900), balance: 92, rate: 0, assignments: 0)
        #expect(ColabReading.dailyUsage([first, last], now: last.timestamp, calendar: calendar).map(\.units) == [0, 8])
        let later = ColabReading(timestamp: midnight.addingTimeInterval(901), balance: 92, rate: 0, assignments: 0)
        let split = ColabReading.dailyUsage([first, later], now: later.timestamp, calendar: calendar)
        try #require(split.count == 2)
        #expect(split[0].units > 0)
        #expect(split[1].units > split[0].units)
    }

    @Test func clipsLongGapToTheThirtyDayWindow() {
        let calendar = Self.utcCalendar
        let now = calendar.startOfDay(for: Self.timestamp).addingTimeInterval(12 * 3600)
        let readings = [
            ColabReading(timestamp: now.addingTimeInterval(-30 * 86400), balance: 100, rate: 0, assignments: 0),
            ColabReading(timestamp: now.addingTimeInterval(-29 * 86400), balance: 92, rate: 0, assignments: 0),
        ]
        let days = ColabReading.dailyUsage(readings, now: now, calendar: calendar)
        #expect(days.map(\.units) == [4])
    }

    @Test(arguments: [8.0, 0.0, -8.0])
    func grantUsesThePreviousRateAsALowerBound(rate: Double) {
        let calendar = Self.utcCalendar
        let midnight = calendar.startOfDay(for: Self.timestamp)
        let first = ColabReading(timestamp: midnight.addingTimeInterval(-3600), balance: 100, rate: rate, assignments: 1)
        let last = ColabReading(timestamp: midnight.addingTimeInterval(3 * 3600), balance: 200, rate: 2, assignments: 1)
        let days = ColabReading.dailyUsage([first, last], now: last.timestamp, calendar: calendar)
        #expect(days.map(\.units) == [max(0, rate), max(0, rate * 3)])
    }

    @Test func samplingSkipsUnchangedReadingsForAnHourAndKeepsTheRetentionCap() {
        func reading(after seconds: TimeInterval, balance: Double = 100, rate: Double = 0,
                     assignments: Int = 0) -> ColabReading
        {
            ColabReading(timestamp: Self.timestamp.addingTimeInterval(seconds), balance: balance,
                         rate: rate, assignments: assignments)
        }
        let stored = reading(after: 0)
        let unchanged = reading(after: 3599, rate: 5)
        let hourly = reading(after: 3600)
        let spent = reading(after: 60, balance: 99)
        let running = reading(after: 60, assignments: 1)
        #expect(ColabReading.recording(stored, in: []) == [stored])
        #expect(ColabReading.recording(unchanged, in: [stored]) == [stored])
        #expect(ColabReading.recording(hourly, in: [stored]) == [stored, hourly])
        #expect(ColabReading.recording(spent, in: [stored]) == [stored, spent])
        #expect(ColabReading.recording(running, in: [stored]) == [stored, running])
        let expired = reading(after: 3599 - 35 * 86400 - 1)
        let oldest = reading(after: 3599 - 35 * 86400)
        #expect(ColabReading.recording(unchanged, in: [expired, oldest, stored]) == [oldest, stored])
    }

    @Test func referenceBalanceTracksThePeakSinceTheLastTopUp() throws {
        func reference(for balances: [Double]) throws -> Double {
            let readings = balances.enumerated().map { index, balance in
                ColabReading(timestamp: Self.timestamp.addingTimeInterval(Double(index) * 300),
                             balance: balance, rate: 0, assignments: 0)
            }
            let current = try #require(readings.last)
            return current.referenceBalance(in: readings.count == 1 ? [] : readings.reversed())
        }
        #expect(try reference(for: [2499.56]) == 2499.56)
        #expect(try reference(for: [2500, 2499.56, 2450]) == 2500)
        #expect(try reference(for: [2500, 2300, 2350, 2340]) == 2500)
        #expect(try reference(for: [2500, 2300, 2351, 2360, 2340]) == 2360)
    }

    @Test func readingAgeUsesTheTimestampAndTheTenMinuteCutoff() throws {
        let calendar = Self.utcCalendar
        let timestamp = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 12, minute: 25)))
        let reading = ColabReading(timestamp: timestamp, balance: 100, rate: 5, assignments: 1)
        #expect(reading.ageLabel(now: timestamp.addingTimeInterval(600), calendar: calendar) == nil)
        #expect(reading.ageLabel(now: timestamp.addingTimeInterval(601), calendar: calendar) == "as of 12:25")
    }

    @Test func sessionFileMustBeRecentAndStartedBeforeAnActiveReading() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let timestamp = Self.timestamp
        let active = ColabReading(timestamp: timestamp, balance: 98, rate: 5, assignments: 1)
        let idle = ColabReading(timestamp: timestamp, balance: 98, rate: 0, assignments: 0)
        func writeState(started: Date, modified: Date) throws {
            try Data("""
            {"model":"Qwen","gpu":"G4","started":\(started.timeIntervalSince1970),"balance_start":100,"cap":40}
            """.utf8).write(to: url)
            try manager.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        let started = timestamp.addingTimeInterval(-120)
        try writeState(started: started, modified: timestamp.addingTimeInterval(-13 * 3600))
        let session = ColabSession.load(from: url, for: active, now: timestamp)
        #expect(session?.summary(for: active, now: timestamp) == "Qwen on G4 · 2 min · 2 of 40 units cap")
        #expect(session?.summary(for: active, now: timestamp.addingTimeInterval(1)) == nil)
        #expect(ColabSession.load(from: url, for: idle, now: timestamp) == nil)
        #expect(ColabSession.load(from: url, for: active, now: timestamp.addingTimeInterval(1)) == nil)
        try writeState(started: timestamp, modified: timestamp)
        #expect(ColabSession.load(from: url, for: active, now: timestamp) == nil)
        try writeState(started: timestamp.addingTimeInterval(1), modified: timestamp)
        #expect(ColabSession.load(from: url, for: active, now: timestamp) == nil)
    }

    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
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
