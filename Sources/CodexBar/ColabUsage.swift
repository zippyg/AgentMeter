import CodexBarCore
import Foundation

struct ColabReading: Codable, Equatable, Sendable {
    let timestamp: Date
    let balance: Double
    let rate: Double
    let assignments: Int

    var freshUntil: Date { self.timestamp.addingTimeInterval(10 * 60) }

    func ageLabel(now: Date, calendar: Calendar = .current) -> String? {
        guard now > self.freshUntil else { return nil }
        return self.asOfLabel(now: now, calendar: calendar)
    }

    func asOfLabel(now: Date, calendar: Calendar = .current) -> String {
        "as of \(UsagePoolViewModel.dateText(self.timestamp, now: now, calendar: calendar))"
    }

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
        let units: Double
    }

    func referenceBalance(in history: [Self]) -> Double {
        let readings = history.sorted { $0.timestamp < $1.timestamp }
        var reference = readings.first?.balance ?? self.balance
        for (previous, reading) in zip(readings, readings.dropFirst()) {
            if reading.balance - previous.balance > 50 {
                reference = reading.balance
            } else {
                reference = max(reference, reading.balance)
            }
        }
        return reference
    }

    static func dailyUsage(_ readings: [Self], now: Date, calendar: Calendar = .current) -> [Day] {
        let firstDay = calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: now)) ?? now
        var days: [Date: Double] = [:]
        var previous: Self?
        for reading in readings.sorted(by: { $0.timestamp < $1.timestamp }) where reading.timestamp <= now {
            defer { previous = reading }
            guard reading.timestamp >= firstDay else { continue }
            let day = calendar.startOfDay(for: reading.timestamp)
            days[day, default: 0] += 0
            guard let previous else { continue }
            let elapsed = reading.timestamp.timeIntervalSince(previous.timestamp)
            guard elapsed > 0 else { continue }
            let drop = previous.balance - reading.balance
            // A grant can hide usage, so use the previous rate to estimate a lower bound.
            let units = drop < 0 ? max(0, previous.rate * (elapsed / 3600)) : drop
            if elapsed <= 30 * 60 {
                days[day, default: 0] += units
                continue
            }
            var start = max(firstDay, previous.timestamp)
            while start < reading.timestamp, let interval = calendar.dateInterval(of: .day, for: start) {
                let end = min(interval.end, reading.timestamp)
                days[interval.start, default: 0] += units * (end.timeIntervalSince(start) / elapsed)
                start = end
            }
        }
        return days.keys.sorted().map { day in
            let date = calendar.dateComponents([.year, .month, .day], from: day)
            let key = FastISO8601Timestamp.formatDayKey(
                year: date.year ?? 1970, month: date.month ?? 1, day: date.day ?? 1)
            return Day(id: key, units: days[day, default: 0])
        }
    }

    static func recording(_ reading: Self, in history: [Self]) -> [Self] {
        let cutoff = reading.timestamp.addingTimeInterval(-35 * 86400)
        var readings = history.filter { $0.timestamp >= cutoff }
        if let last = readings.last, last.balance == reading.balance, last.assignments == reading.assignments,
           (0..<3600).contains(reading.timestamp.timeIntervalSince(last.timestamp))
        {
            return readings
        }
        readings.append(reading)
        return readings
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
    private var modifiedAt = Date.distantPast

    var expiresAt: Date { self.modifiedAt.addingTimeInterval(13 * 3600) }

    enum CodingKeys: String, CodingKey {
        case model, gpu, started, cap
        case balanceStart = "balance_start"
    }

    static func load(from url: URL, for reading: ColabReading, now: Date) -> Self? {
        guard reading.assignments > 0,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date, modified <= now,
              let data = try? Data(contentsOf: url),
              var session = try? JSONDecoder().decode(Self.self, from: data),
              session.started < reading.timestamp.timeIntervalSince1970
        else { return nil }
        session.modifiedAt = modified
        return now <= session.expiresAt ? session : nil
    }

    func summary(for reading: ColabReading, now: Date) -> String? {
        let elapsed = reading.timestamp.timeIntervalSince1970 - self.started
        guard now <= self.expiresAt, reading.assignments > 0, elapsed > 0,
              let minutes = Int(exactly: (elapsed / 60).rounded(.down)),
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

    let status: Status
    let reading: ColabReading?
    let session: ColabSession?
    let days: [ColabReading.Day]
    let referenceBalance: Double?

    init(status: Status = .loading, reading: ColabReading? = nil, session: ColabSession? = nil,
         history: [ColabReading], now: Date)
    {
        self.status = status
        self.reading = reading ?? history.max(by: { $0.timestamp < $1.timestamp })
        self.session = session
        self.days = ColabReading.dailyUsage(history, now: now)
        self.referenceBalance = self.reading?.referenceBalance(in: history)
    }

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
        let historyStore = self.planUtilizationHistoryStore
        let cached = self.colabReadings ?? historyStore.loadColab()
        self.colabReadings = cached
        if self.colabUsage == nil {
            self.colabUsage = ColabUsage(history: cached, now: Date())
        }
        let now = ContinuousClock.now
        guard !self.colabRefreshInFlight,
              self.colabLastAttempt.map({ $0.duration(to: now) >= .seconds(300) }) ?? true
        else { return }
        self.colabLastAttempt = now
        self.colabRefreshInFlight = true
        Task.detached(priority: .utility) { [weak self] in
            let (status, reading) = await ColabUsage.fetch(binary: binary, environment: environment)
            let now = Date()
            let readings = reading.map { ColabReading.recording($0, in: cached) } ?? cached
            if readings != cached { historyStore.saveColab(readings) }
            let session = reading.flatMap {
                ColabSession.load(from: home.appendingPathComponent(".config/colab-model/state.json"), for: $0, now: now)
            }
            let usage = ColabUsage(
                status: status, reading: reading, session: session, history: readings, now: now)
            await self?.finishColabRefresh(usage, readings: readings, binary: binary)
        }
    }

    private func finishColabRefresh(_ usage: ColabUsage, readings: [ColabReading], binary: String) {
        self.colabRefreshInFlight = false
        self.colabReadings = readings
        self.colabUsage = FileManager.default.isExecutableFile(atPath: binary) ? usage : nil
    }
}
