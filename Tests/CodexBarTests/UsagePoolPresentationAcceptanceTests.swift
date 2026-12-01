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

    @Test func claudeHeaderDistinguishesReadabilityFromAccountRole() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func status(
            _ age: TimeInterval, active: Bool, failure: ClaudeSwapUsage.ReadFailure? = nil)
            -> (text: String, green: Bool)
        {
            var account = UsagePoolForecast.Account(
                id: "claude:cswap:3",
                displayName: "Work-3",
                weekly: nil,
                measuredAt: now.addingTimeInterval(-age),
                isCurrentLogin: active)
            account.claudeReadFailure = failure
            let row = UsagePoolFleet.row(account, name: account.displayName, now: now)
            return ClaudeAccountCard(row: row, tint: .orange, now: now).headerStatus
        }
        #expect(status(0, active: false) == ("live", true))
        #expect(status(720, active: true) == ("12m ago", true))
        #expect(status(7200, active: true) == ("2h ago", true))
        #expect(status(7200, active: false) == ("2h ago", false))
        #expect(status(60, active: true, failure: .noSeat) == ("no seat", false))
        #expect(status(60, active: true, failure: .signInNeeded) == ("sign in", false))
        #expect(status(720, active: false, failure: .rateLimited) == ("12m ago", false))
    }

    @Test func claudeCardSelectsOneResetAndOnlyElevatesFableAboveEighty() throws {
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
        #expect(nearLimit.resetWindow?.title == "Week")
        #expect(nearLimit.projection?.text.hasPrefix("5% left · Out ") == true)
        #expect(nearLimit.projection?.warning == true)

        let nextReset = card(session: 40, week: 49, fable: 81)
        #expect(nextReset.windows.map(\.title) == ["5h", "Week", "Fable"])
        #expect(nextReset.resetWindow?.title == "Fable")

        let exhausted = card(session: 100, week: 95, fable: 80)
        let session = try #require(exhausted.exhaustedWindow)
        #expect(session.title == "5h")
        #expect(exhausted.projection == nil)
        #expect(exhausted.resetText(session, exhausted: true, calendar: calendar) == "5h used up · back 13:30 · in 48m")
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
        let window = try #require(card.resetWindow)
        #expect(window.awaitingRead)
        #expect(ClaudeAccountCard.percentText(window) == "≈0%")
        #expect(window.pacePoints == nil)
        #expect(card.exhaustedWindow == nil)
        #expect(card.resetText(window, calendar: calendar) == "reset Mon 20:59")
    }

    @Test func deltasUseBareIntegersAndStateColours() {
        #expect([-86, 0, 6].map(UsagePoolPaceGauge.signed) == ["−86", "0", "+6"])
        #expect(UsagePoolPaceGauge.color(.onPace) == .green)
        #expect(UsagePoolPaceGauge.color(.ahead) == .orange)
        #expect(UsagePoolPaceGauge.color(.behind) == .blue)
    }
}
