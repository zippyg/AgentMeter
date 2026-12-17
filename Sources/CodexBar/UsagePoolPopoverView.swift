import AppKit
import Charts
import CodexBarCore
import SwiftUI

struct UsagePoolPopoverView: View {
    @Bindable var state: UsagePoolPresentation
    /// The tallest the panel may grow: the room between the menu bar and the Dock, capped at 680pt.
    /// Shorter tabs size to their content; taller ones scroll inside this height.
    var maxHeight: CGFloat = 680
    var refresh: () -> Void = {}
    var settings: () -> Void = {}
    var pairPhone: () -> Void = {}
    var privacyChanged: (Bool) -> Void = { _ in }
    var readLiveAgents: (@Sendable () -> LiveAgentCount?)?
    @State private var didReadLiveAgents = false
    @Environment(\.colorScheme) private var colorScheme
    // Hierarchical styles keep text vibrant on the glass surface and follow Increase Contrast.
    private var secondaryText: HierarchicalShapeStyle { .secondary }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var contentHeight: CGFloat = 0

    private var model: UsagePoolViewModel { self.state.model }
    private var claudeColor: Color { UsageMenuCardView.Model.progressColor(for: .claude) }
    private var codexColor: Color { UsageMenuCardView.Model.progressColor(for: .codex) }

    /// Header height plus a few points: a y inside the tab strip but above every tab glyph.
    static let tabStripProbeY: CGFloat = 41

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("AgentMeter").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button(action: self.refresh) {
                    if self.state.refreshing { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "arrow.clockwise") }
                }
                .buttonStyle(.plain).disabled(self.state.refreshDisabled).accessibilityLabel("Refresh usage")
            }.padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)
            self.tabs
            Divider().padding(.horizontal, 16)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch self.state.tab {
                    case .overview: self.overview
                    case .claude: self.claude
                    case .codex: self.codex
                    case .gemini: self.gemini
                    case .spend: self.spend
                    }
                    ForEach(self.state.errors, id: \.self) { error in
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.subheadline).foregroundStyle(self.secondaryText)
                    }
                }
                // Pinned, not proposed: a relayout after an in-place tab switch lays the scroll content
                // out at its ideal width, and the segmented period picker's ideal is 368pt, which
                // widened Analytics to 424pt and shifted it left. A fixed width makes every open identical.
                .frame(width: Self.panelWidth - 2 * Self.panelMargin, alignment: .leading)
                .padding(.horizontal, Self.panelMargin).padding(.vertical, 12)
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: PoolContentHeightKey.self, value: proxy.size.height)
                })
            }
            .scrollIndicators(.hidden)
            // Ideal height is the content; when space runs short the scroll view gives way first.
            .frame(minHeight: 0, idealHeight: self.contentHeight,
                   maxHeight: self.contentHeight > 0 ? self.contentHeight : .infinity)
            .onPreferenceChange(PoolContentHeightKey.self) { self.contentHeight = $0 }
            Divider()
            HStack {
                Button("Settings…", action: self.settings)
                    .help("Settings, Command comma")
                Button("Pair iPhone", action: self.pairPhone).font(.subheadline)
                Spacer()
                Text("Updated \(self.time(self.model.now))").font(.subheadline).foregroundStyle(self.secondaryText)
            }.buttonStyle(.plain).padding(.horizontal, 16).padding(.vertical, 10)
        }
        .frame(width: Self.panelWidth)
        .frame(maxHeight: self.maxHeight)
        .font(.system(size: 14)).monospacedDigit()
        .foregroundStyle(.primary)
        .animation(self.reduceMotion ? nil : .easeInOut(duration: 0.16), value: self.state.tab)
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            ForEach(Array(self.state.tabs.enumerated()), id: \.element) { index, tab in
                let provider = tab.provider
                let color = provider.map { UsageMenuCardView.Model.progressColor(for: $0) } ?? .primary
                let labelColor = provider.map { provider in
                    let base = ProviderDescriptorRegistry.descriptor(for: provider).branding.color
                    let shade = self.colorScheme == .dark ? 0.8 : 0.45
                    let lift = self.colorScheme == .dark ? 0.2 : 0.0
                    return Color(red: base.red * shade + lift, green: base.green * shade + lift, blue: base.blue * shade + lift)
                } ?? Color.primary
                Button { self.state.tab = tab } label: {
                    VStack(spacing: 4) {
                        if let provider, let image = ProviderBrandIcon.image(for: provider) {
                            Image(nsImage: image).renderingMode(.template).resizable().scaledToFit()
                                .frame(width: 16, height: 16)
                        } else {
                            Image(systemName: tab == .overview ? "square.grid.2x2" : "chart.bar.xaxis")
                                .frame(height: 16)
                        }
                        Text(tab.rawValue).font(.system(size: 12, weight: self.state.tab == tab ? .semibold : .regular))
                            .foregroundStyle(self.state.tab == tab ? AnyShapeStyle(labelColor) : AnyShapeStyle(self.secondaryText))
                    }
                    .foregroundStyle(self.state.tab == tab ? AnyShapeStyle(color) : AnyShapeStyle(self.secondaryText))
                    .frame(maxWidth: .infinity).padding(.vertical, 7)
                    .background(self.state.tab == tab ? color.opacity(0.12) : .clear,
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    // A plain button only hit-tests drawn pixels; without this, clicks between
                    // the icon and the label of an unselected tab fell through.
                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain).accessibilityAddTraits(self.state.tab == tab ? .isSelected : [])
                .help("\(tab.rawValue), Command \(index + 1)")
            }
        }.padding(.horizontal, 10).padding(.bottom, 8)
    }

    @ViewBuilder private var overview: some View {
        self.overallPaceGauge.poolCard().task {
            // The Overview count must notice process exits even when the usage logs are quiet.
            guard let readLiveAgents = self.readLiveAgents else { return }
            while !Task.isCancelled {
                let latest = await Task.detached(priority: .utility, operation: readLiveAgents).value
                guard !Task.isCancelled else { return }
                self.state.liveAgentCount = latest
                self.didReadLiveAgents = true
                try? await Task.sleep(for: .seconds(2))
            }
        }
        self.overviewCard(.claude)
        self.overviewCard(.codex)
        if self.state.geminiEnabled || self.state.agyUsage != nil {
            self.geminiQuotaCard(self.state.agyUsage, colab: self.state.colabUsage)
        }
    }

    @ViewBuilder private var claude: some View {
        self.fleetHeader(.claude)
        if !self.state.accounts.isEmpty {
            if let summary = self.state.claudeSeatSummary {
                Text(summary).font(.system(size: 12)).foregroundStyle(self.secondaryText)
                    .lineLimit(1).minimumScaleFactor(0.85).padding(.horizontal, 4)
            }
            self.loginGroups(self.state.claudeCardRows, tint: self.claudeColor,
                             showsSeatRoles: self.state.showsClaudeSeatRoles)
            VStack(alignment: .leading, spacing: 10) {
                self.bankedResetsTitle(self.model.claudeBankedResetTotal,
                                       help: "Read-only grants; refill scope varies by reset kind.")
                ForEach(Array(self.state.accounts.enumerated()), id: \.element.id) { index, account in
                    if index > 0 { Divider() }
                    let rows = self.model.claudeBankedResets(account)
                    self.bankedResetLogin(name: self.state.name(account, index: index),
                                          count: self.model.claudeResetCount(account), rows: rows ?? [], advice: nil,
                                          detail: self.model.claudeResetDetail(account))
                }
            }.poolCard()
            VStack(alignment: .leading, spacing: 8) {
                self.costLine(.claude)
                if let result = self.model.claude { self.runwayLine(result) }
            }.poolCard()
            self.comingUp.poolCard()
        }
    }

    /// Logins grouped as on the Claude and Codex tabs: usable ones in full, used-up ones with their
    /// return time, and unreadable ones one line each with what was last seen.
    @ViewBuilder func loginGroups(
        _ rows: [UsagePoolAccountRow], tint: Color, showsSeatRoles: Bool = false
    ) -> some View {
        let cards = rows.map {
            ClaudeAccountCard(row: $0, tint: tint, now: self.model.now,
                              seat: showsSeatRoles ? self.state.claudeSeat(for: $0.id) : nil,
                              showsSeatRoles: showsSeatRoles,
                              refreshText: self.state.claudeManualRefreshReadings[$0.id]?
                                  .text(for: $0.measuredAt, now: self.model.now))
        }
        // Keyed by state, so a section keeps its identity when a card moves into or out of it.
        ForEach(Self.loginSections(cards, showsSeatRoles: showsSeatRoles), id: \.first?.group) {
            self.loginSection($0)
        }
    }

    /// One heading per state, in the order usable, used up, can't read. With seat roles the active
    /// login leads the usable section and the rest keep their seat order.
    static func loginSections(_ cards: [ClaudeAccountCard], showsSeatRoles: Bool) -> [[ClaudeAccountCard]] {
        var usable = cards.filter { $0.group == .usable }
        if showsSeatRoles {
            usable = usable.filter(\.row.isActiveLogin) + usable.filter { !$0.row.isActiveLogin }
        }
        return [usable, cards.filter { $0.group == .usedUp }, cards.filter { $0.group == .unreadable }]
            .filter { !$0.isEmpty }
    }

    @ViewBuilder private func loginSection(_ cards: [ClaudeAccountCard]) -> some View {
        switch cards.first?.group {
        case .usable:
            self.loginSectionTitle("Usable")
            ForEach(cards, id: \.row.id) { $0.poolCard() }
        case .usedUp:
            self.loginSectionTitle("Used up")
            ForEach(cards, id: \.row.id) { $0.poolCard() }
        case .unreadable:
            self.loginSectionTitle("Can't read")
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(cards.enumerated()), id: \.element.row.id) { index, card in
                    if index > 0 { Divider() }
                    card
                }
            }.poolCard()
        case nil:
            EmptyView()
        }
    }

    private func loginSectionTitle(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 10.5, weight: .medium)).tracking(0.7)
            .foregroundStyle(self.secondaryText)
            .padding(.horizontal, 4).padding(.bottom, -6)
            .accessibilityAddTraits(.isHeader)
    }

    private var liveAgentSummary: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let count = self.state.liveAgentCount {
                HStack(spacing: 6) {
                    Text("\(count.total.formatted()) agents")
                }
                HStack(alignment: .top, spacing: 12) {
                    self.liveAgentTotal("Claude", count: count.claude, color: self.claudeColor)
                    self.liveAgentTotal("Codex", count: count.codex, color: self.codexColor)
                    self.liveAgentTotal(
                        "Gemini", count: count.gemini, color: UsageMenuCardView.Model.progressColor(for: .gx))
                }
            } else {
                Text(self.didReadLiveAgents || self.readLiveAgents == nil ? "Agents unavailable" : "Counting agents…")
                    .foregroundStyle(self.secondaryText)
            }
        }
        .help(self.liveAgentAccessibility)
    }

    private var liveAgentAccessibility: String {
        guard let count = self.state.liveAgentCount else {
            return self.didReadLiveAgents || self.readLiveAgents == nil ? "Agents unavailable" : "Counting agents"
        }
        let summary = "\(count.total) agents. Claude \(count.claude.sessions) sessions and "
            + "\(count.claude.subagents) subagents. Codex \(count.codex.sessions) sessions and "
            + "\(count.codex.subagents) subagents. Gemini \(count.gemini.sessions) sessions and "
            + "\(count.gemini.subagents) subagents."
        return count.partial ? "\(summary) Observed counts may miss sessions or subagents the Mac cannot detect." : summary
    }

    private func liveAgentTotal(_ engine: String, count: LiveAgentCount.Breakdown, color: Color) -> some View {
        let summary = count.subagents > 0 ? count.summary : count.sessions.formatted()
        return HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(engine) \(summary)")
        }
        .foregroundStyle(self.secondaryText)
    }

    private var overallPaceGauge: some View {
        let providers = [UsageProvider.claude, .codex, .gx]
        let rows = providers.compactMap { provider -> UsagePoolPaceGauge.Row? in
            let available = switch provider {
            case .claude: !self.state.accounts.isEmpty
            case .gx: self.state.geminiEnabled
            default: self.state.codexAccount != nil
            }
            guard available else { return nil }
            let position = self.providerPosition(provider)
            let state = position.map(UsagePoolViewModel.paceState) ?? .unavailable
            let text = if let position, state != .unavailable {
                UsagePoolViewModel.paceShort(position)
            } else if provider == .gx {
                "No weekly reading"
            } else {
                UsagePoolViewModel.paceUnavailableTitle(self.paceAccount(provider), now: self.model.now)
            }
            return .init(provider: provider, text: text, state: state)
        }
        let markers = providers.compactMap { provider in
            self.providerPosition(provider)?.delta.map { UsagePoolPaceGauge.Marker(provider: provider, delta: $0) }
        }
        return UsagePoolPaceGauge(
            title: "Overall pace", status: self.model.overallPaceTitle, state: self.model.overallPaceState,
            markers: markers, rows: rows,
            detail: nil,
            legendTrailing: AnyView(self.liveAgentSummary), legendTrailingAccessibility: self.liveAgentAccessibility)
    }

    private func providerPosition(_ provider: UsageProvider) -> UsagePoolForecast.PacePosition? {
        switch provider {
        case .claude: self.model.claudePosition
        case .gx: self.model.geminiPosition
        default: self.model.codexPosition
        }
    }

    private func paceAccount(_ provider: UsageProvider) -> UsagePoolForecast.Account? {
        provider == .claude ? self.state.activeClaudeAccount : self.state.codexAccount
    }

    private func providerPaceGauge(_ provider: UsageProvider, showsLogins: Bool = true) -> some View {
        let position = self.providerPosition(provider)
        let state = position.map(UsagePoolViewModel.paceState) ?? .unavailable
        return UsagePoolPaceGauge(
            title: "", status: "", state: state, showsHeader: showsLogins,
            markers: position?.delta.map { [.init(provider: provider, delta: $0)] } ?? [],
            detail: state == .unavailable
                ? UsagePoolViewModel.paceUnavailableDetail(self.paceAccount(provider), now: self.model.now) : nil)
    }

    @ViewBuilder
    private func fleetHeader(_ provider: UsageProvider) -> some View {
        let isClaude = provider == .claude
        let accounts = isClaude ? self.state.accounts : self.state.codexAccounts
        if accounts.isEmpty {
            self.empty(isClaude ? "Claude" : "Codex").poolCard()
        } else {
            let fleet = isClaude ? self.state.claudeFleet : self.state.codexFleet
            // A pace gauge only weighs several accounts against each other. With one account its weekly
            // bar already says the same (Zain, 10 Dec 2026). The Overview gauge still counts every provider.
            let pooled = accounts.count > 1
            VStack(alignment: .leading, spacing: 8) {
                self.brand(provider, showsPlan: false, showsPace: pooled)
                UsagePoolFleetStrip(fleet: fleet, now: self.model.now, showsNextTopUp: true) {
                    if pooled {
                        self.providerPaceGauge(provider, showsLogins: false)
                    }
                }
            }.poolCard()
        }
    }

    private func overviewCard(_ provider: UsageProvider) -> some View {
        let isClaude = provider == .claude
        let tint = isClaude ? self.claudeColor : self.codexColor
        let login = self.state.overviewLogin(provider)
        let overflow = isClaude ? self.state.overviewClaudeOverflow : nil
        return VStack(alignment: .leading, spacing: 9) {
            self.overviewHeader(provider, name: login?.name, status: overflow == nil ? .active : .overflow)
            if isClaude, let next = self.state.overviewNextClaudeSeat {
                Text(next).font(.system(size: 12)).foregroundStyle(self.secondaryText)
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
            if let login {
                let barTint = UsagePoolFleet.isStale(login.account, now: self.model.now) ? tint.opacity(0.55) : tint
                if let session = login.session {
                    self.overviewWindow("Session", duration: "5 hour", window: session, tint: barTint)
                }
                if let weekly = login.account.weekly {
                    self.overviewWindow("Weekly", duration: "7 day", window: weekly, tint: barTint)
                }
                if login.session == nil && login.account.weekly == nil {
                    Text("No usage reading").font(.system(size: 12)).foregroundStyle(self.secondaryText)
                }
                if login.account.id == self.state.codexAccount?.id,
                   let text = self.state.codexManualRefreshReading?
                   .text(for: login.account.measuredAt, now: self.model.now)
                {
                    Text(text).font(.system(size: 11)).foregroundStyle(self.secondaryText)
                }
            }
            if let overflow {
                Divider()
                HStack(spacing: 5) {
                    Text("Work seat").foregroundStyle(self.secondaryText)
                    Text(overflow.name).fontWeight(.semibold).truncationMode(.middle)
                    if let window = overflow.window {
                        Text("· \(window) used up").foregroundStyle(self.secondaryText)
                    }
                    Spacer(minLength: 4)
                    if let reset = overflow.reset {
                        Text("back \(self.overviewReset(reset, short: overflow.window == "5h"))")
                            .foregroundStyle(self.overviewBadgeText(.claude, overflow: true)).layoutPriority(1)
                    }
                }
                .font(.system(size: 12)).lineLimit(1).minimumScaleFactor(0.85)
                .accessibilityElement(children: .combine)
            }
        }.poolCard()
    }

    private func overviewHeader(
        _ provider: UsageProvider, name: String?, status: UsagePoolViewModel.QuotaStatus
    ) -> some View {
        let accent = UsageMenuCardView.Model.progressColor(for: provider)
        let overflow = status == .overflow
        let highlighted = status == .active || overflow
        let badgeColor = overflow ? Color.orange : highlighted ? accent : .gray
        return HStack(spacing: 0) {
            self.brand(provider, tint: status == .stale ? .gray : nil)
            if let name {
                HStack(spacing: 6) {
                    Circle().fill(overflow ? Color.orange : highlighted ? .green : .gray)
                        .frame(width: 7, height: 7).accessibilityHidden(true)
                    Text(name).font(.system(size: 13, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle)
                    Text(status.rawValue)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(highlighted
                            ? AnyShapeStyle(self.overviewBadgeText(provider, overflow: overflow))
                            : AnyShapeStyle(self.secondaryText))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(badgeColor.opacity(0.16), in: Capsule())
                        .fixedSize()
                }
                .accessibilityElement(children: .combine)
            } else {
                Text("No active login").font(.system(size: 12)).foregroundStyle(self.secondaryText)
            }
        }
        .frame(minHeight: 22)
    }

    private func overviewBadgeText(_ provider: UsageProvider, overflow: Bool) -> Color {
        let dark = self.colorScheme == .dark
        if overflow {
            return dark ? .orange : Color(red: 0.61, green: 0.27, blue: 0.05)
        }
        let color = ProviderDescriptorRegistry.descriptor(for: provider).branding.color
        let shade = dark ? 0.8 : 0.6
        let lift = dark ? 0.2 : 0
        return Color(red: color.red * shade + lift, green: color.green * shade + lift, blue: color.blue * shade + lift)
    }

    private func overviewWindow(
        _ title: String, duration: String, window: RateWindow, tint: Color,
        geminiStatus: UsagePoolViewModel.QuotaStatus? = nil
    ) -> some View {
        let steady = geminiStatus == .stale ? nil : UsagePoolViewModel.steadyPercent(window, now: self.model.now)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).fontWeight(.medium)
                Spacer()
                if geminiStatus != nil, let steady {
                    let pace = Int((window.usedPercent - steady).rounded())
                    ClaudeAccountCard.paceChip(pace, colorScheme: self.colorScheme)
                        .accessibilityLabel(ClaudeAccountCard.paceHelp(pace))
                }
                Text("\(Int(window.usedPercent.rounded()))% used").font(.system(size: 12))
            }
            .frame(minHeight: 19)
            UsageProgressBar(percent: window.usedPercent, tint: tint, accessibilityLabel: title,
                             pacePercent: steady)
                .accessibilityHidden(true)
            HStack {
                Text(duration)
                Spacer()
                if let reset = window.resetsAt {
                    if reset > self.model.now {
                        let short = window.windowMinutes == 300
                        let text = self.overviewReset(reset, short: short, london: geminiStatus != nil)
                        Text("Resets \(text)")
                    } else {
                        Text("Awaiting read")
                    }
                } else if window.windowMinutes == 300 {
                    Text("Not started · starts on first use")
                }
            }
            .font(.system(size: 12)).foregroundStyle(self.secondaryText)
            .frame(minHeight: 17)
        }
        .accessibilityElement(children: .combine)
    }

    private func overviewReset(_ date: Date, short: Bool, london: Bool = false) -> String {
        UsagePoolViewModel.overviewReset(date, short: short, now: self.model.now, london: london)
    }

    func geminiQuotaCard(_ usage: AgyUsage?, colab: ColabUsage? = nil) -> some View {
        let status = UsagePoolViewModel.geminiQuotaStatus(usage, now: self.model.now)
        let accent = UsageMenuCardView.Model.progressColor(for: .gx)
        let tint = status == .stale ? accent.opacity(0.55) : accent
        return VStack(alignment: .leading, spacing: 9) {
            self.overviewHeader(.gx, name: "Ultra", status: status)
            if let session = usage?.windows?.fiveHour {
                self.overviewWindow("Session", duration: "5 hour", window: .init(
                    usedPercent: session.used * 100, windowMinutes: 300, resetsAt: session.resetsAt, resetDescription: nil),
                    tint: tint, geminiStatus: status)
            }
            if let weekly = usage?.windows?.weekly {
                self.overviewWindow("Weekly", duration: "7 day", window: .init(
                    usedPercent: weekly.used * 100, windowMinutes: 10080, resetsAt: weekly.resetsAt, resetDescription: nil),
                    tint: tint, geminiStatus: status)
            }
            if let colab, let reading = colab.reading {
                let age = reading.ageLabel(now: self.model.now)
                let freshness = age.map { " · \($0)" } ?? (colab.status == .current ? "" : " (cached)")
                Text("Colab · \(ColabReading.units(reading.balance)) units left\(freshness)")
                    .font(.system(size: 12)).foregroundStyle(self.secondaryText)
            }
        }
        .foregroundStyle(status == .stale ? .secondary : .primary)
        .poolCard()
    }

    @ViewBuilder private var codex: some View {
        self.fleetHeader(.codex)
        ForEach(self.model.codexSections) { section in
            if section == .status {
                self.loginGroups(self.model.orderedCodexAccounts.enumerated().map { index, account in
                    self.model.codexRow(account, name: self.state.name(account, index: index))
                }, tint: self.codexColor)
            } else {
            VStack(alignment: .leading, spacing: 10) {
                switch section {
                case .status:
                    EmptyView()
                case .bankedResets:
                    self.bankedResetsTitle(
                        "\(self.state.codexModels.values.reduce(0) { $0 + $1.bankedResetCount })",
                        help: "Resets are read-only; pace assumes a full weekly allowance.")
                    ForEach(Array(self.model.orderedCodexAccounts.enumerated()), id: \.element.id) { index, account in
                        if index > 0 { Divider() }
                        if let model = self.state.codexModels[account.id] {
                            self.bankedResets(model, name: self.state.name(account, index: index))
                        }
                    }
                case .accountDetails:
                    Text(section.rawValue).fontWeight(.semibold)
                    ForEach(Array(self.model.orderedCodexAccounts.enumerated()), id: \.element.id) { index, account in
                        if index > 0 { Divider() }
                        Text(self.state.name(account, index: index)).fontWeight(.medium)
                        if self.state.codexAccountCredits[account.id] == nil {
                            Text("No credits reported.").font(.subheadline).foregroundStyle(self.secondaryText)
                        }
                        self.creditsRow(self.state.codexAccountCredits[account.id], canPurchase: account.isActive,
                                        cap: self.state.creditCapForAccount(account))
                    }
                    Divider()
                    Text("All Codex accounts on this Mac").fontWeight(.medium)
                    self.costLine(.codex)
                    Text("Local spend history is not split by account.")
                        .font(.subheadline).foregroundStyle(self.secondaryText)
                }
            }.poolCard()
            }
        }
    }

    @ViewBuilder var gemini: some View {
        let tint = UsageMenuCardView.Model.progressColor(for: .gx)
        self.geminiQuotaCard(self.state.agyUsage)
        self.loginSectionTitle("API key (overflow)")
        VStack(alignment: .leading, spacing: 9) {
            if let budget = self.state.geminiBudget {
                if let reading = self.state.geminiUsageReading,
                   let text = reading.text(for: budget.updatedAt, now: self.model.now)
                {
                    Text(text)
                        .font(.system(size: 11)).foregroundStyle(self.secondaryText)
                }
                let percent = budget.limit > 0 ? min(100, budget.used / budget.limit * 100) : 100
                let remaining = Self.geminiUSD(max(0, budget.limit - budget.used))
                self.geminiAPIMeter("Monthly budget", percent: percent, tint: tint,
                                 amount: "\(Self.geminiUSD(budget.used)) of \(Self.geminiUSD(budget.limit)) · \(remaining) left")
                if let reset = budget.resetsAt {
                    Text("Resets \(Self.geminiDate(reset, format: "d MMM yyyy"))")
                        .font(.system(size: 12)).foregroundStyle(self.secondaryText)
                }
            } else {
                Text("No local gx spend ledger reading.").foregroundStyle(self.secondaryText)
            }
            Divider()
            self.costLine(.gx)
        }.poolCard()

        VStack(alignment: .leading, spacing: 9) {
            if let billing = self.state.geminiBilling {
                self.geminiAPIMeter("Credit", percent: billing.creditUsedPercent, tint: tint, amount:
                    "\(Self.geminiUSD(billing.creditRemainingUSD)) left of \(Self.geminiUSD(billing.creditTotalUSD))")
                Text("Expires \(Self.geminiDate(billing.creditExpires, format: "d MMM yyyy"))"
                    + " · as of \(Self.geminiDate(billing.asOf, format: "d MMM HH:mm", timeZone: .current))")
                    .font(.system(size: 12)).foregroundStyle(self.secondaryText)
                if let estimate = billing.monthCostUSD {
                    Text("Google estimate: \(Self.geminiUSD(estimate))")
                        .font(.system(size: 12)).foregroundStyle(self.secondaryText)
                }
            } else {
                Text("No Google credit data.").foregroundStyle(self.secondaryText)
            }
        }.poolCard()
        if let colab = self.state.colabUsage {
            self.loginSectionTitle("Colab (compute units)")
            self.colabCard(colab, tint: tint)
        }
    }

    private func colabCard(_ colab: ColabUsage, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Compute units").fontWeight(.medium)
                Spacer()
                if let reading = colab.reading {
                    let age = reading.ageLabel(now: self.model.now)
                    let activity = reading.assignments > 0 ? "\(reading.assignments) running" : "Idle"
                    HStack(spacing: 5) {
                        if reading.assignments > 0 {
                            Circle().fill(age == nil ? Color.green : Color.secondary)
                                .frame(width: 7, height: 7).accessibilityHidden(true)
                        }
                        Text(age.map { "\(activity) · \($0)" } ?? activity)
                            .foregroundStyle(reading.assignments > 0 && age == nil
                                ? AnyShapeStyle(.primary) : AnyShapeStyle(self.secondaryText))
                    }.font(.system(size: 12))
                }
            }.frame(minHeight: 19)
            if let reading = colab.reading {
                Text("\(ColabReading.units(reading.balance)) units left")
                    .font(.system(size: 18, weight: .semibold)).monospacedDigit()
                if reading.assignments > 0 {
                    let rate = "\(ColabReading.units(reading.rate)) units/h"
                    let hours = reading.balance / reading.rate
                    let hoursFormat = FloatingPointFormatStyle<Double>.number
                        .precision(.fractionLength(hours < 1 ? 1 : 0))
                    let runway = hours.isFinite ? " · about \(hours.formatted(hoursFormat)) h left at this rate" : ""
                    Text(rate + runway).font(.system(size: 12)).foregroundStyle(self.secondaryText)
                }
                if let summary = colab.session?.summary(for: reading, now: self.model.now) {
                    Text(summary).font(.system(size: 12)).foregroundStyle(self.secondaryText)
                }
            }
            if let message = colab.status.message {
                Text(message).font(.system(size: 11)).foregroundStyle(self.secondaryText)
            }
            Divider()
            self.colabUsageChart(colab, tint: tint)
        }.poolCard()
    }

    private func colabUsageChart(_ colab: ColabUsage, tint: Color) -> some View {
        let days = colab.days
        let now = self.model.now
        let calendar = Calendar.current
        let today = AllAccountsDashboardModel.dayKey(from: now)
        let domain = (-29...0).compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: now).map(AllAccountsDashboardModel.dayKey(from:))
        }
        let total = ColabReading.units(days.reduce(0) { $0 + $1.units })
        let historyLabel = if !days.isEmpty {
            "30 days: \(total) units"
        } else if colab.reading != nil {
            "No readings in the last 30 days"
        } else {
            "No local history"
        }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text("Units used").font(.subheadline).fontWeight(.medium)
                Spacer()
                Text(historyLabel)
                    .font(.subheadline).foregroundStyle(self.secondaryText)
            }
            if !days.isEmpty {
                self.dailyUsageBars(
                    days.map { ($0.id, $0.units) }, domain: domain, highlight: today,
                    tint: tint, valueLabel: "Compute units")
                    .accessibilityLabel("Daily Colab compute units used, last 30 days")
                HStack {
                    Text(domain.first.map(UsagePoolViewModel.axisDateText) ?? "")
                    Spacer()
                    if let reading = days.last(where: { $0.id == today }) {
                        Text("Today \(ColabReading.units(reading.units)) units")
                    } else {
                        Text(UsagePoolViewModel.axisDateText(today))
                    }
                }.font(.system(size: 11)).foregroundStyle(self.secondaryText)
            }
        }
    }

    private func geminiAPIMeter(_ title: String, percent: Double, tint: Color, amount: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).fontWeight(.medium)
                Spacer()
                Text("\(Int(percent.rounded()))% used").font(.system(size: 12))
            }
            .frame(minHeight: 19)
            UsageProgressBar(percent: percent, tint: tint, accessibilityLabel: title)
                .accessibilityHidden(true)
            Text(amount).font(.system(size: 12)).foregroundStyle(self.secondaryText)
        }
    }

    private static func geminiUSD(_ amount: Double) -> String {
        amount.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US"))
            .precision(.fractionLength(amount == amount.rounded() ? 0 : 2)))
    }

    private static func geminiDate(
        _ date: Date, format: String, timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!) -> String
    {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    private func bankedResetsTitle(_ total: String, help: String) -> some View {
        HStack {
            Text("Banked resets").font(.system(size: 14, weight: .semibold)).help(help)
            Spacer()
            Text(total).foregroundStyle(self.secondaryText)
        }
    }

    @ViewBuilder private func bankedResets(_ model: UsagePoolViewModel, name: String) -> some View {
        self.bankedResetLogin(name: name, count: model.bankedResetCount,
                              rows: model.bankedResets, advice: model.codexResetAdvice)
        if let result = model.codex, result.unplannedCreditCount > 0 {
            Text("\(result.unplannedCreditCount) more, no details")
                .font(.system(size: 12)).foregroundStyle(self.secondaryText)
        }
    }

    @ViewBuilder private func bankedResetLogin(
        name: String, count: Int?, rows: [UsagePoolViewModel.BankedReset], advice: String?,
        detail: String? = nil) -> some View
    {
        HStack {
            Text(name).font(.system(size: 14, weight: .medium))
            Spacer()
            Text(count.map { $0 == 0 ? "None" : "\($0)" } ?? "Unknown")
                .foregroundStyle(self.secondaryText)
        }
        if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(self.secondaryText) }
        ForEach(rows, id: \.number) { reset in
            HStack(spacing: 6) {
                Text(reset.title).foregroundStyle(self.secondaryText)
                if let redemption = reset.redemption {
                    Text("\(Int(redemption.valuePercent.rounded()))%").foregroundStyle(self.secondaryText)
                }
                let kind = reset.availability.map { "\(reset.kind ?? "Reset") · \($0)" } ?? reset.kind
                Text(kind ?? advice ?? reset.redemption.map { UsagePoolViewModel.resetUseText($0.at, now: self.model.now) } ?? "No redeem time")
                Spacer(minLength: 0)
                Text(reset.expiresAt.map { "Expires \(self.time($0))" } ?? "No expiry")
                    .foregroundStyle(self.secondaryText)
            }
            .font(.system(size: 12)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
            .help(reset.redemption?.paceToUseBeforeExpiry.map {
                String(format: "Use %.1f%% per hour before expiry", $0)
            } ?? "")
        }
    }

    @ViewBuilder var creditsRow: some View {
        self.creditsRow(self.state.codexCredits, canPurchase: true, cap: nil)
    }

    @ViewBuilder private func creditsRow(_ snapshot: CreditsSnapshot?, canPurchase: Bool,
                                         cap: UsagePoolCreditCap?) -> some View {
        if let credits = snapshot {
            VStack(alignment: .leading, spacing: 5) {
                Text("Credits").font(.system(size: 14)).fontWeight(.medium).foregroundStyle(Color.primary)
                Text(credits.remaining.formatted(.number.precision(.fractionLength(0...2))) + " credits left")
                    .monospacedDigit()
                if cap != nil, let accountCap = UsagePoolCredits(balance: credits.remaining, cap: cap) {
                    UsagePoolCreditsView(credits: accountCap, tint: self.codexColor, showsBalance: false)
                }
                if !credits.events.isEmpty {
                    let used = credits.events.reduce(0) { $0 + $1.creditsUsed }
                    Text("Used so far: \(used.formatted()) credits")
                }
                if canPurchase, let url = self.state.creditsPurchaseURL {
                    Link("Buy credits…", destination: url).foregroundStyle(.link)
                }
            }.font(.subheadline).foregroundStyle(self.secondaryText)
        }
    }

    /// Same insets as every other tab: each block sits in a card, 12pt inside the 16pt panel margin.
    @ViewBuilder private var spend: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Usage & spend").fontWeight(.semibold)
                Spacer()
                Toggle("Hide names", isOn: self.$state.hideNames).toggleStyle(.switch).controlSize(.mini)
                    .onChange(of: self.state.hideNames) { _, value in self.privacyChanged(value) }
            }
            Picker("Period", selection: self.$state.analyticsWindow) {
                ForEach(AllAccountsDashboardModel.Window.allCases) { window in Text(window.rawValue).tag(window) }
            }.pickerStyle(.segmented).labelsHidden()
            // At regular size the control's ideal width is 368pt, wider than the 324pt card, and a
            // relayout let it draw at that width. At small size its ideal is 316pt, so it always fits.
            .controlSize(.small)
            .frame(width: Self.analyticsCardWidth)
        }.poolCard()
        VStack(alignment: .leading, spacing: 10) {
            if let analytics = self.state.analytics {
                AllAccountsUsageCard(
                    model: analytics, width: Self.analyticsCardWidth, showsDetails: true, hideNames: self.state.hideNames)
                if let oldest = self.state.cachedCostDates.values.min() {
                    Text("Oldest cached total: \(oldest.formatted(.relative(presentation: .named)))")
                        .font(.caption).foregroundStyle(self.secondaryText)
                }
            } else {
                Text("No local usage history yet.").foregroundStyle(self.secondaryText)
            }
        }.poolCard()
        if !self.state.scanStatus.isEmpty {
            // Skipped or unreadable logs are reported as counts, never as missing tokens.
            VStack(alignment: .leading, spacing: 6) {
                ForEach(self.state.scanStatus, id: \.provider) { status in
                    Label(UsagePoolPresentation.scanStatusText(status),
                          systemImage: status.unread + status.skipped > 0 ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(.caption).foregroundStyle(self.secondaryText)
                }
            }.poolCard()
        }
    }

    static let panelWidth: CGFloat = 380
    static let panelMargin: CGFloat = 16
    /// The panel, less its margins and a card's 12pt insets on each side.
    static let analyticsCardWidth: CGFloat = panelWidth - 2 * panelMargin - 2 * 12

    static func codexRowName(plan: String?) -> String {
        plan.flatMap { $0.isEmpty ? nil : $0 } ?? "Login"
    }

    private func brand(
        _ provider: UsageProvider, showsPlan: Bool = false, showsPace: Bool = false, tint: Color? = nil) -> some View
    {
        HStack(spacing: 7) {
            if let image = ProviderBrandIcon.image(for: provider) {
                Image(nsImage: image).renderingMode(.template).resizable().scaledToFit()
                    .frame(width: 18, height: 18)
                    .foregroundStyle(tint ?? UsageMenuCardView.Model.progressColor(for: provider)).accessibilityHidden(true)
            }
            Text(provider == .gx ? "Gemini" : provider == .claude ? "Claude" : "Codex")
                .font(.system(size: 16, weight: .semibold))
            Spacer()
            if showsPace {
                let position = self.providerPosition(provider)
                let state = position.map(UsagePoolViewModel.paceState) ?? .unavailable
                Image(systemName: UsagePoolPaceGauge.symbol(state)).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(UsagePoolPaceGauge.color(state))
                Text(position.map(UsagePoolViewModel.paceTitle)
                    ?? UsagePoolViewModel.paceUnavailableTitle(self.paceAccount(provider), now: self.model.now))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(UsagePoolPaceGauge.color(state))
            }
        }
    }

    /// Thirty days of API-equivalent cost as a small daily bar chart, today highlighted.
    private func costLine(_ provider: UsageProvider) -> some View {
        let tint = UsageMenuCardView.Model.progressColor(for: provider)
        let cost = self.state.providerCost(for: provider)
        let daily = cost?.days.map { (id: $0.id, cost: $0.costs.reduce(0, +)) } ?? []
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(provider == .gx ? "API spend" : "API-equivalent").font(.subheadline).fontWeight(.medium)
                Spacer()
                if let cost {
                    Text("30 days: \(UsageFormatter.tokenCountString(cost.tokens)) tokens · \(UsageFormatter.usdString(cost.cost))")
                        .font(.subheadline).foregroundStyle(self.secondaryText)
                } else { Text("No local history").font(.subheadline).foregroundStyle(self.secondaryText) }
            }
            if cost != nil, let date = self.state.cachedCostDates[provider] {
                Text("Cached \(date.formatted(.relative(presentation: .named)))")
                    .font(.caption).foregroundStyle(self.secondaryText)
            }
            if let cost, cost.cost > 0 {
                self.dailyUsageBars(
                    daily.map { ($0.id, $0.cost) }, domain: cost.chartDomain, highlight: daily.last?.id,
                    tint: tint, valueLabel: "Cost")
                .accessibilityLabel("Daily \(provider == .gx ? "Gemini API" : "API-equivalent") cost, last 30 days")
                HStack {
                    Text(cost.days.first.map { UsagePoolViewModel.axisDateText($0.id) } ?? "")
                    Spacer()
                    Text("Today \(UsageFormatter.usdString(daily.last?.cost ?? 0))")
                }
                .font(.system(size: 11)).foregroundStyle(self.secondaryText)
            }
        }
    }

    private func dailyUsageBars(
        _ days: [(id: String, value: Double)], domain: [String], highlight: String?, tint: Color, valueLabel: String
    ) -> some View {
        Chart(days, id: \.id) { day in
            BarMark(x: .value("Day", day.id), y: .value(valueLabel, day.value), width: .ratio(0.7))
                .foregroundStyle(tint.opacity(day.id == highlight ? 1 : 0.55))
                .cornerRadius(1.5)
        }
        .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
        .chartXScale(domain: domain)
        .frame(height: 34)
    }

    @ViewBuilder private func runwayLine(_ result: UsagePoolForecast.Result) -> some View {
        if result.assumptions.pace != nil {
            Text("On its own: \(UsagePoolViewModel.runway(result.ownRunwayUntil, result: result, now: self.model.now)) · If you act: \(UsagePoolViewModel.runway(result.actingRunwayUntil, result: result, now: self.model.now))")
            .font(.subheadline).foregroundStyle(self.secondaryText)
        }
    }

    @ViewBuilder private func expiryNotice(_ model: UsagePoolViewModel) -> some View {
        if let reset = model.expiringReset {
            Label("Codex reset expires \(self.time(reset.expiresAt ?? reset.at))",
                  systemImage: "clock.badge.exclamationmark")
                .font(.subheadline).foregroundStyle(self.secondaryText)
        } else if let credit = model.expiringCredit, let expiry = credit.expiresAt {
            Label("Codex reset expires \(self.time(expiry)). No redeem time.", systemImage: "clock.badge.exclamationmark")
                .font(.subheadline).foregroundStyle(self.secondaryText)
        }
    }

    private var comingUp: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Coming up").fontWeight(.medium)
            ForEach(Array((self.model.claude?.comingUp ?? []).enumerated()), id: \.offset) { _, event in
                HStack(alignment: .firstTextBaseline) {
                    Text(self.state.eventWording(event))
                    Spacer()
                    Text(self.time(event.at)).foregroundStyle(self.secondaryText)
                }.font(.subheadline).accessibilityElement(children: .combine)
            }
            if self.model.claude?.comingUp.isEmpty != false { Text("No scheduled actions yet.").font(.subheadline).foregroundStyle(self.secondaryText) }
        }
    }

    private func time(_ date: Date) -> String { UsagePoolViewModel.dateText(date, now: self.model.now) }
    private func empty(_ provider: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("\(provider) unavailable").fontWeight(.medium)
            Text("Check Settings").font(.subheadline).foregroundStyle(self.secondaryText)
        }
    }
}

private struct PoolContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private extension View {
    /// A quiet grouped platter on the single panel glass; a fill, never a second glass layer.
    func poolCard() -> some View {
        self.frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct UsagePoolAccountDot: View {
    let status: UsagePoolAccountRow.Status
    var hasReading = false

    var color: Color {
        switch self.status {
        case .active: .green
        case .idle: .secondary
        case .stale: self.hasReading ? .secondary : .red.opacity(0.75)
        }
    }
    var label: String {
        switch self.status {
        case .active: "Active account"
        case .idle: "Not active"
        case .stale: self.hasReading ? "Not read" : "Never read"
        }
    }

    var body: some View {
        Circle().fill(self.color).frame(width: 7, height: 7)
            .accessibilityLabel(self.label)
    }
}
