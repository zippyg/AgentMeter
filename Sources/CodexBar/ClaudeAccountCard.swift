import CodexBarCore
import SwiftUI

struct ClaudeAccountCard: View {
    let row: UsagePoolAccountRow
    let tint: Color
    let now: Date
    @Environment(\.colorScheme) private var colorScheme

    private let labelWidth: CGFloat = 42
    private let columnGap: CGFloat = 8

    var body: some View {
        let availability = self.availability()
        VStack(alignment: .leading, spacing: 6) {
            self.header
            Text(availability.text)
                .font(.system(size: 11))
                .foregroundStyle(self.color(availability.tone))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .help(availability.text)
            ForEach(Array(self.windows.enumerated()), id: \.offset) { _, window in
                self.line(window)
            }
            if let projection = self.projection {
                self.detailLine(projection)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        let freshness = self.freshness
        let active = self.row.isActiveLogin
        let role = active ? "Active" : self.row.isCurrentWork ? "Work" : nil
        let spokenRole = role == "Work" ? "Current work seat" : role
        return HStack(spacing: 6) {
            Circle()
                .fill(self.color(freshness.tone))
                .frame(width: 7, height: 7)
                .padding(3)
                .padding(.leading, -3)
                .contentShape(Rectangle())
                .help(freshness.help)
                .accessibilityLabel(freshness.help)
            Text(self.row.name)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let role {
                Text(role)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(active ? AnyShapeStyle(self.accentText) : AnyShapeStyle(.secondary))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(active ? self.tint.opacity(0.18) : Color.primary.opacity(0.07), in: Capsule())
                    .fixedSize()
                    .accessibilityLabel(spokenRole ?? role)
            }
            Spacer(minLength: 4)
            if let label = freshness.label {
                Text(label).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 18)
        .accessibilityElement(children: .combine)
    }

    private func line(_ window: UsagePoolAccountRow.Window) -> some View {
        let percent = Self.percentText(window)
        let pace = window.pacePoints
        let paceHelp = pace.map(Self.paceHelp)
        let paceStyle = if let pace, pace != 0 {
            AnyShapeStyle(pace > 0 ? self.amber : self.green)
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
                    Image(systemName: pace == 0 ? "equal" : pace > 0 ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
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

    private func detailLine(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(self.amber)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .padding(.leading, self.labelWidth + self.columnGap)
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

    private var amber: Color {
        self.colorScheme == .dark ? .orange : Color(red: 0.57, green: 0.33, blue: 0.06)
    }

    private var green: Color {
        self.colorScheme == .dark ? .green : Color(red: 0.16, green: 0.43, blue: 0.25)
    }
}

extension ClaudeAccountCard {
    enum Tone: Equatable {
        case green, amber, grey
    }

    private func color(_ tone: Tone) -> Color {
        switch tone {
        case .green: self.green
        case .amber: self.amber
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
        if recent, self.windows.contains(where: { !$0.awaitingRead }) {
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

    private static func paceHelp(_ points: Int) -> String {
        guard points != 0 else { return "On an even pace to reset" }
        let direction = points > 0 ? "above" : "below"
        let unit = abs(points) == 1 ? "percentage point" : "percentage points"
        return "\(abs(points)) \(unit) \(direction) an even pace to reset"
    }
}
