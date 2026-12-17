import CodexBarCore
import Foundation

struct ColabReading: Codable, Equatable, Sendable {
    let timestamp: Date
    let balance: Double
    let rate: Double
    let assignments: Int

    static func parse(_ output: String, timestamp: Date) -> Self? {
        let lines = output.split(whereSeparator: \.isNewline)
        func value(after prefix: String, before suffix: String = "") -> Substring? {
            let matches = lines.filter { $0.hasPrefix(prefix) }
            guard matches.count == 1, let line = matches.first,
                  suffix.isEmpty || line.hasSuffix(suffix),
                  line.count > prefix.count + suffix.count
            else { return nil }
            return line.dropFirst(prefix.count).dropLast(suffix.count)
        }
        func number(_ text: Substring?) -> Double? {
            guard let text,
                  text.wholeMatch(of: /(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+)(?:\.[0-9]+)?/) != nil,
                  let value = Double(text.replacingOccurrences(of: ",", with: "")), value.isFinite
            else { return nil }
            return value
        }
        guard let balance = number(value(after: "Current balance: ", before: " compute units")),
              let rate = number(value(after: "Usage rate: ", before: "/hr")),
              let count = number(value(after: "Active assignments: ")),
              let assignments = Int(exactly: count)
        else { return nil }
        return Self(timestamp: timestamp, balance: balance, rate: rate, assignments: assignments)
    }

    struct Day: Equatable, Sendable {
        let id: String
        var units: Double
    }

    static func dailyUsage(_ readings: [Self], now: Date, calendar: Calendar = .current) -> [Day] {
        let firstDay = calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: now)) ?? now
        var days: [Day] = []
        var previous: Self?
        for reading in readings.sorted(by: { $0.timestamp < $1.timestamp }) where reading.timestamp <= now {
            defer { previous = reading }
            guard reading.timestamp >= firstDay else { continue }
            let date = calendar.dateComponents([.year, .month, .day], from: reading.timestamp)
            let key = FastISO8601Timestamp.formatDayKey(
                year: date.year ?? 1970, month: date.month ?? 1, day: date.day ?? 1)
            if days.last?.id != key { days.append(Day(id: key, units: 0)) }
            // A positive change adds units. Only observed drops contribute to usage.
            if let previous {
                days[days.count - 1].units += max(0, previous.balance - reading.balance)
            }
        }
        return days
    }

    static func units(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)))
    }
}

struct ColabSession: Decodable, Equatable, Sendable {
    let model: String
    let gpu: String
    let started: TimeInterval
    let balanceStart: Double
    let cap: Double

    enum CodingKeys: String, CodingKey {
        case model, gpu, started, cap
        case balanceStart = "balance_start"
    }

    func summary(for reading: ColabReading) -> String? {
        let elapsed = reading.timestamp.timeIntervalSince1970 - self.started
        guard elapsed >= 0, let minutes = Int(exactly: (elapsed / 60).rounded(.down)),
              !self.model.isEmpty, !self.gpu.isEmpty, self.cap > 0, self.balanceStart >= 0
        else { return nil }
        let used = ColabReading.units(max(0, self.balanceStart - reading.balance))
        return "\(self.model) on \(self.gpu) · \(minutes) min · \(used) of \(ColabReading.units(self.cap)) units cap"
    }
}

struct ColabUsage: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case loading, current, unavailable, notSignedIn

        var message: String? {
            switch self {
            case .loading: "Reading Colab usage…"
            case .current: nil
            case .unavailable: "Colab usage unavailable"
            case .notSignedIn: "Not signed in to Colab"
            }
        }
    }

    var status: Status = .loading
    var reading: ColabReading?
    var session: ColabSession?
    var days: [ColabReading.Day] = []

    static func fetch(binary: String, environment: [String: String]) async -> (Status, ColabReading?) {
        do {
            let result = try await SubprocessRunner.run(
                binary: binary, arguments: ["usage"], environment: environment, timeout: 30,
                standardInput: FileHandle.nullDevice, label: "colab-usage")
            guard let reading = ColabReading.parse(result.stdout, timestamp: Date()) else { return (.unavailable, nil) }
            return (.current, reading)
        } catch let SubprocessRunnerError.nonZeroExit(_, stderr) {
            let message = stderr.lowercased()
            let authMessages = ["authorization", "authorize", "unauthorized", "not signed in", "unauthenticated",
                                "authentication credentials", "invalid_grant"]
            return (authMessages.contains(where: message.contains) ? .notSignedIn : .unavailable, nil)
        } catch {
            return (.unavailable, nil)
        }
    }
}

@MainActor
extension UsageStore {
    func scheduleColabRefresh() {
        guard !SettingsStore.isRunningTests, self.sessionIsActive, self.geminiEnabled else { return }
        let environment = self.environmentBase
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        let binary = home.appendingPathComponent(".local/bin/colab").path
        guard FileManager.default.isExecutableFile(atPath: binary) else {
            self.colabUsage = nil
            return
        }
        if self.colabUsage == nil { self.colabUsage = ColabUsage() }
        let now = ContinuousClock.now
        guard !self.colabRefreshInFlight,
              self.colabLastAttempt.map({ $0.duration(to: now) >= .seconds(300) }) ?? true
        else { return }
        self.colabLastAttempt = now
        self.colabRefreshInFlight = true
        let historyStore = self.planUtilizationHistoryStore
        let cached = self.colabReadings
        Task.detached(priority: .utility) { [weak self] in
            var readings = cached ?? historyStore.loadColab()
            let (status, reading) = await ColabUsage.fetch(binary: binary, environment: environment)
            let now = Date()
            var session: ColabSession?
            if let reading {
                let cutoff = now.addingTimeInterval(-35 * 86400)
                readings.removeAll { $0.timestamp < cutoff }
                readings.append(reading)
                historyStore.saveColab(readings)
                if reading.assignments > 0,
                   let data = try? Data(contentsOf: home.appendingPathComponent(".config/colab-model/state.json"))
                {
                    session = try? JSONDecoder().decode(ColabSession.self, from: data)
                }
            }
            let latest = reading ?? readings.max(by: { $0.timestamp < $1.timestamp })
            let usage = ColabUsage(
                status: status, reading: latest, session: session,
                days: ColabReading.dailyUsage(readings, now: now))
            await self?.finishColabRefresh(usage, readings: readings, binary: binary)
        }
    }

    private func finishColabRefresh(_ usage: ColabUsage, readings: [ColabReading], binary: String) {
        self.colabRefreshInFlight = false
        self.colabReadings = readings
        self.colabUsage = FileManager.default.isExecutableFile(atPath: binary) ? usage : nil
    }
}
