import AppKit
import CodexBarCore
import Foundation
import Observation

struct UsageRefreshReading: Equatable {
    let measuredAt: Date?
    let isCached: Bool

    func text(for latestReading: Date?, now: Date) -> String? {
        if let latestReading, latestReading > (self.measuredAt ?? .distantPast) { return nil }
        guard let measuredAt = self.measuredAt else { return self.isCached ? "No cached reading" : nil }
        let readingTime = min(measuredAt, now)
        guard self.isCached else { return UsageFormatter.updatedString(from: readingTime, now: now) }
        let seconds = Int(now.timeIntervalSince(readingTime))
        if seconds == 0 { return "Cached · just now" }
        let age = seconds < 60 ? "\(seconds)s" : UsagePoolFleet.age(readingTime, now: now)
        return "Cached · \(age) ago"
    }
}

@MainActor
@Observable
final class UsagePoolPresentation {
    var claudeManualRefreshReadings: [String: UsageRefreshReading] = [:]
    var codexManualRefreshReading: UsageRefreshReading?
    var claudeMode: () -> ClaudeMode?
    private let overflowConfiguration: () -> CodexOverflowConfiguration?
    private let creditCapConfiguration: () -> UsagePoolCreditCap?
    private(set) var creditCap: UsagePoolCreditCap?
    private let fileExists: (String) -> Bool

    init(
        overflowConfiguration: @escaping () -> CodexOverflowConfiguration? = { .load() },
        creditCapConfiguration: @escaping () -> UsagePoolCreditCap? = { .load() },
        fileExists: @escaping (String) -> Bool = FileManager.default.fileExists(atPath:),
        claudeMode: @escaping () -> ClaudeMode? = { .load() })
    {
        self.claudeMode = claudeMode
        self.overflowConfiguration = overflowConfiguration
        self.fileExists = fileExists
        self.creditCapConfiguration = creditCapConfiguration
    }

    var tab: UsagePoolViewModel.Tab = .overview {
        didSet {
            if self.tab == .spend, self.tab != oldValue, self.includesPanelDetails {
                self.refreshScanStatus(now: self.model.now)
            }
        }
    }
    private var includesPanelDetails = false
    var tabs: [UsagePoolViewModel.Tab] { UsagePoolViewModel.Tab.visible(geminiEnabled: self.geminiEnabled) }
    var scenarios: [String: UsagePoolForecast.Scenario] = [:]
    var hideNames = false
    var model = UsagePoolViewModel(now: Date(), claude: nil, codex: nil)
    var analyticsWindow: AllAccountsDashboardModel.Window = .thirtyDays {
        didSet {
            guard self.analyticsWindow != oldValue else { return }
            self.invalidateAnalyticsCache()
        }
    }
    @ObservationIgnored private var sources: [SharedCostUsage.Source] = []
    @ObservationIgnored private var accountKeyGroups: [[String]] = []
    var cachedCostDates: [UsageProvider: Date] = [:]
    private var panelDetailsRevision: Int = 0
    @ObservationIgnored private var _cachedAnalytics: AllAccountsDashboardModel?
    @ObservationIgnored private var _analyticsBuilt = false
    @ObservationIgnored private var _cachedProviderCosts: [UsageProvider: AllAccountsDashboardModel] = [:]
    @ObservationIgnored private var _builtProviderCostKeys: Set<UsageProvider> = []
    @ObservationIgnored private var _claudeForecastCache: (key: ClaudeForecastCacheKey, result: UsagePoolForecast.Result?)?
    @ObservationIgnored private var _codexForecastCache: [String: (key: CodexForecastCacheKey, result: UsagePoolForecast.Result?)] = [:]

    private struct ClaudeForecastCacheKey: Equatable {
        let accounts: [UsagePoolForecast.Account]
        let scenarios: [String: UsagePoolForecast.Scenario]
        let pace: UsagePoolForecast.Pace?
        let now: Date
    }

    private struct CodexForecastCacheKey: Equatable {
        let account: UsagePoolForecast.Account
        let scenarios: [String: UsagePoolForecast.Scenario]
        let pace: UsagePoolForecast.Pace?
        let credits: CodexResetCredits?
        let now: Date
    }

    var analytics: AllAccountsDashboardModel? {
        _ = self.panelDetailsRevision
        guard self.includesPanelDetails else { return nil }
        if !self._analyticsBuilt {
            self._cachedAnalytics = self.buildAnalytics()
            self._analyticsBuilt = true
        }
        return self._cachedAnalytics
    }

    var providerCosts: [UsageProvider: AllAccountsDashboardModel] {
        _ = self.panelDetailsRevision
        guard self.includesPanelDetails else { return [:] }
        for provider in [UsageProvider.claude, .codex, .gx] {
            _ = self.providerCost(for: provider)
        }
        return self._cachedProviderCosts
    }

    func providerCost(for provider: UsageProvider) -> AllAccountsDashboardModel? {
        _ = self.panelDetailsRevision
        guard self.includesPanelDetails else { return nil }
        if self._builtProviderCostKeys.contains(provider) {
            return self._cachedProviderCosts[provider]
        }
        let scope: AllAccountsDashboardModel.Scope? = switch provider {
        case .claude: .claude
        case .codex: .codex
        case .gx: .gemini
        default: nil
        }
        guard let scope else { return nil }
        let model = AllAccountsDashboardModel.make(sources: self.sources, scope: scope, now: self.model.now)
        self._builtProviderCostKeys.insert(provider)
        if let model {
            self._cachedProviderCosts[provider] = model
        }
        return model
    }

    func releasePanelDetails() {
        self.includesPanelDetails = false
        self.sources.removeAll(keepingCapacity: false)
        self._cachedAnalytics = nil
        self._analyticsBuilt = false
        self._cachedProviderCosts.removeAll(keepingCapacity: false)
        self._builtProviderCostKeys.removeAll(keepingCapacity: false)
        if !self.scanStatus.isEmpty { self.scanStatus = [] }
        if !self.cachedCostDates.isEmpty { self.cachedCostDates = [:] }
        if self.geminiBilling != nil { self.geminiBilling = nil }
        if self.colabUsage != nil { self.colabUsage = nil }
        if self.liveAgentCount != nil { self.liveAgentCount = nil }
        self.panelDetailsRevision &+= 1
    }

    private func invalidateAnalyticsCache() {
        self._cachedAnalytics = nil
        self._analyticsBuilt = false
        self.panelDetailsRevision &+= 1
    }

    private(set) var providerPlans: [UsageProvider: String] = [:]
    private(set) var codexCredits: CreditsSnapshot?
    private(set) var geminiEnabled = false
    private(set) var geminiBudget: ProviderCostSnapshot?
    var geminiUsageReading: UsageRefreshReading?
    var colabUsage: ColabUsage?
    private(set) var geminiBilling: GXBilling?
    private(set) var agyUsage: AgyUsage?
    @ObservationIgnored private var agyUsageCache = AgyUsage.Cache()
    private(set) var creditsPurchaseURL: URL?
    var creditsUsageText: String? {
        guard let events = self.codexCredits?.events, !events.isEmpty else { return nil }
        let used = events.reduce(0) { $0 + $1.creditsUsed }
        return "Used so far: \(used.formatted()) credits"
    }
    var accountLabels: [String: String] = [:]
    var errors: [String] = []
    var refreshing = false
    var refreshDisabled = false
    var liveAgentCount: LiveAgentCount?
    private(set) var accounts: [UsagePoolForecast.Account] = []
    private(set) var currentClaudeMode: ClaudeMode?
    private var claudeCardOrder: [String] = []
    private var claudeCardSeats: Set<Int> = []
    private var codexSnapshot: UsageSnapshot?
    private var codexInputs: [CodexAccountUsageSnapshot] = []
    private(set) var codexAccounts: [UsagePoolForecast.Account] = []
    private(set) var codexModels: [String: UsagePoolViewModel] = [:]
    private(set) var codexAccountCredits: [String: CreditsSnapshot] = [:]
    var codexAccount: UsagePoolForecast.Account? {
        self.codexAccounts.first(where: \.isActive) ?? self.codexAccounts.first
    }

    var activeClaudeAccount: UsagePoolForecast.Account? {
        self.accounts.first(where: UsagePoolViewModel.isInUse)
    }
    var claudeOverviewRows: [UsagePoolAccountRow] {
        let active = self.activeClaudeAccount
        let work = self.accounts.first(where: UsagePoolFleet.isCurrentWork)
        let selected = [active, work?.id == active?.id ? nil : work].compactMap(\.self)
        return selected.compactMap { account in
            guard let index = self.accounts.firstIndex(where: { $0.id == account.id }) else { return nil }
            return UsagePoolFleet.row(account, name: self.name(account, index: index), now: self.model.now)
        }
    }

    private var seatedMode: ClaudeMode? {
        guard let mode = self.currentClaudeMode, mode.workSeats != nil,
              mode.isFresh(at: self.model.now),
              self.activeClaudeAccount?.id == "claude:cswap:\(mode.activeAccount)" else { return nil }
        return mode
    }

    private func claudeName(slot: Int) -> String? {
        guard let index = self.accounts.firstIndex(where: { $0.id == "claude:cswap:\(slot)" }) else { return nil }
        return self.name(self.accounts[index], index: index)
    }

    private var legacyClaudeCardRows: [UsagePoolAccountRow] {
        let selected = self.claudeOverviewRows
        return selected + self.claudeFleet.rows.filter { row in !selected.contains { $0.id == row.id } }
    }

    var claudeCardRows: [UsagePoolAccountRow] {
        let rows = self.legacyClaudeCardRows
        guard self.showsClaudeSeatRoles else { return rows }
        return self.claudeCardOrder.compactMap { id in rows.first { $0.id == id } }
    }

    func claudeSeat(for id: String) -> ClaudeMode.WorkSeat? {
        self.seatedMode?.workSeats?.first { "claude:cswap:\($0.account)" == id }
    }

    var showsClaudeSeatRoles: Bool { self.currentClaudeMode?.workSeats != nil }

    var claudeSeatSummary: String? {
        guard let mode = self.seatedMode, let active = self.claudeName(slot: mode.activeAccount) else { return nil }
        if self.activeClaudeAccount?.isPersonal == true {
            let personal = self.hideNames ? active : "personal"
            let back = mode.workSeats?.filter { $0.role == .spent && ($0.backAt ?? 0) > self.model.now.timeIntervalSince1970 }
                .min { ($0.backAt ?? 0, $0.account) < ($1.backAt ?? 0, $1.account) }
            guard let back, let name = self.claudeName(slot: back.account), let time = back.backAt else {
                return "On \(personal)"
            }
            let reset = UsagePoolViewModel.dateText(Date(timeIntervalSince1970: time), now: self.model.now)
            return "On \(personal) · \(name) back \(reset)"
        }
        if let next = self.nextClaudeSeat, let name = self.claudeName(slot: next.account) {
            return "On \(active) · next \(name) · then personal"
        }
        return "On \(active) · next personal"
    }

    var overviewNextClaudeSeat: String? {
        guard let next = self.nextClaudeSeat, let name = self.claudeName(slot: next.account) else { return nil }
        let now = self.model.now.timeIntervalSince1970
        let percent = next.fiveHour ?? 0
        let notStarted = next.resets?.fiveHour.map { $0 <= now } ?? (percent == 0)
        let usage = notStarted ? "not started" : "\(Int(percent.rounded()))% used"
        return "Next: \(name) · 5h \(usage)"
    }

    private var nextClaudeSeat: ClaudeMode.WorkSeat? {
        guard let mode = self.seatedMode, let next = mode.nextSeat, next != mode.activeAccount,
              let seat = mode.workSeats?.first(where: { $0.account == next && $0.role == .next }),
              seat.weekly.map({ (0..<UsagePoolFleet.emptyPercent).contains($0) }) == true,
              (0..<UsagePoolFleet.emptyPercent).contains(seat.fiveHour ?? 0),
              self.activeClaudeAccount?.isPersonal == false else { return nil }
        return seat
    }

    struct OverviewLogin {
        let account: UsagePoolForecast.Account
        let name: String
        let session: RateWindow?
    }

    func overviewLogin(_ provider: UsageProvider) -> OverviewLogin? {
        let accounts = provider == .claude ? self.accounts : self.codexAccounts
        guard let index = accounts.firstIndex(where: UsagePoolViewModel.isInUse) else { return nil }
        let account = accounts[index]
        // A work seat's 5h window that has not started, or whose reset has passed, shows as unused rather than hidden.
        let session = account.session.flatMap { window -> RateWindow? in
            guard window.windowMinutes == 300 else { return nil }
            guard let reset = window.resetsAt, reset > self.model.now else {
                guard !account.isPersonal else { return nil }
                return RateWindow(usedPercent: 0, windowMinutes: 300, resetsAt: nil, resetDescription: nil)
            }
            return window
        }
        return .init(account: account, name: self.name(account, index: index), session: session)
    }

    struct OverviewOverflow {
        let name: String
        let window: String?
        let reset: Date?
    }

    var overviewClaudeOverflow: OverviewOverflow? {
        guard let personal = self.activeClaudeAccount, personal.isPersonal else { return nil }
        let now = self.model.now
        let mode = self.currentClaudeMode.flatMap { mode in
            let age = now.timeIntervalSince1970 - mode.updatedAt
            return (0...900).contains(age) && personal.id == "claude:cswap:\(mode.activeAccount)" ? mode : nil
        }
        if mode?.mode == "work" { return nil }

        let publishedWorkID = mode?.workAccount.map { "claude:cswap:\($0)" }
        guard let index = self.accounts.firstIndex(where: { !$0.isPersonal && $0.id == publishedWorkID })
            ?? self.accounts.firstIndex(where: UsagePoolFleet.isCurrentWork) else { return nil }
        let work = self.accounts[index]
        let exhausted = [("5h", work.session), ("7d", work.weekly)].compactMap { label, window in
            window.flatMap { window -> (String, Date)? in
                guard window.usedPercent >= 100, let reset = window.resetsAt, reset > now else { return nil }
                return (label, reset)
            }
        }.max { $0.1 < $1.1 }
        let publishedReset = mode?.nextResetAt.map(Date.init(timeIntervalSince1970:)).flatMap { $0 > now ? $0 : nil }
        // The both-dry deadline may be the personal reset, so it cannot tell us when work is back.
        let workReset = mode?.mode == "both_dry" ? exhausted?.1 : publishedReset ?? exhausted?.1
        guard exhausted != nil || publishedReset != nil || mode?.mode == "both_dry" else { return nil }
        return .init(name: self.name(work, index: index), window: exhausted?.0, reset: workReset)
    }

    struct ClaudeMode: Decodable, Equatable, Sendable {
        struct WorkSeat: Decodable, Equatable, Sendable {
            enum Role: String, Decodable, Equatable, Sendable {
                case active, next, spent, lost, unreadable
            }

            struct Resets: Decodable, Equatable, Sendable {
                let fiveHour: TimeInterval?
                let sevenDay: TimeInterval?
            }

            let account: Int
            let role: Role
            let fiveHour: Double?
            let weekly: Double?
            let resets: Resets?
            let readingAgeSeconds: TimeInterval?
            let backAt: TimeInterval?

            func tag(now: Date) -> String {
                switch self.role {
                case .active: "Active"
                case .next: "Next"
                case .spent:
                    self.backAt.map {
                        "Spent · back " + UsagePoolViewModel.dateText(Date(timeIntervalSince1970: $0), now: now)
                    } ?? "Spent"
                case .lost, .unreadable: "No seat"
                }
            }

            var unavailable: Bool { self.role == .lost || self.role == .unreadable }
        }

        struct Notice: Decodable, Equatable, Sendable {
            let kind: String
            let account: Int
            let suggestedAccount: Int?
        }

        struct Switch: Decodable, Equatable, Sendable {
            let at: TimeInterval
            let decision: String
            let from: Int
            let to: Int
            let windows: [String]
            let trigger: String?
            let workPct: [String: Double?]?
            let personalWeekly: Double?
        }

        struct Failure: Decodable, Equatable, Sendable {
            let at: TimeInterval
            let decision: String
            let from: Int
            let to: Int
            let errors: [String]
        }

        let mode: String
        let activeAccount: Int
        let workAccount: Int?
        let nextResetAt: TimeInterval?
        let updatedAt: TimeInterval
        var decision: String?
        var lastSwitch: Switch?
        var lastFailure: Failure?
        var resets: [String: [String: TimeInterval?]?]?

        var schema: Int?
        @LossyList var workSeats: [WorkSeat]?
        var nextSeat: Int?
        @LossyList var notices: [Notice]?

        func isFresh(at now: Date) -> Bool {
            (0..<900).contains(now.timeIntervalSince1970 - self.updatedAt)
        }

        private static let cache = StatCachedFile<Self>()

        static func load(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Self? {
            let path = home.appendingPathComponent(".claude-swap-backup/umbrella-mode.json")
            return self.cache.load(url: path) { data in
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                return try? decoder.decode(Self.self, from: data)
            }
        }
    }

    /// Whether the last token scan of each provider saw every log on disk.
    private(set) var scanStatus: [CostUsageScanStatus] = []
    private var scanStatusCheckedAt: Date?
    private var scanStatusRunning = false

    /// Lists the log folders off the main thread, at most once a minute.
    func refreshScanStatus(now: Date) {
        guard !self.scanStatusRunning, self.scanStatusCheckedAt.map({ now.timeIntervalSince($0) >= 60 }) ?? true else { return }
        self.scanStatusCheckedAt = now
        self.scanStatusRunning = true
        let since = Calendar.current.date(byAdding: .day, value: -29, to: Calendar.current.startOfDay(for: now)) ?? now
        Task.detached(priority: .utility) { [weak self] in
            let statuses = [UsageProvider.claude, .codex].compactMap { CostUsageScanStatus.current($0, since: since) }
            await MainActor.run {
                self?.scanStatus = statuses
                self?.scanStatusRunning = false
                // Before the first scan of this launch there is nothing to compare: check again next update.
                if statuses.isEmpty { self?.scanStatusCheckedAt = nil }
            }
        }
    }

    /// "Codex logs, 30 days: 1,200 found, 1,150 read (900 compressed), 25 changed since the last scan".
    static func scanStatusText(_ status: CostUsageScanStatus) -> String {
        let name = status.provider == .claude ? "Claude" : "Codex"
        var parts = ["\(status.found.formatted()) found", "\(status.read.formatted()) read"
            + (status.compressedRead > 0 ? " (\(status.compressedRead.formatted()) compressed)" : "")]
        if status.pending > 0 { parts.append("\(status.pending.formatted()) changed since the last scan") }
        if status.unread > 0 { parts.append("\(status.unread.formatted()) not counted") }
        if status.skipped > 0 { parts.append("\(status.skipped.formatted()) skipped, format not read") }
        return "\(name) logs, 30 days: " + parts.joined(separator: ", ")
    }

    /// Every Claude login as a compact row, most weekly headroom first.
    var claudeFleet: UsagePoolFleet {
        UsagePoolFleet.make(accounts: self.accounts, now: self.model.now) { self.name($0, index: $1) }
    }

    var codexFleet: UsagePoolFleet {
        UsagePoolFleet.make(accounts: self.codexAccounts, now: self.model.now) { self.name($0, index: $1) }
    }

    private var fixturePaces: [UsagePoolForecast.Provider: UsagePoolForecast.Pace] = [:]

    func updateGemini(
        enabled: Bool, budget: ProviderCostSnapshot?, environment: [String: String], includeBilling: Bool = true)
    {
        if self.geminiEnabled != enabled { self.geminiEnabled = enabled }
        let newBudget = enabled && GXSpendLedger.isAvailable(environment: environment) ? budget : nil
        if self.geminiBudget != newBudget { self.geminiBudget = newBudget }
        let newBilling = enabled && includeBilling ? GXBilling.load(environment: environment) : nil
        if self.geminiBilling != newBilling { self.geminiBilling = newBilling }
        if includeBilling {
            let home = environment["HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
                ?? FileManager.default.homeDirectoryForCurrentUser
            let reading = self.agyUsageCache.load(from: home.appendingPathComponent(".claude/agent-logs/agy-usage.json"))
            if reading != self.agyUsage { self.agyUsage = reading }
        }
        if !enabled, self.tab == .gemini { self.tab = .overview }
    }

    func update(
        accounts: [UsagePoolForecast.Account], codex: UsageSnapshot?, sources: [SharedCostUsage.Source],
        claudeSnapshot: UsageSnapshot? = nil, labels: [String: String] = [:], accountKeyGroups: [[String]] = [], now: Date = Date(),
        paces: [UsagePoolForecast.Provider: UsagePoolForecast.Pace] = [:],
        codexCredits: CreditsSnapshot? = nil, creditsPurchaseURL: String? = nil,
        codexAccounts: [CodexAccountUsageSnapshot] = [], includePanelDetails: Bool = true)
    {
        self.includesPanelDetails = includePanelDetails
        let newCreditCap = self.creditCapConfiguration()
        if self.creditCap != newCreditCap { self.creditCap = newCreditCap }
        if self.accounts != accounts { self.accounts = accounts }
        let newMode = self.claudeMode()
        if self.currentClaudeMode != newMode { self.currentClaudeMode = newMode }
        self.codexSnapshot = codex
        self.codexInputs = codexAccounts
        if self.codexCredits != codexCredits { self.codexCredits = codexCredits }
        let newPurchaseURL = StatusItemController.sanitizedCreditsPurchaseURL(creditsPurchaseURL)
            .flatMap(URL.init(string:))
        if self.creditsPurchaseURL != newPurchaseURL { self.creditsPurchaseURL = newPurchaseURL }
        var newPlans: [UsageProvider: String] = [:]
        for (provider, snapshot) in [(UsageProvider.claude, claudeSnapshot), (.codex, codex)] {
            if let plan = snapshot?.loginMethod(for: provider), !plan.isEmpty {
                newPlans[provider] = provider == .codex
                    ? CodexPlanFormatting.displayName(plan) ?? UsageFormatter.cleanPlanName(plan)
                    : UsageFormatter.cleanPlanName(plan)
            }
        }
        if self.providerPlans != newPlans { self.providerPlans = newPlans }
        var newLabels = labels
        for account in accounts {
            let slot = "slot:" + account.id.replacingOccurrences(of: "claude:cswap:", with: "")
            let keys = accountKeyGroups.first { $0.contains(slot) } ?? [slot]
            for key in keys where newLabels[key] == nil {
                newLabels[key] = account.displayName
            }
        }
        if self.accountLabels != newLabels { self.accountLabels = newLabels }
        self.fixturePaces = paces
        self.accountKeyGroups = accountKeyGroups
        self.recompute(now: now)
        if self.showsClaudeSeatRoles {
            // Seed from the visible legacy order and append newly registered accounts.
            let cards = self.legacyClaudeCardRows.map { ClaudeAccountCard(row: $0, tint: .clear, now: now) }
            let ordered = [ClaudeAccountCard.Group.usable, .usedUp, .unreadable].flatMap { group in
                cards.filter { $0.group == group }.map(\.row.id)
            }
            // Re-seed when the seated logins change, for example after a seat moves in the admin console.
            let seats = Set(self.currentClaudeMode?.workSeats?.map(\.account) ?? [])
            if seats != self.claudeCardSeats {
                self.claudeCardSeats = seats
                self.claudeCardOrder = []
            }
            let updatedOrder = self.claudeCardOrder.filter(ordered.contains)
                + ordered.filter { !self.claudeCardOrder.contains($0) }
            if self.claudeCardOrder != updatedOrder { self.claudeCardOrder = updatedOrder }
        }
        if includePanelDetails {
            self.sources = sources
            self._cachedAnalytics = nil
            self._analyticsBuilt = false
            self._cachedProviderCosts.removeAll(keepingCapacity: true)
            self._builtProviderCostKeys.removeAll(keepingCapacity: true)
            self.panelDetailsRevision &+= 1
            if self.tab == .spend { self.refreshScanStatus(now: now) }
        } else {
            if !self.sources.isEmpty { self.sources.removeAll(keepingCapacity: false) }
            if self._cachedAnalytics != nil || self._analyticsBuilt || !self._cachedProviderCosts.isEmpty {
                self._cachedAnalytics = nil
                self._analyticsBuilt = false
                self._cachedProviderCosts.removeAll(keepingCapacity: false)
                self._builtProviderCostKeys.removeAll(keepingCapacity: false)
                self.panelDetailsRevision &+= 1
            }
        }
    }

    /// The configured credit cap applies only to the system login.
    func creditCapForAccount(_ account: UsagePoolForecast.Account) -> UsagePoolCreditCap? {
        self.codexInputs.contains { $0.id == account.id && $0.account.selectionSource == .liveSystem }
            ? self.creditCap : nil
    }

    func creditsBlock(_ account: UsagePoolForecast.Account) -> UsagePoolCredits? {
        UsagePoolCredits(account: account, balance: self.codexAccountCredits[account.id]?.remaining,
                         cap: self.creditCapForAccount(account), now: self.model.now)
    }

    private func buildAnalytics() -> AllAccountsDashboardModel? {
        var privateLabels: [String: String] = [:]
        for (index, account) in self.accounts.enumerated() {
            let slot = "slot:" + account.id.replacingOccurrences(of: "claude:cswap:", with: "")
            let keys = self.accountKeyGroups.first { $0.contains(slot) } ?? [slot]
            for key in keys { privateLabels[key] = "Login \(index + 1)" }
        }
        return AllAccountsDashboardModel.make(
            sources: self.sources, accountLabels: self.accountLabels, accountKeyGroups: self.accountKeyGroups,
            privateAccountLabels: privateLabels, window: self.analyticsWindow, now: self.model.now)
    }

    func selectScenario(_ scenario: UsagePoolForecast.Scenario, for id: String) {
        self.scenarios[id] = scenario
        self.recompute(now: self.model.now)
    }

    private func recompute(now: Date) {
        var newErrors: [String] = []
        func forecast(
            _ provider: UsagePoolForecast.Provider, accounts: [UsagePoolForecast.Account], credits: CodexResetCredits? = nil)
            -> UsagePoolForecast.Result?
        {
            guard !accounts.isEmpty else { return nil }
            if provider == .claude {
                let key = ClaudeForecastCacheKey(
                    accounts: accounts, scenarios: self.scenarios, pace: self.fixturePaces[.claude], now: now)
                if let cached = self._claudeForecastCache, cached.key == key {
                    return cached.result
                }
                do {
                    let result = try UsagePoolForecast.forecast(
                        provider: provider, accounts: accounts, now: now, pace: self.fixturePaces[provider],
                        scenarios: self.scenarios, credits: credits)
                    self._claudeForecastCache = (key, result)
                    return result
                } catch {
                    if accounts.allSatisfy({ $0.refusedSince != nil }) {
                        newErrors.append("Claude unreadable · pace uses last readings")
                    } else {
                        newErrors.append("Claude: a readable weekly clock is needed for a forecast.")
                    }
                    self._claudeForecastCache = nil
                    return nil
                }
            } else {
                let account = accounts[0]
                let key = CodexForecastCacheKey(
                    account: account, scenarios: self.scenarios, pace: self.fixturePaces[.codex],
                    credits: credits, now: now)
                if let cached = self._codexForecastCache[account.id], cached.key == key {
                    return cached.result
                }
                do {
                    let result = try UsagePoolForecast.forecast(
                        provider: provider, accounts: accounts, now: now, pace: self.fixturePaces[provider],
                        scenarios: self.scenarios, credits: credits)
                    self._codexForecastCache[account.id] = (key, result)
                    return result
                } catch {
                    if accounts.allSatisfy({ $0.refusedSince != nil }) {
                        newErrors.append("Codex unreadable · pace uses last readings")
                    } else {
                        newErrors.append("Codex: a readable weekly clock is needed for a forecast.")
                    }
                    self._codexForecastCache.removeValue(forKey: account.id)
                    return nil
                }
            }
        }
        if !self.accounts.isEmpty, self.accounts.allSatisfy({ UsagePoolFleet.isStale($0, now: now) }) {
            newErrors.append("Claude: no fresh reading, so pace and runway wait for one")
        }
        var newCodexAccounts: [UsagePoolForecast.Account] = []
        var newCodexModels: [String: UsagePoolViewModel] = [:]
        var newCodexAccountCredits: [String: CreditsSnapshot] = [:]
        let inputs: [(id: String, name: String?, snapshot: UsageSnapshot?, active: Bool, error: String?, credits: CreditsSnapshot?)]
        if self.codexInputs.isEmpty {
            inputs = self.codexSnapshot.map { [("codex", nil, $0, true, nil, self.codexCredits)] } ?? []
        } else {
            let activeID = UsagePoolViewModel.activeCodexAccountID(
                self.codexInputs, config: self.overflowConfiguration(), now: now, fileExists: self.fileExists)
            inputs = self.codexInputs.map { input in
                let snapshot = input.snapshot ?? (input.account.isActive ? self.codexSnapshot : nil)
                return (input.id, nil, snapshot, input.id == activeID, input.error,
                        input.account.isActive ? self.codexCredits ?? input.credits : input.credits)
            }
        }
        for input in inputs {
            let plan = CodexPlanFormatting.displayName(input.snapshot?.loginMethod(for: .codex))
            let tier = plan ?? "Login"
            let occurrence = newCodexAccounts.filter {
                $0.displayName == tier || $0.displayName.hasPrefix(tier + " ")
            }.count + 1
            let name = tier + (occurrence > 1 ? " \(occurrence)" : "")
            let windows = [input.snapshot?.primary, input.snapshot?.secondary].compactMap { $0 }
            let account = UsagePoolForecast.Account(
                id: input.id, displayName: name.isEmpty ? "Login" : name,
                weekly: windows.first { $0.windowMinutes == 10080 },
                session: windows.first { $0.windowMinutes == 300 }, measuredAt: input.snapshot?.updatedAt,
                refusedSince: input.error == nil ? nil : now, isActive: input.active)
            newCodexAccounts.append(account)
            if let credits = input.credits { newCodexAccountCredits[input.id] = credits }
            let resetCredits = input.snapshot?.codexResetCredits
            newCodexModels[input.id] = UsagePoolViewModel(
                now: now, claude: nil, codex: forecast(.codex, accounts: [account], credits: resetCredits), resetCredits: resetCredits)
        }
        if self.codexAccounts != newCodexAccounts { self.codexAccounts = newCodexAccounts }
        self.codexModels = newCodexModels
        if self.codexAccountCredits != newCodexAccountCredits { self.codexAccountCredits = newCodexAccountCredits }
        let selected = self.codexAccount.flatMap { newCodexModels[$0.id] }
        // Stale logins are never projected: the Claude runway and events use fresh readings only.
        let claudeForecast = forecast(.claude, accounts: self.accounts.filter { !UsagePoolFleet.isStale($0, now: now) })
        if self.errors != newErrors { self.errors = newErrors }
        self.model = UsagePoolViewModel(
            now: now, claude: claudeForecast,
            codex: selected?.codex, resetCredits: selected?.resetCredits,
            claudeAccounts: self.accounts, codexAccounts: self.codexAccounts,
            codexWeeklyHistory: Dictionary(uniqueKeysWithValues: self.codexInputs.map { ($0.id, $0.weeklyHistory) }),
            codexResults: self.codexAccounts.compactMap { newCodexModels[$0.id]?.codex },
            agyUsage: self.geminiEnabled ? self.agyUsage : nil)
    }

    func handleKey(
        _ event: NSEvent, refresh: () -> Void, close: () -> Void, settings: () -> Void) -> Bool
    {
        // Read the key event itself. The session key counters lag events on macOS 27.2.
        guard event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 { close(); return true }
        if modifiers.contains(.command), event.charactersIgnoringModifiers == "," {
            close()
            settings()
            return true
        }
        if let index = StatusItemMenu.providerSelectionIndex(for: event),
           self.tabs.indices.contains(index)
        {
            self.tab = self.tabs[index]
            return true
        }
        if let direction = StatusItemMenu.providerSwitcherTabNavigationDirection(for: event) {
            self.tab = self.tab.moved(direction == .next ? 1 : -1, geminiEnabled: self.geminiEnabled)
            return true
        }
        guard modifiers.isDisjoint(with: [.command, .option, .control]) else { return false }
        switch event.keyCode {
        case 123: self.tab = self.tab.moved(-1, geminiEnabled: self.geminiEnabled)
        case 124: self.tab = self.tab.moved(1, geminiEnabled: self.geminiEnabled)
        default:
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if key == "r" {
                if !event.isARepeat { refresh() }
            }
            else if let number = Int(key), (1...self.tabs.count).contains(number) {
                self.tab = self.tabs[number - 1]
            } else { return false }
        }
        return true
    }

    func eventWording(_ event: UsagePoolForecast.Event) -> String {
        guard let index = self.accounts.firstIndex(where: { $0.id == event.accountID }) else { return event.wording }
        guard self.hideNames || self.accounts[index].displayName.contains("@") else { return event.wording }
        let name = self.name(self.accounts[index], index: index)
        switch event.kind {
        case .topUp: return "\(name) tops up"
        case .switchAccount: return "Switch to \(name) by"
        default: return event.wording
        }
    }

    nonisolated static func displayName(_ name: String, index: Int, hideNames: Bool = false) -> String {
        hideNames || name.contains("@") ? "Login \(index + 1)" : name
    }

    func name(_ account: UsagePoolForecast.Account, index: Int) -> String {
        let accounts = self.codexAccounts.contains { $0.id == account.id } ? self.codexAccounts : self.accounts
        return Self.displayName(
            account.displayName, index: accounts.firstIndex { $0.id == account.id } ?? index, hideNames: self.hideNames)
    }
}

/// Decodes an optional array element by element, dropping elements that fail,
/// so one unexpected value from the switcher cannot empty the whole mode file.
@propertyWrapper
struct LossyList<Element: Decodable>: Decodable {
    var wrappedValue: [Element]?

    init(wrappedValue: [Element]?) { self.wrappedValue = wrappedValue }

    init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if single.decodeNil() { self.wrappedValue = nil; return }
        var container = try decoder.unkeyedContainer()
        var elements: [Element] = []
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                elements.append(element)
            } else {
                _ = try? container.decode(Skip.self)
            }
        }
        self.wrappedValue = elements
    }

    private struct Skip: Decodable {}
}

extension LossyList: Equatable where Element: Equatable {}
extension LossyList: Sendable where Element: Sendable {}

extension KeyedDecodingContainer {
    func decode<Element>(_ type: LossyList<Element>.Type, forKey key: Key) throws -> LossyList<Element> {
        guard let list = try? self.decodeIfPresent(type, forKey: key) else { return .init(wrappedValue: nil) }
        return list
    }
}
