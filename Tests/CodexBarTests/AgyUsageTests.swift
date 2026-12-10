import CodexBarCore
import Foundation
import SwiftUI
import Testing
@testable import AgentMeter

struct AgyUsageTests {
    private static let readAt = "2026-12-10T12:05:00+00:00"
    private static let fiveHour = #"{"used":0.42,"resets_at":"2026-12-10T17:00:00+00:00"}"#
    private static let weekly = #"{"used":0.18,"resets_at":"2026-12-17T12:00:00.123456+00:00"}"#
    private static let windows = """
    "windows":{"five_hour":\(fiveHour),"weekly":\(weekly)}
    """
    private static let fixture = """
    {"read_at":"\(readAt)","state":"ok",\(windows)}
    """

    @Test func decodesBothQuotaWindows() throws {
        let usage = Self.decode(Self.fixture)
        let windows = try #require(usage.windows)
        let clock = ISO8601DateFormatter()
        let weeklyReset = try #require(clock.date(from: "2026-12-17T12:00:00Z"))
        #expect(usage.state == .ok)
        #expect(usage.readAt == clock.date(from: "2026-12-10T12:05:00Z"))
        #expect(windows.fiveHour?.used == 0.42)
        #expect(windows.fiveHour?.resetsAt == clock.date(from: "2026-12-10T17:00:00Z"))
        #expect(windows.weekly?.used == 0.18)
        let weeklyResetAt = try #require(windows.weekly?.resetsAt)
        #expect(abs(weeklyResetAt.timeIntervalSince(weeklyReset) - 0.123456) < 0.000001)
    }

    @Test func oneWindowAloneIsStillShown() throws {
        let usage = Self.decode(Self.fixture.replacingOccurrences(of: #","weekly":\#(Self.weekly)"#, with: ""))
        let windows = try #require(usage.windows)
        #expect(usage.state == .ok)
        #expect(windows.fiveHour?.used == 0.42)
        #expect(windows.weekly == nil)
    }

    @Test(arguments: [AgyUsage.State.notSignedIn, .unparsed, .failed])
    func decodesStatesWithoutWindows(_ state: AgyUsage.State) {
        let usage = Self.decode("""
        {"read_at":"\(Self.readAt)","state":"\(state.rawValue)"}
        """)
        #expect(usage.state == state)
        #expect(usage.readAt != nil)
        #expect(usage.windows == nil)
    }

    @Test(arguments: [
        #"{"state":"ok"}"#,
        #"{"read_at":"2026-12-10T12:05:00+00:00","state":"ok"}"#,
        "{\"state\":\"ok\",\(AgyUsageTests.windows)}",
        "{\"read_at\":\"\(AgyUsageTests.readAt)\",\"state\":\"ok\",\"windows\":{}}",
        AgyUsageTests.fixture.replacingOccurrences(of: #""used":0.42,"#, with: ""),
        AgyUsageTests.fixture.replacingOccurrences(of: #","resets_at":"2026-12-10T17:00:00+00:00""#, with: ""),
        AgyUsageTests.fixture.replacingOccurrences(of: #""state":"ok","#, with: ""),
        AgyUsageTests.fixture.replacingOccurrences(of: "0.42", with: "1.01"),
        "{",
    ])
    func incompleteOrInvalidReadingIsUnavailable(_ json: String) {
        let usage = Self.decode(json)
        #expect(usage.state == .failed)
        #expect(usage.windows == nil)
    }

    @Test func readingBecomesStaleAfterThirtyMinutes() throws {
        let usage = Self.decode(Self.fixture)
        let readAt = try #require(usage.readAt)
        #expect(!usage.isStale(at: readAt.addingTimeInterval(1800)))
        #expect(usage.isStale(at: readAt.addingTimeInterval(1801)))
    }

    @Test func quotaHeaderReflectsReadingState() throws {
        let usage = Self.decode(Self.fixture)
        let readAt = try #require(usage.readAt)
        let boundary = readAt.addingTimeInterval(1800)
        #expect(UsagePoolViewModel.geminiQuotaStatus(usage, now: boundary).rawValue == "Active")
        #expect(UsagePoolViewModel.geminiQuotaStatus(usage, now: boundary.addingTimeInterval(1)).rawValue == "Stale")
        #expect(UsagePoolViewModel.geminiQuotaStatus(nil, now: readAt).rawValue == "Unavailable")

        for (state, expected) in [("not_signed_in", "Sign in"), ("unparsed", "Unavailable"), ("failed", "Unavailable")] {
            let reading = Self.decode("""
            {"read_at":"\(Self.readAt)","state":"\(state)"}
            """)
            #expect(UsagePoolViewModel.geminiQuotaStatus(reading, now: boundary.addingTimeInterval(1)).rawValue == expected)
        }
    }

    @Test @MainActor func bothTabsRenderLondonQuotaResets() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let logs = home.appendingPathComponent(".claude/agent-logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let summer = """
        {"state":"ok","read_at":"2026-07-03T11:33:00Z","windows":{
          "five_hour":{"used":0.42,"resets_at":"2026-07-03T15:57:00Z"},
          "weekly":{"used":0.18,"resets_at":"2026-07-10T11:33:00Z"}
        }}
        """
        try Data(summer.utf8).write(to: logs.appendingPathComponent("agy-usage.json"))
        let now = try #require(Self.decode(summer).readAt)
        let state = UsagePoolPresentation(claudeMode: { nil })
        state.update(accounts: [], codex: nil, sources: [], now: now)
        state.updateGemini(enabled: true, budget: nil, environment: ["HOME": home.path])

        // The popover body scrolls, which ImageRenderer leaves blank, so render the cards directly as
        // UsagePoolPopoverTests does: the Overview card, then the whole Gemini tab body.
        let popover = UsagePoolPopoverView(state: state)
        let width = UsagePoolPopoverView.panelWidth - 32
        let overview = RefreshTestRendering.text(in: VStack(alignment: .leading) { popover.geminiQuotaCard(state.agyUsage) }, width: width)
        let geminiTab = RefreshTestRendering.text(in: VStack(alignment: .leading) { popover.gemini }, width: width)
        for text in [overview, geminiTab] {
            for label in ["Ultra", "Active", "Session", "5 hour", "42% used", "Weekly", "7 day", "18% used",
                          "Resets 16:57 · 4h 24m", "Resets Fri 12:33 · 7d 0h"] {
                #expect(text.contains(label), "missing \(label) in: \(text)")
            }
            #expect(!text.contains("Read 0m ago"))
        }
        #expect(!overview.contains("API KEY (OVERFLOW)"))
        #expect(geminiTab.contains("API KEY (OVERFLOW)")) // section titles render upper-case
    }

    @Test func cacheReusesUnchangedMtimeAndClearsOnRemoval() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("agy-usage.json")
        let modifiedAt = Date(timeIntervalSince1970: 1_800_000_000)
        var cache = AgyUsage.Cache()
        #expect(cache.load(from: url) == nil)
        try Self.write(Self.fixture, to: url, modifiedAt: modifiedAt)
        #expect(cache.load(from: url)?.state == .ok)
        try Self.write("{", to: url, modifiedAt: modifiedAt)
        #expect(cache.load(from: url)?.state == .ok)
        try Self.write("{", to: url, modifiedAt: modifiedAt.addingTimeInterval(1))
        #expect(cache.load(from: url)?.state == .failed)
        try FileManager.default.removeItem(at: url)
        #expect(cache.load(from: url) == nil)
        try Self.write(Self.fixture, to: url, modifiedAt: modifiedAt.addingTimeInterval(1))
        #expect(cache.load(from: url)?.state == .ok)
    }

    private static func decode(_ json: String) -> AgyUsage {
        AgyUsage.decode(Data(json.utf8))
    }

    private static func write(_ json: String, to url: URL, modifiedAt: Date) throws {
        try Data(json.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
    }
}
