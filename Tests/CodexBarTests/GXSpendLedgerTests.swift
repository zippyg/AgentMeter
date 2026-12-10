import CodexBarCore
import Foundation
import Testing
@testable import CodexBarCLI

struct GXSpendLedgerTests {
    /// 2026-12-06T12:00:00Z
    private static let now = Date(timeIntervalSince1970: 1_796_558_400)

    @Test
    func `filters to the current UTC month across a month boundary`() throws {
        let ledger = """
        {"timestamp": "2026-11-30T23:59:59.999999+00:00", "model": "gemini-4-neon", "estimated_usd": 50.0}
        {"timestamp": "2026-12-01T00:30:00+01:00", "model": "gemini-4-neon", "estimated_usd": 7.0}
        {"timestamp": "2026-12-01T00:00:00.000001+00:00", "model": "gemini-4-neon", "estimated_usd": 1.5}
        {"timestamp": "2026-12-06T08:00:00.123+00:00", "model": "gemini-4-neon", "estimated_usd": 0.25}
        {"timestamp": "2027-01-01T00:00:00Z", "model": "gemini-4-neon", "estimated_usd": 99.0}
        """

        let snapshot = GXSpendLedger.summarize(data: Data(ledger.utf8), monthlyCapUSD: 400, now: Self.now)

        // 00:30 +01:00 on 1 Dec is 23:30 UTC on 30 Nov, so it belongs to November.
        #expect(snapshot.monthCalls == 2)
        #expect(abs(snapshot.monthToDateUSD - 1.75) < 1e-9)
        #expect(snapshot.todayCalls == 1)
        #expect(abs(snapshot.todayUSD - 0.25) < 1e-9)
        #expect(snapshot.skippedLines == 0)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let reset = try #require(snapshot.resetsAt)
        #expect(reset == calendar.date(from: DateComponents(year: 2027, month: 1, day: 1)))
    }

    @Test
    func `skips malformed lines safely`() {
        let ledger = """
        not json at all
        {"timestamp": "2026-12-06T09:00:00+00:00", "estimated_usd": 2.0}
        [1, 2, 3]
        {"model": "gemini-4-neon", "estimated_usd": 3.0}
        {"timestamp": "yesterday", "estimated_usd": 4.0}
        {"timestamp": 12345, "estimated_usd": 5.0}

        {"timestamp": "2026-12-06T10:00:00+00:00", "estimated_usd": 1.0
        """

        let snapshot = GXSpendLedger.summarize(data: Data(ledger.utf8), monthlyCapUSD: 400, now: Self.now)

        #expect(snapshot.monthCalls == 1)
        #expect(abs(snapshot.monthToDateUSD - 2.0) < 1e-9)
        #expect(snapshot.skippedLines == 6)
    }

    @Test
    func `counts unpriced rows without adding to spend`() {
        let ledger = """
        {"timestamp": "2026-12-03T09:00:00+00:00", "estimated_usd": 1.0, "unpriced_models": []}
        {"timestamp": "2026-12-03T09:01:00+00:00", "model": "mystery"}
        {"timestamp": "2026-12-03T09:02:00+00:00", "estimated_usd": null}
        {"timestamp": "2026-12-03T09:03:00+00:00", "estimated_usd": "0.5"}
        {"timestamp": "2026-12-03T09:04:00+00:00", "estimated_usd": -1}
        {"timestamp": "2026-12-03T09:05:00+00:00", "estimated_usd": true}
        {"timestamp": "2026-12-03T09:06:00+00:00", "estimated_usd": 0.5, "unpriced_models": ["gemini-x"]}
        """

        let snapshot = GXSpendLedger.summarize(data: Data(ledger.utf8), monthlyCapUSD: 400, now: Self.now)

        #expect(snapshot.monthCalls == 7)
        #expect(snapshot.monthUnpricedCalls == 6)
        // A priced row that also lists unpriced models still adds its known estimate (as gx.py does).
        #expect(abs(snapshot.monthToDateUSD - 1.5) < 1e-9)
        #expect(snapshot.todayCalls == 0)
        #expect(snapshot.skippedLines == 0)
    }

    @Test
    func `maps cap percent remaining and monthly cost`() throws {
        let ledger = """
        {"timestamp": "2026-12-02T09:00:00+00:00", "estimated_usd": 80.0}
        {"timestamp": "2026-12-06T09:00:00+00:00", "estimated_usd": 20.0}
        {"timestamp": "2026-12-06T10:00:00+00:00"}
        """

        let snapshot = GXSpendLedger.summarize(data: Data(ledger.utf8), monthlyCapUSD: 400, now: Self.now)
        #expect(snapshot.budgetUsedPercent == 25)
        #expect(snapshot.remainingUSD == 300)

        let usage = snapshot.toUsageSnapshot()
        let primary = try #require(usage.primary)
        #expect(primary.usedPercent == 25)
        #expect(primary.resetDescription == "Monthly budget")
        #expect(primary.resetsAt == snapshot.resetsAt)
        let cost = try #require(usage.providerCost)
        #expect(cost.used == 100)
        #expect(cost.limit == 400)
        #expect(cost.currencyCode == "USD")
        #expect(cost.period == "Monthly")
        #expect(usage.secondary?.resetDescription == "Today: $20, 2 calls")
        #expect(usage.identity?.providerID == .gx)
        #expect(usage.identity?.loginMethod == "$100 spent, $300 left of $400 this month (3 calls, 1 unpriced)")

        let over = GXSpendLedger.summarize(data: Data(ledger.utf8), monthlyCapUSD: 50, now: Self.now)
        #expect(over.budgetUsedPercent == 100)
        #expect(over.remainingUSD == 0)
    }

    @Test
    func `CLI selects gx and displays spend and call counts`() {
        let ledger = """
        {"timestamp": "2026-12-06T09:00:00Z", "estimated_usd": 25.0}
        {"timestamp": "2026-12-06T10:00:00Z"}
        """
        let snapshot = GXSpendLedger.summarize(data: Data(ledger.utf8), monthlyCapUSD: 100, now: Self.now)

        #expect(ProviderSelection(argument: "gx")?.asList == [.gx])
        let output = CLIRenderer.renderText(
            provider: .gx,
            snapshot: snapshot.toUsageSnapshot(),
            credits: nil,
            context: RenderContext(header: "Gemini API (gx)", status: nil, useColor: false, resetStyle: .absolute))
        #expect(output.contains("Today: $25, 2 calls"))
        #expect(output.contains("$25 spent, $75 left of $100 this month (2 calls, 1 unpriced)"))
        #expect(!output.contains("Resets Today"))
        #expect(!output.contains("Plan:"))
    }

    @Test
    func `reads cap from environment with default 400`() {
        #expect(GXSpendLedger.monthlyCapUSD(environment: [:]) == 400)
        #expect(GXSpendLedger.monthlyCapUSD(environment: ["GX_MONTHLY_CAP_USD": "120.5"]) == 120.5)
        #expect(GXSpendLedger.monthlyCapUSD(environment: ["GX_MONTHLY_CAP_USD": "lots"]) == 400)
        #expect(GXSpendLedger.monthlyCapUSD(environment: ["GX_MONTHLY_CAP_USD": "-5"]) == 400)
    }

    @Test
    func `missing ledger file is unavailable`() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("gx-ledger-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = ["HOME": home.path]
        let url = GXSpendLedger.ledgerURL(environment: environment)

        #expect(url.path.hasSuffix(".claude/agent-logs/gx-spend.jsonl"))
        #expect(GXSpendLedger.isAvailable(environment: environment) == false)
        #expect(throws: GXUsageError.ledgerMissing(url.path)) {
            try GXSpendLedger.summarize(ledgerURL: url, monthlyCapUSD: 400, now: Self.now)
        }

        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Data("{\"timestamp\": \"2026-12-06T01:00:00+00:00\", \"estimated_usd\": 0.5}\n".utf8).write(to: url)

        #expect(GXSpendLedger.isAvailable(environment: environment))
        let snapshot = try GXSpendLedger.summarize(ledgerURL: url, monthlyCapUSD: 400, now: Self.now)
        #expect(snapshot.monthCalls == 1)
        #expect(snapshot.todayCalls == 1)
    }

    @Test
    func `treats any non-empty unpriced_models list as unpriced and reads real ledger rows`() {
        let ledger = """
        {"timestamp": "2026-12-06T09:00:00+00:00", "label": "a", "model": "gemini-4-neon", "estimated_usd": 0.01, "unpriced_models": [1]}
        {"timestamp": "2026-12-06T21:59:01.123456+00:00", "label": "gx-ping", "model": "gemini-4-neon", "exit_code": 0, "input_tokens": 4112, "output_tokens": 2, "estimated_usd": 0.0137, "unpriced_models": []}
        """

        let snapshot = GXSpendLedger.summarize(data: Data(ledger.utf8), monthlyCapUSD: 400, now: Self.now)

        #expect(snapshot.monthCalls == 2)
        #expect(snapshot.monthUnpricedCalls == 1)
        #expect(abs(snapshot.monthToDateUSD - 0.0237) < 1e-9)
        #expect(snapshot.skippedLines == 0)
    }

    @Test
    func `incremental ledger parser handles appends, partial last line, truncation, overwrite, and inode rotation`() throws {
        let base: URL = if let tmp = ProcessInfo.processInfo.environment["TMPDIR"], !tmp.isEmpty {
            URL(fileURLWithPath: tmp, isDirectory: true)
        } else {
            FileManager.default.temporaryDirectory
        }
        let dir = base.appendingPathComponent("gx-inc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("gx-spend.jsonl")
        let line1 = #"{"timestamp":"2026-12-06T09:00:00Z","model":"gemini-4-neon","input_tokens":100,"output_tokens":20,"estimated_usd":1.0}"# + "\n"
        let line2Prefix = #"{"timestamp":"2026-12-06T09:05:00Z","model":"gemini-4-neon","input_tokens":200,"#
        let line2Suffix = #""output_tokens":40,"estimated_usd":2.5}"# + "\n"
        let line3 = #"{"timestamp":"2026-12-06T09:10:00Z","model":"gemini-4-neon","input_tokens":300,"output_tokens":60,"estimated_usd":4.0}"# + "\n"

        // 1. Initial write with one complete line + a partial trailing line (no newline).
        try Data((line1 + line2Prefix).utf8).write(to: url)
        let s1 = try GXSpendLedger.summarize(ledgerURL: url, monthlyCapUSD: 400, now: Self.now)
        #expect(s1.monthCalls == 1)
        #expect(abs(s1.monthToDateUSD - 1.0) < 1e-9)
        #expect(s1.skippedLines == 1) // partial trailing line is invalid JSON until completed

        // 2. Append the rest of line 2 + line 3 (incremental append must complete line 2 without double-counting line 1).
        let appendHandle = try FileHandle(forWritingTo: url)
        try appendHandle.seekToEnd()
        try appendHandle.write(contentsOf: Data((line2Suffix + line3).utf8))
        try appendHandle.close()

        let s2 = try GXSpendLedger.summarize(ledgerURL: url, monthlyCapUSD: 400, now: Self.now)
        #expect(s2.monthCalls == 3)
        #expect(abs(s2.monthToDateUSD - 7.5) < 1e-9)
        #expect(s2.skippedLines == 0)
        let a2 = try GXSpendLedger.analytics(ledgerURL: url, now: Self.now)
        #expect(a2.tokens.sessionTokens == 720)

        // 3. Truncate back to just line 1.
        let truncHandle = try FileHandle(forWritingTo: url)
        try truncHandle.truncate(atOffset: UInt64(line1.utf8.count))
        try truncHandle.close()

        let s3 = try GXSpendLedger.summarize(ledgerURL: url, monthlyCapUSD: 400, now: Self.now)
        #expect(s3.monthCalls == 1)
        #expect(abs(s3.monthToDateUSD - 1.0) < 1e-9)

        // 4. Overwrite in place with larger content that differs from line 1 (anchor mismatch).
        let replacement = #"{"timestamp":"2026-12-06T10:00:00Z","model":"gemini-4-neon","input_tokens":500,"output_tokens":50,"estimated_usd":10.0}"# + "\n"
            + #"{"timestamp":"2026-12-06T10:01:00Z","model":"gemini-4-neon","input_tokens":500,"output_tokens":50,"estimated_usd":15.0}"# + "\n"
        try Data(replacement.utf8).write(to: url)

        let s4 = try GXSpendLedger.summarize(ledgerURL: url, monthlyCapUSD: 400, now: Self.now)
        #expect(s4.monthCalls == 2)
        #expect(abs(s4.monthToDateUSD - 25.0) < 1e-9)

        // 5. Rotate file (unlink + new inode at the same path with larger size).
        try FileManager.default.removeItem(at: url)
        let rotated = #"{"timestamp":"2026-12-06T11:00:00Z","model":"gemini-4-neon","input_tokens":10,"output_tokens":5,"estimated_usd":0.5}"# + "\n"
            + #"{"timestamp":"2026-12-06T11:01:00Z","model":"gemini-4-neon","input_tokens":10,"output_tokens":5,"estimated_usd":0.5}"# + "\n"
            + #"{"timestamp":"2026-12-06T11:02:00Z","model":"gemini-4-neon","input_tokens":10,"output_tokens":5,"estimated_usd":0.5}"# + "\n"
        try Data(rotated.utf8).write(to: url)

        let s5 = try GXSpendLedger.summarize(ledgerURL: url, monthlyCapUSD: 400, now: Self.now)
        #expect(s5.monthCalls == 3)
        #expect(abs(s5.monthToDateUSD - 1.5) < 1e-9)
    }

    @Test
    func `incremental ledger detects in-place edit that preserves inode size and trailing 64 bytes`() throws {
        let base: URL = if let tmp = ProcessInfo.processInfo.environment["TMPDIR"], !tmp.isEmpty {
            URL(fileURLWithPath: tmp, isDirectory: true)
        } else {
            FileManager.default.temporaryDirectory
        }
        let dir = base.appendingPathComponent("gx-inplace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let row1Old = #"{"timestamp":"2026-12-06T09:00:00Z","model":"gemini-4-neon","input_tokens":100,"output_tokens":20,"estimated_usd":1.0}"# + "\n"
        let row1New = #"{"timestamp":"2026-12-06T09:00:00Z","model":"gemini-4-neon","input_tokens":100,"output_tokens":20,"estimated_usd":9.0}"# + "\n"
        let row2 = #"{"timestamp":"2026-12-06T09:05:00Z","model":"gemini-4-neon","input_tokens":200,"output_tokens":40,"estimated_usd":2.0}"# + "\n"
        let row3 = #"{"timestamp":"2026-12-06T09:10:00Z","model":"gemini-4-neon","input_tokens":300,"output_tokens":60,"estimated_usd":4.0}"# + "\n"
        #expect(row1Old.utf8.count == row1New.utf8.count)
        #expect(row2.utf8.count > 64)

        // Case A: in-place edit keeping inode, file size, and trailing 64 bytes.
        let urlA = dir.appendingPathComponent("spend-a.jsonl")
        try Data((row1Old + row2).utf8).write(to: urlA)
        let warmA1 = try GXSpendLedger.summarize(ledgerURL: urlA, monthlyCapUSD: 400, now: Self.now)
        #expect(abs(warmA1.monthToDateUSD - 3.0) < 1e-9)

        let handleA = try FileHandle(forWritingTo: urlA)
        try handleA.seek(toOffset: 0)
        try handleA.write(contentsOf: Data(row1New.utf8))
        try handleA.close()
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(2)],
            ofItemAtPath: urlA.path)

        let warmA2 = try GXSpendLedger.summarize(ledgerURL: urlA, monthlyCapUSD: 400, now: Self.now)
        #expect(abs(warmA2.monthToDateUSD - 11.0) < 1e-9)

        // Case B: in-place edit of row 1 combined with an append that preserves row 2's trailing 64 bytes.
        let urlB = dir.appendingPathComponent("spend-b.jsonl")
        try Data((row1Old + row2).utf8).write(to: urlB)
        let warmB1 = try GXSpendLedger.summarize(ledgerURL: urlB, monthlyCapUSD: 400, now: Self.now)
        #expect(abs(warmB1.monthToDateUSD - 3.0) < 1e-9)

        let handleB = try FileHandle(forWritingTo: urlB)
        try handleB.seek(toOffset: 0)
        try handleB.write(contentsOf: Data(row1New.utf8))
        try handleB.seekToEnd()
        try handleB.write(contentsOf: Data(row3.utf8))
        try handleB.close()
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(4)],
            ofItemAtPath: urlB.path)

        let warmB2 = try GXSpendLedger.summarize(ledgerURL: urlB, monthlyCapUSD: 400, now: Self.now)
        #expect(abs(warmB2.monthToDateUSD - 15.0) < 1e-9)
    }

    @Test
    func `ledger and lane integer decoders handle Int64 boundary values without trapping`() throws {
        let spendLedger = """
        {"timestamp":"2026-12-06T09:00:00Z","model":"gemini-4-neon","input_tokens":9223372036854775807,"estimated_usd":1.0}
        {"timestamp":"2026-12-06T09:01:00Z","model":"gemini-4-neon","input_tokens":9223372036854775808,"estimated_usd":2.0}
        """
        let snapshot = GXSpendLedger.summarize(data: Data(spendLedger.utf8), monthlyCapUSD: 400, now: Self.now)
        #expect(snapshot.monthCalls == 1)
        #expect(abs(snapshot.monthToDateUSD - 1.0) < 1e-9)
        #expect(snapshot.skippedLines == 1)

        let base: URL = if let tmp = ProcessInfo.processInfo.environment["TMPDIR"], !tmp.isEmpty {
            URL(fileURLWithPath: tmp, isDirectory: true)
        } else {
            FileManager.default.temporaryDirectory
        }
        let dir = base.appendingPathComponent("gx-int64-bounds-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let laneURL = dir.appendingPathComponent("gx-rw.jsonl")
        let laneLedger = """
        {"end":"2026-12-06T09:00:00Z","exit":9223372036854775807}
        {"end":"2026-12-06T09:01:00Z","exit":-9223372036854775808}
        {"end":"2026-12-06T09:02:00Z","exit":9223372036854775808}
        {"end":"2026-12-06T09:03:00Z","exit":0}
        """
        try Data(laneLedger.utf8).write(to: laneURL)

        let analytics = try GXSpendLedger.analytics(
            ledgerURL: dir.appendingPathComponent("missing-spend.jsonl"),
            laneURL: laneURL,
            now: Self.now)
        #expect(analytics.history.skippedLaneLines == 1)
        let today = try #require(analytics.history.daily.first)
        #expect(today.completedLanes == 3)
        #expect(today.successfulLanes == 1)
    }

    @Test
    func `fast timestamp truncates sub-second precision and GX rows keep ISO8601 fallback for 24h midnight`() throws {
        // 2026-10-24T22:59:59.999999999Z is 23:59:59.999999999 BST (24 October in Europe/London).
        // Must truncate, never round up to 2026-10-25 00:00:00 BST (epoch 1792882800).
        let epoch = try #require(FastISO8601Timestamp.parseEpochSeconds("2026-10-24T22:59:59.999999999Z"))
        #expect(epoch < 1_792_882_800.0)
        var london = Calendar(identifier: .gregorian)
        london.timeZone = try #require(TimeZone(identifier: "Europe/London"))
        var dayCache = LocalDayKeyCache(calendar: london)
        #expect(dayCache.dayKey(forEpochSeconds: epoch) == "2026-10-24")

        // 2026-12-10T24:00:00Z is accepted by ISO8601DateFormatter (2026-12-11T00:00:00Z);
        // GX spend and lane readers must fall back instead of skipping it.
        let dec11 = try #require(ISO8601DateFormatter().date(from: "2026-12-11T12:00:00Z"))
        let spendRow = #"{"timestamp":"2026-12-10T24:00:00Z","model":"gemini-4-neon","input_tokens":10,"output_tokens":5,"estimated_usd":0.25}"# + "\n"
        let snapshot = GXSpendLedger.summarize(data: Data(spendRow.utf8), monthlyCapUSD: 400, now: dec11)
        #expect(snapshot.skippedLines == 0)
        #expect(snapshot.monthCalls == 1)
        #expect(snapshot.todayCalls == 1)
        #expect(abs(snapshot.monthToDateUSD - 0.25) < 1e-9)

        let base: URL = if let tmp = ProcessInfo.processInfo.environment["TMPDIR"], !tmp.isEmpty {
            URL(fileURLWithPath: tmp, isDirectory: true)
        } else {
            FileManager.default.temporaryDirectory
        }
        let dir = base.appendingPathComponent("gx-iso24-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let laneURL = dir.appendingPathComponent("gx-rw.jsonl")
        try Data((#"{"end":"2026-12-10T24:00:00Z","exit":0}"# + "\n").utf8).write(to: laneURL)
        let analytics = try GXSpendLedger.analytics(
            ledgerURL: dir.appendingPathComponent("missing-spend.jsonl"),
            laneURL: laneURL,
            now: dec11)
        #expect(analytics.history.skippedLaneLines == 0)
        let day = try #require(analytics.history.daily.first)
        #expect(day.completedLanes == 1)
        #expect(day.successfulLanes == 1)
    }
}
