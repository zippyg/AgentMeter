import SwiftUI

struct ClaudeAccountCard: View {
    let row: UsagePoolAccountRow
    let tint: Color
    let now: Date
    @Environment(\.colorScheme) private var colorScheme

    private let labelWidth: CGFloat = 42
    private let columnGap: CGFloat = 8

    var body: some View {
        let windows = self.windows
        let exhausted = self.exhaustedWindow
        let resetIndex = (exhausted ?? self.resetWindow).flatMap { windows.firstIndex(of: $0) }
        VStack(alignment: .leading, spacing: 6) {
            self.header
            ForEach(windows.indices, id: \.self) { index in
                let window = windows[index]
                let detail = index == resetIndex ? self.resetText(window, exhausted: exhausted != nil) : nil
                VStack(alignment: .leading, spacing: 3) {
                    self.line(window, detail: detail)
                    if let detail { self.detailLine(detail).accessibilityHidden(true) }
                }
            }
            if let projection = self.projection {
                self.detailLine(projection.text, warning: projection.warning)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        let status = self.headerStatus
        let active = self.row.isActiveLogin
        let role = active ? "Active" : self.row.isCurrentWork ? "Work" : nil
        let spokenRole = role == "Work" ? "Current work seat" : role
        let lastRead = UsagePoolAccountRowView.lastRead(self.row.measuredAt, now: self.now)
        return HStack(spacing: 6) {
            Circle()
                .fill(status.green ? Color.green : Color.secondary.opacity(0.55))
                .frame(width: 7, height: 7)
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
            }
            Spacer(minLength: 4)
            Text(status.text).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
        }
        .frame(minHeight: 18)
        .contentShape(Rectangle())
        .help("\(self.row.statusText) · \(lastRead)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([self.row.name, spokenRole, self.row.statusText, lastRead].compactMap(\.self)
            .joined(separator: ", "))
    }

    private func line(_ window: UsagePoolAccountRow.Window, detail: String?) -> some View {
        let percent = Self.percentText(window)
        let pace = window.pacePoints
        let paceHelp = pace.map(Self.paceHelp)
        let paceStyle = if let pace, pace != 0 {
            AnyShapeStyle(pace > 0 ? self.amber : self.green)
        } else {
            AnyShapeStyle(.secondary)
        }
        let reading = UsagePoolAccountRowView.readingHelp(window)
        let reset = detail ?? self.resetText(window)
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
        .accessibilityLabel([spokenTitle, spokenPercent, detail, paceHelp, reading.isEmpty ? nil : reading]
            .compactMap(\.self).joined(separator: ", "))
    }

    private func detailLine(_ text: String, warning: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(warning ? AnyShapeStyle(self.amber) : AnyShapeStyle(.secondary))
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
    var headerStatus: (text: String, green: Bool) {
        let age = self.row.measuredAt.map { "\(UsagePoolFleet.age($0, now: self.now)) ago" }
        switch self.row.readingStatus {
        case .live:
            let recent = self.row.measuredAt.map { self.now.timeIntervalSince($0) < 5 * 60 } ?? true
            return (recent ? "live" : age ?? "live", true)
        case .stale: return (age ?? "idle", self.row.isActiveLogin)
        case .rateLimited, .unreadable: return (age ?? "unreadable", false)
        case .noSeat: return ("no seat", false)
        case .signInNeeded: return ("sign in", false)
        case .disabled: return ("disabled", false)
        }
    }

    var windows: [UsagePoolAccountRow.Window] {
        [self.row.session, self.row.weekly].compactMap(\.self) + self.row.scoped.filter {
            !$0.title.localizedCaseInsensitiveContains("Fable") || $0.displayedPercent > 80
        }
    }

    var resetWindow: UsagePoolAccountRow.Window? {
        let dated = self.windows.compactMap { window in window.topUp.map { (window, $0) } }
        let upcoming = dated.filter { $0.1 > self.now }
        return upcoming.filter { $0.0.displayedPercent >= 90 }.min { $0.1 < $1.1 }?.0
            ?? upcoming.min { $0.1 < $1.1 }?.0
            ?? dated.max { $0.1 < $1.1 }?.0
    }

    var exhaustedWindow: UsagePoolAccountRow.Window? {
        self.windows.filter { !$0.isStale && $0.displayedPercent >= UsagePoolFleet.emptyPercent }
            .max { ($0.topUp ?? .distantPast) < ($1.topUp ?? .distantPast) }
    }

    func resetText(
        _ window: UsagePoolAccountRow.Window, exhausted: Bool = false, calendar: Calendar = .current) -> String?
    {
        let usedUp = "\(window.title) used up"
        guard let date = window.topUp else { return exhausted ? usedUp : nil }
        if date <= self.now {
            let sixDaysAgo = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: self.now))
            let yesterday = calendar.date(byAdding: .day, value: -1, to: date) ?? date
            let reference = date >= (sixDaysAgo ?? self.now) ? yesterday : self.now
            let clock = UsagePoolViewModel.dateText(date, now: reference, calendar: calendar)
            return "reset \(clock)"
        }
        let clock = UsagePoolViewModel.dateText(date, now: self.now, calendar: calendar)
        let relative = UsagePoolFleet.relativeText(date, now: self.now)
        let countdown = relative.hasSuffix(" 0m") || relative.hasSuffix(" 0h") ? String(relative.dropLast(3)) : relative
        return "\(exhausted ? "\(usedUp) · back" : "resets") \(clock) · \(countdown)"
    }

    var projection: (text: String, warning: Bool)? {
        guard self.exhaustedWindow == nil, let headroom = self.row.headroom else { return nil }
        let left = "\(Int(headroom.rounded()))% left"
        guard let runway = self.row.runway, case .runsOut = runway else { return (left, false) }
        let out = UsagePoolFleet.runwayText(runway, now: self.now)
        return ("\(left) · \(out)", true)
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
