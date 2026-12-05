import SwiftUI
import UniformTypeIdentifiers
import WidgetKit

#if canImport(ActivityKit)
import ActivityKit
#endif

private enum AgentMeterAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { self.rawValue }

    var title: String {
        switch self {
        case .system:
            "System"
        case .light:
            "Light"
        case .dark:
            "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system:
            nil
        case .light:
            .light
        case .dark:
            .dark
        }
    }
}

struct AgentMeterDashboardView: View {
    private static let pairingCodeAlphabet = Set("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    private static let pairingCodeLength = 12

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage(AgentMeterPhoneSettings.usageRangeKey, store: AgentMeterPhoneSettings.sharedDefaults)
    private var usageRangeRawValue = AgentMeterUsageRange.currentSession.rawValue
    @AppStorage(AgentMeterPhoneSettings.appearanceKey, store: AgentMeterPhoneSettings.sharedDefaults)
    private var appearanceRawValue = AgentMeterAppearance.system.rawValue
    @StateObject private var model = AgentMeterSnapshotModel()
    @State private var activityStatus = "Not running"
    @State private var isImportingSnapshot = false
    @State private var pairingCode = ""
    #if DEBUG
    @State private var didHandleLaunchAutomation = false
    private static let autostartLiveActivityEnvironmentKey = "AGENTMETER_AUTOSTART_LIVE_ACTIVITY"
    #endif

    private var snapshot: AgentMeterPhoneSnapshot {
        self.model.snapshot
    }

    private var selectedRange: AgentMeterUsageRange {
        AgentMeterUsageRange(rawValue: self.usageRangeRawValue) ?? .currentSession
    }

    private var selectedAppearance: AgentMeterAppearance {
        AgentMeterAppearance(rawValue: self.appearanceRawValue) ?? .system
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            self.dashboard(referenceDate: context.date)
        }
        .onChange(of: self.scenePhase, initial: true) { _, phase in
            self.model.setForeground(phase == .active)
        }
    }

    private func dashboard(referenceDate: Date) -> some View {
        let insights = AgentMeterPhoneInsights(snapshot: self.snapshot, referenceDate: referenceDate)
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        self.summaryHeader(referenceDate: context.date)
                    }
                    pairingPanel
                    self.liveDetails(referenceDate: referenceDate)
                    UsageRangePicker(selection: self.$usageRangeRawValue)
                    InsightsGrid(
                        insights: insights,
                        range: self.selectedRange,
                        referenceDate: referenceDate)
                    providerGrid(referenceDate: referenceDate)
                    liveActivityControls
                }
                .padding(18)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("AgentMeter")
            .preferredColorScheme(self.selectedAppearance.colorScheme)
            .onAppear {
                self.handleLaunchAutomationIfNeeded()
            }
            .onOpenURL { url in
                if self.model.handlePairingURL(url) {
                    return
                }
                if self.model.importSnapshot(from: url) {
                    WidgetCenter.shared.reloadAllTimelines()
                }
            }
            .onChange(of: self.snapshot.snapshotSequence) { _, _ in
                self.updateLiveActivitySilently()
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Picker("Appearance", selection: self.$appearanceRawValue) {
                            ForEach(AgentMeterAppearance.allCases) { appearance in
                                Text(appearance.title).tag(appearance.rawValue)
                            }
                        }
                    } label: {
                        Image(systemName: "circle.lefthalf.filled")
                    }
                    Button {
                        self.isImportingSnapshot = true
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                    }
                    Button {
                        self.model.refreshFromBridgeOrCache()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .fileImporter(
                isPresented: self.$isImportingSnapshot,
                allowedContentTypes: [.json],
                allowsMultipleSelection: false
            ) { result in
                if case let .success(urls) = result,
                   let url = urls.first,
                   self.model.importSnapshot(from: url) {
                    WidgetCenter.shared.reloadAllTimelines()
                }
            }
        }
    }

    private func summaryHeader(referenceDate: Date) -> some View {
        let status = self.statusText(at: referenceDate)
        let title = HStack(spacing: 10) {
            AgentMeterIdentityMark(size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text("Claude + Codex").font(.headline)
                if !self.snapshot.isEmpty {
                    Text(self.model.bridgeStatus.updateLabel(snapshotDate: self.snapshot.generatedAt, now: referenceDate))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        return VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    title.fixedSize()
                    Spacer()
                    self.statusPill(status)
                }
                VStack(alignment: .leading, spacing: 8) {
                    title
                    self.statusPill(status)
                }
            }
            Label(self.model.sourceMessage, systemImage: self.snapshot.isSampleData || self.snapshot.isEmpty ? "exclamationmark.triangle" : "externaldrive")
                .font(.footnote)
                .foregroundStyle(self.snapshot.isSampleData || self.snapshot.isEmpty ? .orange : .secondary)
            Label(self.model.bridgeMessage, systemImage: "antenna.radiowaves.left.and.right")
                .font(.footnote)
                .foregroundStyle(self.model.bridgeMessage.hasPrefix("Live") ? .green : .secondary)
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private var pairingPanel: some View {
        if let invitation = self.model.pendingPairingInvitation {
            VStack(alignment: .leading, spacing: 10) {
                Text("Pair \(invitation.serviceName)")
                    .font(.headline)
                Text("Enter the one-time code shown on your Mac.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                HStack {
                    TextField("Code", text: self.$pairingCode)
                        .textContentType(.oneTimeCode)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .textFieldStyle(.roundedBorder)
                    Button("Pair") {
                        self.model.completePendingPairing(code: self.pairingCode)
                        self.pairingCode = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(self.model.isCompletingPairing || self.normalizedPairingCode.count != Self.pairingCodeLength)
                    Button("Cancel") {
                        self.pairingCode = ""
                        self.model.cancelPendingPairing()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(.background, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var normalizedPairingCode: String {
        self.pairingCode.uppercased().filter { character in
            Self.pairingCodeAlphabet.contains(character)
        }
    }

    private func statusPill(_ status: String) -> some View {
        let tint: Color = switch status {
        case "Live": .green
        case "Stale", "Sample", "No data": .orange
        case "Partial": .yellow
        default: .secondary
        }
        return Text(status)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(tint.opacity(0.18), in: Capsule())
            .foregroundStyle(tint)
    }

    private func statusText(at now: Date) -> String {
        if self.snapshot.isEmpty { return "No data" }
        if self.snapshot.isSampleData { return "Sample" }
        let received = self.model.bridgeStatus.lastReceivedAt != nil
        if self.snapshot.isStale(reference: now) || (received && self.model.bridgeStatus.isStale(at: now)) {
            return "Stale"
        }
        if self.snapshot.hasStaleProvider(reference: now) { return "Partial" }
        return received ? "Live" : "Cached"
    }

    @ViewBuilder
    private func liveDetails(referenceDate: Date) -> some View {
        if let agents = self.snapshot.agents {
            VStack(alignment: .leading, spacing: 8) {
                Text("Agents").font(.headline).accessibilityAddTraits(.isHeader)
                self.agentRow("Claude", count: agents.claude, tint: AgentMeterProviderAsset.claudeTint)
                self.agentRow("Codex", count: agents.codex, tint: AgentMeterProviderAsset.codexTint)
                if agents.partial {
                    Text("Observed").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(.background, in: RoundedRectangle(cornerRadius: 8))
        }
        if let seats = self.snapshot.workSeats, !seats.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Work seats").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(seats) { seat in
                    WorkSeatCard(seat: seat, referenceDate: referenceDate)
                }
            }
        }
        if let event = self.snapshot.lastSwitch {
            VStack(alignment: .leading, spacing: 4) {
                Text("Last switch").font(.headline).accessibilityAddTraits(.isHeader)
                Text(event.summary)
                Text("\(AgentMeterFormat.clock(Date(timeIntervalSince1970: event.at), from: referenceDate)) · \(event.reason)")
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(.background, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func agentRow(_ name: String, count: AgentMeterPhoneAgents.Engine, tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(tint).frame(width: 7, height: 7).accessibilityHidden(true)
            Text("\(name) \(count.working.formatted()) working · \(count.open.formatted()) open")
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline)
    }

    private func providerGrid(referenceDate: Date) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: self.providerCardMinimumWidth), spacing: 12)], spacing: 12) {
            ForEach(self.snapshot.providers) { provider in
                ProviderCard(provider: provider, range: self.selectedRange, referenceDate: referenceDate)
            }
        }
    }

    private var providerCardMinimumWidth: CGFloat {
        self.dynamicTypeSize.isAccessibilitySize ? 260 : 275
    }

    @ViewBuilder
    private var liveActivityControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Live Activity")
                .font(.headline)
            Text(self.activityStatus)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack {
                Button("Start") {
                    self.startLiveActivity()
                }
                .buttonStyle(.borderedProminent)
                Button("Update") {
                    self.updateLiveActivity()
                }
                .buttonStyle(.bordered)
                Button("End") {
                    self.endLiveActivity()
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
    }

    private func handleLaunchAutomationIfNeeded() {
        #if DEBUG
        guard !self.didHandleLaunchAutomation,
              Self.isEnabled(ProcessInfo.processInfo.environment[Self.autostartLiveActivityEnvironmentKey])
        else {
            return
        }
        self.didHandleLaunchAutomation = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            self.startLiveActivity()
        }
        #endif
    }

    #if DEBUG
    private static func isEnabled(_ raw: String?) -> Bool {
        guard let raw else { return false }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on", "enabled":
            return true
        default:
            return false
        }
    }
    #endif

    private func startLiveActivity() {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else {
            self.activityStatus = "Requires iOS 16.2 or later"
            return
        }
        Task {
            do {
                let state = AgentMeterActivityAttributes.ContentState(
                    snapshot: AgentMeterActivitySnapshot(snapshot: self.snapshot),
                    updatedAt: Date())
                for activity in Activity<AgentMeterActivityAttributes>.activities {
                    await activity.end(
                        ActivityContent(state: state, staleDate: Date()),
                        dismissalPolicy: .immediate)
                }
                _ = try Activity<AgentMeterActivityAttributes>.request(
                    attributes: AgentMeterActivityAttributes(title: "AgentMeter"),
                    content: ActivityContent(state: state, staleDate: self.snapshot.generatedAt.addingTimeInterval(15 * 60)),
                    pushType: nil)
                self.activityStatus = "Running locally (1 activity)"
            } catch {
                self.activityStatus = "Start failed: \(error.localizedDescription)"
            }
        }
        #else
        self.activityStatus = "ActivityKit unavailable"
        #endif
    }

    private func updateLiveActivity() {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else {
            self.activityStatus = "Requires iOS 16.2 or later"
            return
        }
        Task {
            let state = AgentMeterActivityAttributes.ContentState(
                snapshot: AgentMeterActivitySnapshot(snapshot: self.snapshot),
                updatedAt: Date())
            let activities = Activity<AgentMeterActivityAttributes>.activities
            guard !activities.isEmpty else {
                self.activityStatus = "No running activity"
                return
            }
            for activity in activities {
                await activity.update(ActivityContent(
                    state: state,
                    staleDate: self.snapshot.generatedAt.addingTimeInterval(15 * 60)))
            }
            self.activityStatus = "Updated \(Self.activityCountText(activities.count))"
        }
        #else
        self.activityStatus = "ActivityKit unavailable"
        #endif
    }

    private func updateLiveActivitySilently() {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        Task {
            let activities = Activity<AgentMeterActivityAttributes>.activities
            guard !activities.isEmpty else { return }
            let state = AgentMeterActivityAttributes.ContentState(
                snapshot: AgentMeterActivitySnapshot(snapshot: self.snapshot),
                updatedAt: Date())
            for activity in activities {
                await activity.update(ActivityContent(
                    state: state,
                    staleDate: self.snapshot.generatedAt.addingTimeInterval(15 * 60)))
            }
            self.activityStatus = "Updated \(Self.activityCountText(activities.count))"
        }
        #endif
    }

    private func endLiveActivity() {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else {
            self.activityStatus = "Requires iOS 16.2 or later"
            return
        }
        Task {
            let state = AgentMeterActivityAttributes.ContentState(
                snapshot: AgentMeterActivitySnapshot(snapshot: self.snapshot),
                updatedAt: Date())
            let activities = Activity<AgentMeterActivityAttributes>.activities
            guard !activities.isEmpty else {
                self.activityStatus = "No running activity"
                return
            }
            for activity in activities {
                await activity.end(ActivityContent(state: state, staleDate: Date()), dismissalPolicy: .immediate)
            }
            self.activityStatus = "Ended \(Self.activityCountText(activities.count))"
        }
        #else
        self.activityStatus = "ActivityKit unavailable"
        #endif
    }

    private static func activityCountText(_ count: Int) -> String {
        count == 1 ? "1 activity" : "\(count) activities"
    }
}

private struct UsageRangePicker: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var selection: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Metric window")
                .font(.caption)
                .foregroundStyle(.secondary)
            if self.dynamicTypeSize.isAccessibilitySize {
                self.picker.pickerStyle(.menu)
            } else {
                ViewThatFits(in: .horizontal) {
                    self.picker.pickerStyle(.segmented).fixedSize()
                    self.picker.pickerStyle(.menu)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
    }

    private var picker: some View {
        Picker("Metric window", selection: self.$selection) {
            ForEach(AgentMeterUsageRange.allCases) { range in
                Text(range.shortTitle).tag(range.rawValue)
            }
        }
    }
}

private struct InsightsGrid: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let insights: AgentMeterPhoneInsights
    let range: AgentMeterUsageRange
    let referenceDate: Date

    private var totals: AgentMeterRangeTotals {
        self.insights.totals(for: self.range)
    }

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: self.tileMinimumWidth), spacing: 10)], spacing: 10) {
            InsightTile(
                title: "\(self.range.shortTitle) tokens",
                value: AgentMeterFormat.compactNumber(self.totals.tokens),
                systemImage: "number")
            InsightTile(
                title: "\(self.range.shortTitle) cost",
                value: AgentMeterFormat.money(
                    self.totals.costUSD,
                    currencyCode: self.insights.currencyCode),
                systemImage: "creditcard")
            InsightTile(
                title: "Peak",
                value: self.peakText,
                systemImage: "gauge.with.dots.needle.67percent")
            InsightTile(
                title: "Next reset",
                value: self.resetText,
                systemImage: "clock.arrow.circlepath")
        }
    }

    private var tileMinimumWidth: CGFloat {
        self.dynamicTypeSize.isAccessibilitySize ? 220 : 145
    }

    private var peakText: String {
        guard let usage = self.totals.peakUsage else { return "NA" }
        return "\(usage.displayName) \(AgentMeterFormat.percent(usage.usedPercent))"
    }

    private var resetText: String {
        guard let reset = self.insights.nextReset else { return "NA" }
        let text = AgentMeterFormat.resetMetricText(
            resetsAt: reset.resetsAt,
            resetDescription: reset.resetDescription,
            from: self.referenceDate)
        return [reset.displayName, reset.resetsAt.map { AgentMeterFormat.clock($0, from: self.referenceDate) } ?? text]
            .compactMap(\.self).joined(separator: " ")
    }
}

private struct InsightTile: View {
    let title: String
    let value: String
    let systemImage: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: self.systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24, alignment: .leading)
            Text(self.title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(self.value)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct ProviderCard: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .headline) private var wordmarkHeight: CGFloat = 18
    let provider: AgentMeterPhoneProvider
    let range: AgentMeterUsageRange
    let referenceDate: Date

    private var rangeUsage: AgentMeterRangeUsage {
        self.provider.usage(for: self.range, generatedAt: self.provider.updatedAt)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let header = AgentMeterProviderLockup(
                    providerID: self.provider.usageProviderID,
                    fallbackTitle: self.provider.displayName,
                    iconSize: 22,
                    wordmarkHeight: min(self.wordmarkHeight, 30))
            let status = Text(self.displayStatus.rawValue.capitalized)
                .font(.caption.weight(.semibold))
                .foregroundStyle(self.displayStatus == .ok ? .green : .orange)
            ViewThatFits(in: .horizontal) {
                HStack {
                    header.fixedSize()
                    Spacer()
                    status.fixedSize()
                }
                VStack(alignment: .leading) {
                    header
                    status
                }
            }
            if let label = self.provider.accountDisplayLabel {
                Text(label).font(.caption).foregroundStyle(.secondary)
            }
            if let spend = self.provider.spend, let used = spend.used {
                Text("Extra usage: \(used.formatted()) \(spend.currencyCode)")
                    .font(.caption)
            }
            if let credits = self.provider.creditsRemaining {
                Text("Credits remaining: \(credits.formatted())").font(.caption)
            }
            if let used = self.provider.creditsUsed {
                Text("Credits used (reported history): \(used.formatted())").font(.caption)
            }
            ForEach(self.provider.windows) { window in
                UsageWindowRow(
                    window: window,
                    projection: self.provider.paceProjection(for: window, referenceDate: self.referenceDate),
                    showsTiming: !self.provider.isStale(reference: self.referenceDate),
                    referenceDate: self.referenceDate)
            }
            DailyUsageChart(provider: self.provider)
            Divider()
            LazyVGrid(columns: self.valueTileColumns, alignment: .leading, spacing: 10) {
                ValueTile(title: "\(self.range.shortTitle) cost", value: AgentMeterFormat.money(
                    self.rangeUsage.costUSD,
                    currencyCode: self.provider.tokenUsage?.currencyCode ?? "USD"))
                ValueTile(title: "\(self.range.shortTitle) tokens", value: AgentMeterFormat.compactNumber(self.rangeUsage.tokens))
                ValueTile(title: "Source", value: self.provider.source.confidence.rawValue)
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
    }

    private var valueTileColumns: [GridItem] {
        let minimumWidth: CGFloat = self.dynamicTypeSize.isAccessibilitySize ? 170 : 76
        return [GridItem(.adaptive(minimum: minimumWidth), spacing: 10)]
    }

    private var displayStatus: AgentMeterPhoneProviderStatus {
        self.provider.displayStatus(reference: self.referenceDate)
    }
}

private struct UsageWindowRow: View {
    let window: AgentMeterPhoneUsageWindow
    let projection: AgentMeterPaceProjection?
    let showsTiming: Bool
    let referenceDate: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(self.window.title)
                Spacer()
                Text("\(AgentMeterFormat.percent(self.window.usedPercent)) used")
                    .foregroundStyle(.secondary)
            }
            PaceProjectionBar(window: self.window, projection: self.projection)
            if self.showsTiming,
               let resetText = self.window.resetsAt.map({ AgentMeterFormat.quotaResetText($0, from: self.referenceDate) })
                   ?? AgentMeterFormat.resetText(for: self.window, from: self.referenceDate)
            {
                Text(resetText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let projection {
                Text(projection.label(referenceDate: self.referenceDate))
                    .font(.caption)
                    .foregroundStyle(projection.emptiesBeforeReset ? .orange : .secondary)
            }
        }
        .font(.subheadline)
    }
}

private struct PaceProjectionBar: View {
    let window: AgentMeterPhoneUsageWindow
    let projection: AgentMeterPaceProjection?

    private var usedFraction: Double {
        min(max((self.window.usedPercent ?? 0) / 100, 0), 1)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.15))
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: max(4, width * self.usedFraction))
                if let projection {
                    Rectangle()
                        .fill(projection.emptiesBeforeReset ? Color.orange : Color.secondary)
                        .frame(width: 2)
                        .offset(x: min(max(0, width * projection.markerPercent), max(0, width - 2)))
                }
            }
        }
        .frame(height: 8)
    }
}

private struct DailyUsageChart: View {
    let provider: AgentMeterPhoneProvider

    private var model: AgentMeterDailyUsageChartModel {
        AgentMeterDailyUsageChartModel(dailyUsage: self.provider.dailyUsage)
    }

    var body: some View {
        if self.model.hasData {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Daily tokens")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(AgentMeterFormat.compactNumber(self.model.totalTokens))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                GeometryReader { proxy in
                    let chartHeight = max(1, proxy.size.height - 16)
                    HStack(alignment: .bottom, spacing: 6) {
                        ForEach(self.model.points) { point in
                            VStack(spacing: 4) {
                                Spacer(minLength: 0)
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color.accentColor.opacity(0.25 + (0.6 * point.normalizedHeight)))
                                    .frame(height: max(3, chartHeight * point.normalizedHeight))
                                Text(point.shortLabel)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
                .frame(height: 64)
            }
        }
    }
}

private struct ValueTile: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(self.title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(self.value)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WorkSeatCard: View {
    let seat: AgentMeterPhoneWorkSeat
    let referenceDate: Date

    var body: some View {
        let tint = AgentMeterProviderAsset.claudeTint
        VStack(alignment: .leading, spacing: 8) {
            let title = Text(self.seat.name).font(.subheadline.weight(.semibold))
            let pill = Text(self.seat.roleLabel(now: self.referenceDate))
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(self.seat.role == .active ? tint.opacity(0.22) : Color.primary.opacity(0.07), in: Capsule())
            ViewThatFits(in: .horizontal) {
                HStack {
                    title.fixedSize()
                    pill.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    title
                    pill
                }
            }
            self.quota("5h", percent: self.seat.fiveHour, reset: self.seat.fiveHourReset)
            self.quota("Week", percent: self.seat.weekly, reset: self.seat.weeklyReset)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
    }

    private func quota(_ title: String, percent: Double?, reset: Date?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(percent.map { AgentMeterFormat.percent($0) } ?? "No reading")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if let percent {
                ProgressView(value: min(max(percent, 0), 100), total: 100)
                    .tint(AgentMeterProviderAsset.claudeTint)
                    .accessibilityLabel(title)
            }
            if let reset {
                Text(AgentMeterFormat.quotaResetText(reset, from: self.referenceDate))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }
}
