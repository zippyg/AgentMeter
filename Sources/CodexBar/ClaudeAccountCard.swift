import CodexBarCore
import SwiftUI

struct ClaudeAccountCard: View {
    let row: UsagePoolAccountRow
    let tint: Color
    let now: Date
    var seat: UsagePoolPresentation.ClaudeMode.WorkSeat?
    var showsSeatRoles = false
    var refreshText: String?
    @Environment(\.colorScheme) private var colorScheme

    private let labelWidth: CGFloat = 42
    private let columnGap: CGFloat = 8

    enum Group: Equatable {
        case usable, usedUp, unreadable
    }

    /// Which section of the tab this login belongs in.
    var group: Group {
        switch self.row.readingStatus {
        case .noSeat, .signInNeeded, .disabled: return .unreadable
        case .live, .stale, .rateLimited, .unreadable: break
        }
        if !self.row.hasReading && self.allWindows.isEmpty { return .unreadable }
        let general = [self.row.session, self.row.weekly].compactMap(\.self)
        return general.contains { $0.displayedPercent >= UsagePoolFleet.emptyPercent } ? .usedUp : .usable
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch self.group {
            case .usable:
                let left = self.row.headroom.map { " · \(Int($0.rounded())) left" } ?? ""
                self.header(trailing: self.freshnessText + left, tone: .grey)
                ForEach(Array(self.windows.enumerated()), id: \.offset) { _, window in
                    self.block(window)
                }
                if self.row.weekly == nil, self.row.session != nil {
                    Text("Week · No reading").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if let projection = self.projection {
                    Text(projection).font(.system(size: 11)).foregroundStyle(Self.amber(in: self.colorScheme))
                        .lineLimit(1).minimumScaleFactor(0.85)
                } else if let text = self.row.projectionText {
                    Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.85)
                }
            case .usedUp:
                self.header(trailing: self.backText, tone: .amber)
                ForEach(Array(self.windows.enumerated()), id: \.offset) { _, window in
                    self.line(window)
                }
                Text(self.usedUpFootnote).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.85)
            case .unreadable:
                let state = self.unreadableState
                self.header(trailing: state.text, tone: state.tone)
                if let seen = self.lastSeenText {
                    Text(seen).font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.85)
                        .padding(.leading, 13)
                }
            }
            if let refreshText = self.refreshText {
                Text(refreshText).font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(.leading, 13)
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// The switcher's seat feed calls any unreadable seat "No seat", but an expired login is not a lost
    /// seat: the account's own reading says which it is, and "Sign-in needed" tells Zain what to do.
    /// Only when the seat feed has no clearer answer: an unreadable seat or no seat record. A lost seat
    /// stays "No seat", and an active, next or spent seat keeps its role.
    var showsSignInNeeded: Bool {
        guard self.row.readingStatus == .signInNeeded else { return false }
        guard let seat = self.seat else { return true }
        return seat.role == .unreadable
    }

    /// The red dot means a seat is gone; an expired login gets the grey dot and its own words.
    var showsNoSeatDot: Bool {
        !self.showsSignInNeeded
            && (self.seat?.unavailable == true || (self.showsSeatRoles && self.row.readingStatus == .noSeat))
    }

    var dotHelp: String {
        self.showsSignInNeeded ? "Sign-in needed" : self.showsNoSeatDot ? "No seat" : self.freshness.help
    }

    var pillText: String? {
        if self.showsSignInNeeded { return "Sign-in needed" }
        if let seat = self.seat { return seat.tag(now: self.now) }
        switch self.row.readingStatus {
        case .noSeat: return "No seat"
        case .signInNeeded: return "Sign-in needed"
        case .disabled: return "Disabled"
        case .live, .stale, .rateLimited, .unreadable: break
        }
        if self.row.isActiveLogin { return "Active" }
        return !self.showsSeatRoles && self.row.isCurrentWork ? "Work seat" : nil
    }

    private func header(trailing: String, tone: Tone) -> some View {
        let freshness = self.freshness
        let noSeat = self.showsNoSeatDot
        let dotHelp = self.dotHelp
        let active = self.row.isActiveLogin && self.group != .unreadable
        let dotTone: Tone = self.group == .unreadable ? .grey : self.group == .usedUp ? .amber : freshness.tone
        return HStack(spacing: 6) {
            Circle()
                .fill(noSeat ? Color.red.opacity(0.75) : self.color(dotTone))
                .frame(width: 7, height: 7)
                .help(dotHelp)
                .accessibilityLabel(dotHelp)
            Text(self.row.name)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let pill = self.pillText {
                Text(pill)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(active ? AnyShapeStyle(self.accentText) : AnyShapeStyle(.secondary))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(active ? self.tint.opacity(0.18) : Color.primary.opacity(0.07), in: Capsule())
                    .fixedSize()
            }
            Spacer(minLength: 4)
            Text(trailing)
                .font(.system(size: self.group == .usedUp ? 12 : 11, weight: self.group == .usedUp ? .semibold : .regular))
                .foregroundStyle(self.color(tone))
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(minHeight: 18)
        .accessibilityElement(children: .combine)
    }

    /// "live · 08:36" for a fresh reading, otherwise how old it is.
    var freshnessText: String {
        let freshness = self.freshness
        guard freshness.tone == .green, let measured = self.row.measuredAt else {
            return freshness.label ?? freshness.help
        }
        return "live · \(UsagePoolViewModel.dateText(measured, now: measured))"
    }

    private func countdown(_ date: Date) -> String {
        let text = UsagePoolFleet.relativeText(date, now: self.now)
        return text.hasPrefix("in ") ? String(text.dropFirst(3)) : text
    }

    private func resetPhrase(_ date: Date) -> String {
        "\(UsagePoolViewModel.dateText(date, now: self.now)) · \(self.countdown(date))"
    }

    var backText: String {
        let general = [self.row.session, self.row.weekly].compactMap(\.self)
            .filter { $0.displayedPercent >= UsagePoolFleet.emptyPercent }
        guard let reset = general.compactMap(\.topUp).max(), reset > self.now else { return "Back time unknown" }
        return "Back \(self.resetPhrase(reset))"
    }

    var usedUpFootnote: String {
        let others = self.windows.filter { $0.displayedPercent < UsagePoolFleet.emptyPercent }.compactMap { window -> String? in
            guard let reset = window.topUp, reset > self.now else { return nil }
            return "\(window.title) resets \(self.resetPhrase(reset))"
        }
        return ([self.freshnessText] + others).joined(separator: " · ")
    }

    var unreadableState: (text: String, tone: Tone) {
        guard self.row.hasReading, let week = self.row.weekly else { return ("Never read", .grey) }
        if let reset = week.topUp, reset <= self.now { return ("Likely full", .green) }
        if week.usedPercent >= 90 { return ("Nearly out", .amber) }
        return ("\(Int((100 - week.usedPercent).rounded()))% left when read", .grey)
    }

    var lastSeenText: String? {
        guard let measured = self.row.measuredAt else { return nil }
        let read = "read \(UsagePoolFleet.age(measured, now: self.now)) ago"
        guard let week = self.row.weekly else { return "Last \(read)" }
        var seen = "Was \(Int(week.usedPercent.rounded()))% week"
        if let reset = week.topUp {
            let verb = reset <= self.now ? "reset" : "resets"
            seen += ", \(verb) \(UsagePoolViewModel.dateText(reset, now: self.now))"
        }
        return "\(seen) · \(read)"
    }

    /// The Overview's window block: label, % used and pace, bar with pace tick, duration and reset.
    private func block(_ window: UsagePoolAccountRow.Window) -> some View {
        let isSession = window.title == "5h"
        let title = isSession ? "Session" : window.title == "Week" ? "Weekly" : window.title
        let duration = isSession ? "5 hour" : window.title == "Week" ? "7 day" : ""
        let notStarted = window.awaitingRead || (window.topUp.map { $0 <= self.now }
            ?? (isSession && window.usedPercent == 0))
        let percent = notStarted ? 0 : window.usedPercent
        let reset: String = if notStarted {
            "Not started"
        } else if let topUp = window.topUp {
            "Resets \(self.resetPhrase(topUp))"
        } else {
            "Reset unknown"
        }
        let pace = notStarted ? nil : window.pacePoints
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(title).fontWeight(.medium)
                Spacer()
                Text("\(Int(percent.rounded()))% used")
                Self.paceChip(pace, colorScheme: self.colorScheme)
            }
            .font(.system(size: 12))
            UsageProgressBar(percent: percent,
                             tint: window.isStale ? self.tint.opacity(0.45) : self.tint,
                             accessibilityLabel: title,
                             pacePercent: notStarted ? nil : window.steadyPercent)
                .accessibilityHidden(true)
            HStack {
                Text(duration)
                Spacer()
                Text(reset)
            }
            .font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(.top, 3)
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, "\(Int(percent.rounded())) percent used", pace.map(Self.paceHelp), reset]
            .compactMap(\.self).joined(separator: ", "))
    }

    static func paceChip(_ pace: Int?, colorScheme: ColorScheme) -> some View {
        let style: AnyShapeStyle = if let pace, pace != 0 {
            AnyShapeStyle(pace > 0 ? Self.amber(in: colorScheme) : Self.green(in: colorScheme))
        } else {
            AnyShapeStyle(.secondary)
        }
        return HStack(spacing: 3) {
            if let pace {
                Image(systemName: pace == 0 ? "equal" : pace > 0 ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                    .font(.system(size: 7, weight: .semibold))
                Text(abs(pace).formatted())
            } else {
                Text("–")
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(style)
        .frame(width: 34, alignment: .trailing)
    }

    private func line(_ window: UsagePoolAccountRow.Window) -> some View {
        let percent = Self.percentText(window)
        let pace = window.pacePoints
        let paceHelp = pace.map(Self.paceHelp)
        let paceStyle = if let pace, pace != 0 {
            AnyShapeStyle(pace > 0 ? Self.amber(in: self.colorScheme) : Self.green(in: self.colorScheme))
        } else {
            AnyShapeStyle(.secondary)
        }
        let reading = UsagePoolAccountRowView.readingHelp(window)
        let reset = self.resetText(window)
        let spokenTitle = switch window.title {
        case "5h": "5-hour window"
        case "Week": "Weekly window"
        default: window.title
        }
        let spokenPercent = window.awaitingRead ? "Estimated zero percent used" : "\(percent.dropLast()) percent used"
        return HStack(spacing: self.columnGap) {
            Text(window.title).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.7)
                .frame(width: self.labelWidth, alignment: .leading)
            if window.awaitingRead {
                self.hatchedTrack
            } else {
                UsageProgressBar(
                    percent: window.displayedPercent,
                    tint: window.isStale ? self.tint.opacity(0.45) : self.tint,
                    accessibilityLabel: window.title)
            }
            Text(percent)
                .foregroundStyle(window.isStale ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .frame(width: 38, alignment: .trailing)
            HStack(spacing: 3) {
                if let pace {
                    Image(systemName: pace == 0 ? "equal" : pace > 0 ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                        .font(.system(size: 7, weight: .semibold))
                    Text(abs(pace).formatted())
                }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(paceStyle)
            .frame(width: 34, alignment: .trailing)
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .contentShape(Rectangle())
        .help([reset, paceHelp, reading.isEmpty ? nil : reading].compactMap(\.self).joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([spokenTitle, spokenPercent, reset, paceHelp, reading.isEmpty ? nil : reading]
            .compactMap(\.self).joined(separator: ", "))
    }

    private var hatchedTrack: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size)
            let track = Path(roundedRect: bounds, cornerRadius: size.height / 2)
            context.fill(track, with: .color(.secondary.opacity(0.13)))
            context.clip(to: track)
            let stripes = Path { path in
                for x in stride(from: -size.height, to: size.width, by: 6) {
                    path.move(to: CGPoint(x: x, y: size.height))
                    path.addLine(to: CGPoint(x: x + size.height, y: 0))
                }
            }
            context.stroke(stripes, with: .color(.secondary.opacity(0.45)), lineWidth: 2)
        }
        .frame(height: 6)
    }

    private var accentText: Color {
        self.colorScheme == .dark ? self.tint : Color(red: 0.57, green: 0.26, blue: 0.17)
    }

    private static func amber(in colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? .orange : Color(red: 0.57, green: 0.33, blue: 0.06)
    }

    private static func green(in colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? .green : Color(red: 0.16, green: 0.43, blue: 0.25)
    }
}

extension ClaudeAccountCard {
    enum Tone: Equatable {
        case green, amber, grey
    }

    private func color(_ tone: Tone) -> Color {
        switch tone {
        case .green: Self.green(in: self.colorScheme)
        case .amber: Self.amber(in: self.colorScheme)
        case .grey: .secondary
        }
    }

    var freshness: (label: String?, help: String, tone: Tone) {
        switch self.row.readingStatus {
        case .noSeat: return (nil, "No seat", .grey)
        case .signInNeeded: return (nil, "Sign in needed", .grey)
        case .disabled: return (nil, "Disabled", .grey)
        case .live, .stale, .rateLimited, .unreadable: break
        }
        guard let measured = self.row.measuredAt else { return (nil, "Never read", .amber) }
        let age = self.now.timeIntervalSince(measured)
        let ago = age < 60 ? "just now" : "\(UsagePoolFleet.age(measured, now: self.now)) ago"
        let recent = (0...UsagePoolClaudeCache.liveReadingAge).contains(age)
        let failed = self.row.readingStatus == .rateLimited || self.row.readingStatus == .unreadable
        if recent, !failed, self.windows.contains(where: { !$0.awaitingRead }) {
            return ("live", "Live reading \(ago)", .green)
        }
        return (age < 60 ? ago : "as of \(ago)", "Last read \(ago), estimated", .amber)
    }

    private var allWindows: [UsagePoolAccountRow.Window] {
        [self.row.session, self.row.weekly].compactMap(\.self) + self.row.scoped
    }

    var windows: [UsagePoolAccountRow.Window] {
        self.allWindows.filter {
            !$0.title.localizedCaseInsensitiveContains("Fable") || $0.displayedPercent > 80
        }
    }

    var exhaustedWindow: UsagePoolAccountRow.Window? {
        self.allWindows.filter { $0.displayedPercent >= UsagePoolFleet.emptyPercent }
            .max { ($0.topUp ?? .distantFuture) < ($1.topUp ?? .distantFuture) }
    }

    func availability(calendar: Calendar = .current) -> (text: String, tone: Tone) {
        let week = self.row.weekly
        switch self.row.readingStatus {
        case .noSeat: return ("No seat", .grey)
        case .signInNeeded:
            if let week, let reset = week.topUp, reset > self.now {
                return ("Sign in needed · week \(Self.percentText(week)) until \(self.dayText(reset, calendar: calendar))", .grey)
            }
            return ("Sign in needed", .grey)
        case .disabled: return ("Disabled", .grey)
        case .live, .stale, .rateLimited, .unreadable: break
        }
        guard self.row.hasReading || !self.allWindows.isEmpty else {
            let added = self.row.addedAt.map { " · added \(self.dayText($0, calendar: calendar))" } ?? ""
            return ("Never read\(added)", .amber)
        }
        let estimated = self.freshness.tone != .green
        let estimate = estimated ? " · estimated" : ""
        if let window = self.exhaustedWindow {
            let state = window.title == "5h" ? "5h used up" : "Exhausted"
            guard let reset = window.topUp else { return ("\(state) · reset unknown\(estimate)", .amber) }
            let date = self.dayText(reset, calendar: calendar, showToday: window.title != "5h")
            let duration = UsagePoolFleet.relativeText(reset, now: self.now).dropFirst(3)
            let countdown = duration.hasSuffix(" 0m") || duration.hasSuffix(" 0h") ? duration.dropLast(3) : duration
            return ("\(state) · back \(date) (\(countdown))\(estimate)", .amber)
        }
        let limited = self.allWindows.contains { $0.displayedPercent >= 90 }
        let state = limited ? "Limited" : "Ready"
        let tone: Tone = limited ? .amber : .green
        if let week, !week.awaitingRead {
            let left = Int((100 - week.displayedPercent).rounded())
            let remaining = left == 100 ? "full week" : "\(left)% week left"
            let reset = limited && week.displayedPercent >= 90
                ? week.topUp.map { " · \(self.dayText($0, calendar: calendar))" } ?? "" : ""
            return ("\(state) · \(remaining)\(reset)\(estimate)", tone)
        }
        if !limited, let reset = self.allWindows.filter(\.awaitingRead).compactMap(\.topUp).max() {
            return ("Ready · reset \(self.dayText(reset, calendar: calendar)), likely empty", .green)
        }
        let weeklyStatus = week == nil ? " · week unknown" : ""
        return ("\(state)\(weeklyStatus)\(estimate)", tone)
    }

    func resetText(_ window: UsagePoolAccountRow.Window, calendar: Calendar = .current) -> String? {
        guard let reset = window.topUp else { return nil }
        let verb = reset <= self.now ? "reset" : "resets"
        return "\(verb) \(self.dayText(reset, calendar: calendar))"
    }

    func dayText(_ date: Date, calendar: Calendar = .current, showToday: Bool = true) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: self.now),
                                         to: calendar.startOfDay(for: date)).day ?? 0
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "HH:mm"
        switch days {
        case 0: return (showToday ? "today " : "") + formatter.string(from: date)
        case -1: return "yesterday " + formatter.string(from: date)
        case 1: return "tomorrow " + formatter.string(from: date)
        case ...(-2): return "\(-days) days ago"
        case 2...6: formatter.dateFormat = "EEE HH:mm"
        default: formatter.dateFormat = "EEE d MMM HH:mm"
        }
        return formatter.string(from: date)
    }

    var projection: String? {
        guard self.exhaustedWindow == nil, let runway = self.row.runway, case .runsOut = runway else { return nil }
        return UsagePoolFleet.runwayText(runway, now: self.now)
    }

    static func percentText(_ window: UsagePoolAccountRow.Window) -> String {
        window.awaitingRead ? "≈0%" : "\(Int(window.displayedPercent.rounded()))%"
    }

    static func paceHelp(_ points: Int) -> String {
        guard points != 0 else { return "On an even pace to reset" }
        let direction = points > 0 ? "above" : "below"
        let unit = abs(points) == 1 ? "percentage point" : "percentage points"
        return "\(abs(points)) \(unit) \(direction) an even pace to reset"
    }
}
