import CodexBarCore
import Foundation
import Testing

struct GXBillingTests {
    static func fixture(remaining: Double = 8250.50, monthCost: String = "1.23") -> String {
        """
        {"credit_total_usd":10000,"credit_remaining_usd":\(remaining),"credit_expires":"2027-03-25",
         "month_cost_usd":\(monthCost),"month_credits_usd":null,"as_of":"2026-12-07T09:10:00.123Z","source":"synthetic"}
        """
    }

    @Test func loadsValidBilling() throws {
        let billing = try #require(try Self.load(Self.fixture()))
        #expect(billing.creditTotalUSD == 10000)
        #expect(billing.creditRemainingUSD == 8250.50)
        #expect(abs(billing.creditUsedPercent - 17.495) < 0.0001)
        #expect(billing.creditExpires == ISO8601DateFormatter().date(from: "2027-03-25T00:00:00Z"))
        #expect(abs(billing.asOf.timeIntervalSince1970 - 1796634600.123) < 0.000001)
        #expect(billing.monthCostUSD == 1.23)
        #expect(billing.monthCreditsUSD == nil)
        #expect(billing.source == "synthetic")
    }

    @Test func missingBillingIsOmitted() throws {
        #expect(try Self.load(nil) == nil)
    }

    @Test(arguments: ["{", GXBillingTests.fixture().replacingOccurrences(of: "2027-03-25", with: "2027-02-30")])
    func malformedBillingIsOmitted(_ json: String) throws {
        #expect(try Self.load(json) == nil)
    }

    @Test func remainingAboveTotalClamps() throws {
        let billing = try #require(try Self.load(Self.fixture(remaining: 12000, monthCost: "null")))
        #expect(billing.creditRemainingUSD == 10000)
        #expect(billing.creditUsedPercent == 0)
        #expect(billing.monthCostUSD == nil)
    }

    static func load(_ json: String?) throws -> GXBilling? {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("gx-billing.json")
        if let json { try Data(json.utf8).write(to: url) }
        return GXBilling.load(environment: ["GX_BILLING_PATH": url.path])
    }
}
