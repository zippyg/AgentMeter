import AppKit
import CodexBarCore
import SwiftUI
import Testing
@testable import AgentMeter

@MainActor
struct UsagePoolPresentationAcceptanceTests {
    @Test func popoverSourcesContainNoBannedPresentationPhrases() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let files = [
            "UsagePoolPopoverView.swift", "UsagePoolAccountRowView.swift", "UsagePoolPaceGauge.swift",
            "UsagePoolViewModel.swift", "UsagePoolFleet.swift", "UsagePoolPresentation.swift", "AllAccountsUsageCard.swift",
            "ClaudeAccountCard.swift",
        ]
        let banned = ["vs pace", "pts", "points ahead", "where you should be", "left out", "most room"]
        for file in files {
            let source = try String(contentsOf: root.appendingPathComponent("Sources/CodexBar/" + file), encoding: .utf8)
            for line in source.components(separatedBy: .newlines) {
                let code = String(line.components(separatedBy: "//").first ?? "")
                guard code.contains("\"") else { continue }
                for phrase in banned {
                    #expect(!code.localizedCaseInsensitiveContains(phrase), "\(file): \(phrase)")
                }
            }
        }
    }

    @Test func resetCellsShowAbsoluteAndRelativeTimes() throws {
        let iso = ISO8601DateFormatter()
        let now = try #require(iso.date(from: "2026-11-07T12:00:00Z"))
        let passed = try #require(iso.date(from: "2026-11-06T20:59:00Z"))
        let future = try #require(iso.date(from: "2026-11-08T02:00:00Z"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))

        func window(reset: Date?, stale: Bool, measuredAt: Date? = nil) -> UsagePoolAccountRow.Window {
            let rate = RateWindow(usedPercent: 95, windowMinutes: 10080, resetsAt: reset, resetDescription: nil)
            return UsagePoolFleet.window("Fable", rate, stale: stale, measuredAt: measuredAt, now: now)
        }
        let reset = window(reset: passed, stale: true)
        #expect(reset.awaitingRead)
        #expect(reset.usedPercent == 95)
        #expect(reset.displayedPercent == 0)
        #expect(UsagePoolAccountRowView.topUp(reset, now: now, calendar: calendar) == "Reset yesterday 20:59")
        #expect(UsagePoolFleet.relativeText(passed, now: now) == "15h 1m ago")
        #expect(UsagePoolAccountRowView.readingNote(reset, measuredAt: nil, now: now) == "Estimated")

        let measured = now.addingTimeInterval(-21 * 3600)
        let stale = window(reset: future, stale: true)
        #expect(!stale.awaitingRead)
        #expect(stale.displayedPercent == 95)
        #expect(UsagePoolAccountRowView.topUp(stale, now: now, calendar: calendar) == "Resets Sun 02:00")
        #expect(UsagePoolFleet.relativeText(future, now: now) == "in 14h 0m")
        #expect(UsagePoolAccountRowView.readingNote(stale, measuredAt: measured, now: now) == "as of 21h ago")
        #expect(UsagePoolAccountRowView.lastRead(measured, now: now, calendar: calendar) == "last read 21h ago (15:00)")

        #expect(window(reset: now, stale: false).awaitingRead)
        #expect(UsagePoolFleet.relativeText(now, now: now) == "now")

        let live = window(reset: future, stale: false)
        #expect(!live.isStale)
        #expect(UsagePoolAccountRowView.readingNote(live, measuredAt: now, now: now) == nil)

        let unknown = window(reset: nil, stale: true)
        #expect(unknown.displayedPercent == 95)
        #expect(UsagePoolAccountRowView.topUp(unknown, now: now) == "Reset time unknown")
        #expect(UsagePoolAccountRowView.readingNote(unknown, measuredAt: nil, now: now) == "Last known reading")
        #expect(UsagePoolAccountRowView.lastRead(nil, now: now) == "last read unavailable")

        let expired = window(reset: nil, stale: true, measuredAt: now.addingTimeInterval(-8 * 86400))
        #expect(UsagePoolAccountRowView.topUp(expired, now: now) == "Reset since last read")
        #expect(UsagePoolAccountRowView.readingNote(expired, measuredAt: nil, now: now) == "Estimated")
    }

    @Test func fableCapAloneDoesNotMarkTheLoginUsedUp() {
        let now = UsagePoolPopoverTests.date("2026-12-01T12:42:00Z")
        let account = UsagePoolForecast.Account(
            id: "claude:cswap:3", displayName: "Work-3",
            weekly: UsagePoolPopoverTests.window(40, "2026-12-03T02:00:00Z"),
            session: UsagePoolPopoverTests.window(20, "2026-12-01T15:00:00Z", minutes: 300),
            measuredAt: now, isCurrentLogin: true)
        var row = UsagePoolFleet.row(account, name: "Work-3", now: now)
        let fable = UsagePoolAccountRow.Window(title: "Fable", usedPercent: 100, isStale: false, steadyPercent: nil,
                                               pacePoints: nil, topUp: now.addingTimeInterval(86400), awaitingRead: false)
        row = UsagePoolAccountRow(id: row.id, name: row.name, status: row.status, readingStatus: row.readingStatus,
                                  measuredAt: row.measuredAt, isActiveLogin: row.isActiveLogin,
                                  isCurrentWork: row.isCurrentWork, session: row.session, weekly: row.weekly,
                                  scoped: [fable], headroom: row.headroom)
        #expect(ClaudeAccountCard(row: row, tint: .orange, now: now).group == .usable)
    }

    @Test func claudeHeaderDistinguishesFreshnessFromAccountRole() {
        let now = UsagePoolPopoverTests.date("2026-12-01T12:42:00Z")
        func card(_ age: TimeInterval, active: Bool, failure: ClaudeSwapUsage.ReadFailure? = nil) -> ClaudeAccountCard {
            var account = UsagePoolForecast.Account(
                id: "claude:cswap:3", displayName: "Work-3",
                weekly: UsagePoolPopoverTests.window(49, "2026-12-03T02:00:00Z"),
                measuredAt: now.addingTimeInterval(-age), isCurrentLogin: active)
            account.claudeReadFailure = failure
            return ClaudeAccountCard(row: UsagePoolFleet.row(account, name: account.displayName, now: now),
                                     tint: .orange, now: now)
        }
        let idle = card(120, active: false)
        #expect(!idle.row.isActiveLogin)
        #expect(idle.freshness.label == "live")
        #expect(idle.freshness.help == "Live reading 2m ago")
        #expect(idle.freshness.tone == .green)

        let stale = card(7200, active: true)
        #expect(stale.row.isActiveLogin)
        #expect(stale.freshness.tone == .amber)
        #expect(stale.freshness.help == "Last read 2h ago, estimated")
        #expect(card(601, active: true).freshness.tone == .amber)
        #expect(card(600, active: true).freshness.tone == .green)
        #expect(card(60, active: false, failure: .noSeat).freshness.help == "No seat")
        let limited = card(120, active: true, failure: .rateLimited)
        #expect(limited.freshness.tone == .amber)
        #expect(limited.group == .usable)
        #expect(!limited.freshnessText.hasPrefix("live"))
        let signIn = card(3600, active: false, failure: .signInNeeded)
        #expect(signIn.group == .unreadable)
        #expect(signIn.lastSeenText?.contains("resets") == true)
        #expect(card(60, active: false, failure: .noSeat).freshness.tone == .grey)
        #expect(card(60, active: false, failure: .signInNeeded).freshness.tone == .grey)
        #expect(card(720, active: false, failure: .rateLimited).freshness.tone == .amber)
    }

    @Test func claudeStatusLineFreshnessUsesAccountIdentityAndNewestValidReading() throws {
        let now = UsagePoolPopoverTests.date("2026-12-01T12:42:00Z")
        // SHA-256 of Python's casefolded email, a NUL byte and the exact organization UUID.
        let expectedDigest: [UInt8] = [
            0xef, 0x7c, 0x9c, 0x87, 0xaa, 0xbf, 0x8a, 0xfa,
            0x0a, 0x12, 0xce, 0xf3, 0x80, 0xac, 0x03, 0xaa,
            0xad, 0x97, 0x41, 0x13, 0xd6, 0xda, 0xee, 0xbb,
            0x1d, 0x6c, 0x94, 0x00, 0xcb, 0x85, 0xae, 0xa4,
        ]
        let key = expectedDigest.map { String(format: "%02x", $0) }.joined()
        let sequence = Data("""
        {"activeAccountNumber":3,"accounts":{
         "3":{"alias":"Work-3","email":"MÜLLER+ß@example.invalid","organizationUuid":"test-org"},
         "4":{"alias":"Work-4","email":"MÜLLER+ß@example.invalid","organizationUuid":"other-org",
              "added":"2026-12-01T09:00:00Z"}
        }}
        """.utf8)
        let cache = try UsagePoolClaudeCache.accounts(
            usage: Data(#"{"schemaVersion":2,"accounts":{}}"#.utf8), sequence: sequence,
            umbrella: Data("{}".utf8), now: now)
        let feed = try ClaudeSwapUsage.parse(Data("""
        {"schemaVersion":1,"activeAccountNumber":3,"accounts":[
         {"number":3,"email":"müller+ss@example.invalid","organizationUuid":"test-org",
          "usageStatus":"unavailable","usageError":"http-429","lastGoodAgeSeconds":7200,
          "lastGoodUsage":{"fiveHour":{"pct":80},"sevenDay":{"pct":95}}},
         {"number":4,"email":"müller+ss@example.invalid","organizationUuid":"other-org","usageStatus":"unavailable"}
        ]}
        """.utf8), now: now)
        func record(
            age: TimeInterval = 120, accountKey: String? = nil, percent: Double = 10, resetsIn: TimeInterval = 3600)
            -> Data
        {
            let timestamp = now.timeIntervalSince1970
            return Data("""
            {"account_key":"\(accountKey ?? key)","measured_at":\(timestamp - age),"rate_limits":{
             "five_hour":{"used_percentage":\(percent),"resets_at":\(timestamp + resetsIn)},
             "seven_day":{"used_percentage":50,"resets_at":\(timestamp + resetsIn)}
            }}
            """.utf8)
        }
        func merged(_ data: Data) -> [UsagePoolForecast.Account] {
            UsagePoolClaudeCache.merging(feed: feed, cache: cache, now: now) { _ in data }
        }
        let accounts = merged(record())
        let active = try #require(accounts.first)
        #expect(active.session?.usedPercent == 10)
        #expect(active.weekly?.usedPercent == 50)
        #expect(active.refusedSince == nil && !active.isRateLimited)
        #expect(active.measuredAt == now.addingTimeInterval(-120))
        let activeRow = UsagePoolFleet.row(active, name: active.displayName, now: now)
        let activeCard = ClaudeAccountCard(row: activeRow, tint: .orange, now: now)
        #expect(activeRow.isActiveLogin)
        #expect(activeCard.freshness.label == "live")
        #expect(activeCard.freshness.tone == .green)
        #expect(activeCard.availability().text == "Ready · 50% week left")

        let other = try #require(accounts.last)
        #expect(other.weekly == nil)
        #expect(other.claudeAddedAt == UsagePoolPopoverTests.date("2026-12-01T09:00:00Z"))
        let otherRow = UsagePoolFleet.row(other, name: other.displayName, now: now)
        #expect(!otherRow.isActiveLogin)
        let otherCard = ClaudeAccountCard(row: otherRow, tint: .orange, now: now)
        #expect(otherCard.availability(calendar: Self.utc).text == "Never read · added today 09:00")

        let stale = try #require(merged(record(age: 746, percent: 59)).first)
        let staleRow = UsagePoolFleet.row(stale, name: stale.displayName, now: now)
        let staleCard = ClaudeAccountCard(row: staleRow, tint: .orange, now: now)
        #expect(staleRow.session?.displayedPercent == 59)
        #expect(staleRow.session?.awaitingRead == false)
        #expect(staleCard.freshness.label == "as of 12m ago")
        #expect(staleCard.freshness.tone == .amber)

        let reset = try #require(merged(record(resetsIn: 0)).first)
        #expect(reset.measuredAt == now.addingTimeInterval(-120))
        let resetRow = UsagePoolFleet.row(reset, name: reset.displayName, now: now)
        #expect(resetRow.session?.awaitingRead == true)
        #expect(resetRow.session?.displayedPercent == 0)

        for invalid in [record(age: 7201), record(age: -1), record(accountKey: "another-key"),
                        record(percent: 101)] {
            let fallback = try #require(merged(invalid).first)
            #expect(fallback.isRateLimited)
            #expect(fallback.session?.usedPercent == 80)
            #expect(fallback.claudeStatusLineExpiresAt == nil)
        }
        let newerFeed = try ClaudeSwapUsage.parse(Data("""
        {"schemaVersion":1,"accounts":[{"number":3,"usageStatus":"ok","usageAgeSeconds":60,
        "usage":{"fiveHour":{"pct":20},"sevenDay":{"pct":70}}}]}
        """.utf8), now: now)
        let newer = UsagePoolClaudeCache.merging(feed: newerFeed, cache: cache, now: now) { _ in record() }
        #expect(newer.first?.weekly?.usedPercent == 70)

        let cacheAge: TimeInterval = 100
        let cachedAt = now.timeIntervalSince1970 - cacheAge
        let newerCache = try UsagePoolClaudeCache.accounts(
            usage: Data("""
            {"schemaVersion":2,"accounts":{"3":{"fetchedAt":\(cachedAt),"lastError":"http-429",
             "lastGood":{"five_hour":{"pct":15},"seven_day":{"pct":65}}}}}
            """.utf8),
            sequence: sequence, umbrella: Data("{}".utf8), now: now)
        let cacheWins = UsagePoolClaudeCache.merging(feed: feed, cache: newerCache, now: now) { _ in record() }
        #expect(cacheWins.first?.weekly?.usedPercent == 65)
        #expect(cacheWins.first?.measuredAt == now.addingTimeInterval(-cacheAge))
        let statusLineWins = UsagePoolClaudeCache.merging(feed: feed, cache: newerCache, now: now) { _ in record(age: 90) }
        #expect(statusLineWins.first?.weekly?.usedPercent == 50)

        let wrongSlotFeed = try ClaudeSwapUsage.parse(Data("""
        {"schemaVersion":1,"accounts":[{"number":4,"email":"MÜLLER+ß@example.invalid",
         "organizationUuid":"test-org","usageStatus":"ok","usageAgeSeconds":60,"usage":{"sevenDay":{"pct":70}}}]}
        """.utf8), now: now)
        let wrongSlot = UsagePoolClaudeCache.merging(feed: wrongSlotFeed, cache: cache, now: now) { _ in record() }
        #expect(wrongSlot.first?.weekly == nil)
    }

    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    @Test func claudeCardShowsAvailabilityAndOnlyElevatesFableAboveEighty() throws {
        let now = UsagePoolPopoverTests.date("2026-12-01T12:42:00Z")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        func card(session: Double, week: Double, fable: Double) -> ClaudeAccountCard {
            let scoped = UsagePoolPopoverTests.window(fable, "2026-12-01T13:00:00Z")
            let account = UsagePoolForecast.Account(
                id: "claude:cswap:3",
                displayName: "Work-3",
                weekly: UsagePoolPopoverTests.window(week, "2026-12-02T05:00:00Z"),
                session: UsagePoolPopoverTests.window(session, "2026-12-01T13:30:00Z", minutes: 300),
                scoped: [.init(id: "fable", title: "Fable", window: scoped)],
                measuredAt: now)
            let row = UsagePoolFleet.row(account, name: account.displayName, now: now)
            return ClaudeAccountCard(row: row, tint: .orange, now: now)
        }
        let nearLimit = card(session: 40, week: 95, fable: 80)
        #expect(nearLimit.windows.map(\.title) == ["5h", "Week"])
        #expect(nearLimit.availability(calendar: calendar).text == "Limited · 5% week left · tomorrow 05:00")
        #expect(nearLimit.availability(calendar: calendar).tone == .amber)
        #expect(nearLimit.projection?.hasPrefix("Out ") == true)

        let nextReset = card(session: 40, week: 49, fable: 81)
        #expect(nextReset.windows.map(\.title) == ["5h", "Week", "Fable"])
        #expect(nextReset.availability(calendar: calendar).text == "Ready · 51% week left")
        #expect(nextReset.availability(calendar: calendar).tone == .green)
        #expect(card(session: 0, week: 0, fable: 0).availability().text == "Ready · full week")

        let weekExhausted = card(session: 45, week: 99.5, fable: 0)
        #expect(weekExhausted.availability(calendar: calendar).text == "Exhausted · back tomorrow 05:00 (16h 18m)")

        let exhausted = card(session: 100, week: 95, fable: 80)
        let session = try #require(exhausted.exhaustedWindow)
        #expect(session.title == "5h")
        #expect(exhausted.projection == nil)
        #expect(exhausted.availability(calendar: calendar).text == "5h used up · back 13:30 (48m)")
        #expect(exhausted.resetText(session, calendar: calendar) == "resets today 13:30")
        let dates = [
            ("2026-11-30T20:59:00Z", "yesterday 20:59"),
            ("2026-11-28T13:30:00Z", "3 days ago"),
            ("2026-12-01T11:30:00Z", "today 11:30"),
            ("2026-12-01T18:00:00Z", "today 18:00"),
            ("2026-12-02T05:00:00Z", "tomorrow 05:00"),
            ("2026-12-03T02:00:00Z", "Thu 02:00"),
            ("2026-12-08T15:00:00Z", "Tue 8 Dec 15:00"),
        ]
        for (date, wording) in dates {
            #expect(exhausted.dayText(UsagePoolPopoverTests.date(date), calendar: calendar) == wording)
        }
    }

    @Test func claudeExpiredReadingUsesEstimatedZeroAndPastReset() throws {
        let now = UsagePoolPopoverTests.date("2026-12-01T12:42:00Z")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let account = UsagePoolForecast.Account(
            id: "claude:cswap:1",
            displayName: "Work-1",
            weekly: UsagePoolPopoverTests.window(100, "2026-11-30T20:59:00Z"),
            measuredAt: now.addingTimeInterval(-86400))
        let row = UsagePoolFleet.row(account, name: account.displayName, now: now)
        let card = ClaudeAccountCard(row: row, tint: .orange, now: now)
        let window = try #require(card.row.weekly)
        #expect(window.awaitingRead)
        #expect(ClaudeAccountCard.percentText(window) == "≈0%")
        #expect(window.pacePoints == nil)
        #expect(card.exhaustedWindow == nil)
        #expect(card.resetText(window, calendar: calendar) == "reset yesterday 20:59")
        #expect(card.availability(calendar: calendar).text == "Ready · reset yesterday 20:59, likely empty")
    }

    @Test func deltasUseBareIntegersAndStateColours() {
        #expect([-86, 0, 6].map(UsagePoolPaceGauge.signed) == ["−86", "0", "+6"])
        #expect(UsagePoolPaceGauge.color(.onPace) == .green)
        #expect(UsagePoolPaceGauge.color(.ahead) == .orange)
        #expect(UsagePoolPaceGauge.color(.behind) == .blue)
    }

    @Test func claudeForecastWarningIsRetainedInPresentationErrors() {
        let now = UsagePoolPopoverTests.date("2026-12-01T12:42:00Z")
        // Fresh Claude account with no weekly window causes UsagePoolForecast.forecast to throw.
        let account = UsagePoolForecast.Account(
            id: "claude:cswap:1",
            displayName: "Work-1",
            weekly: nil,
            session: UsagePoolPopoverTests.window(25, "2026-12-01T15:00:00Z", minutes: 300),
            measuredAt: now,
            isActive: true)
        let presentation = UsagePoolPresentation()
        presentation.update(accounts: [account], codex: nil, sources: [], now: now)
        #expect(presentation.errors.contains("Claude: a readable weekly clock is needed for a forecast."))
    }
}
