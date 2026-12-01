import CodexBarCore
import SwiftUI

struct UsagePoolAccountRowView: View {
    let row: UsagePoolAccountRow
    let tint: Color
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            self.header
            if let session = self.row.session {
                self.line(session)
            }
            if let weekly = self.row.weekly {
                self.line(weekly)
            } else {
                HStack(spacing: 6) {
                    Text("Week").frame(width: 50, alignment: .leading)
                    Text("No reading")
                }
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
            }
            ForEach(Array(self.row.scoped.enumerated()), id: \.offset) { _, window in self.line(window) }
            if let text = self.row.projectionText {
                Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
            } else if let runway = self.row.runway, !UsagePoolFleet.runwayText(runway, now: self.now).isEmpty {
                Text(UsagePoolFleet.runwayText(runway, now: self.now))
                    .font(.system(size: 12))
                    .foregroundStyle(runway.isShort ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                UsagePoolAccountDot(status: self.row.status, hasReading: self.row.hasReading)
                    .accessibilityHidden(true)
                Text(self.row.name)
                    .font(.system(size: 14, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let headroom = self.row.headroom {
                    Text("\(Int(headroom.rounded())) left")
                        .font(.system(size: 12, weight: .semibold))
                        .fixedSize()
                }
            }
            if self.row.isActiveLogin || self.row.isCurrentWork {
                Text([self.row.isCurrentWork ? "Current work" : nil, self.row.isActiveLogin ? "Active" : nil]
                    .compactMap(\.self).joined(separator: " · "))
                    .font(.system(size: 11, weight: .medium))
            }
            Text("\(self.row.statusText) · \(Self.lastRead(self.row.measuredAt, now: self.now))")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func line(_ window: UsagePoolAccountRow.Window) -> some View {
        let percent = Int(window.displayedPercent.rounded())
        let reset = Self.topUp(window, now: self.now)
        let relative = window.topUp.map { UsagePoolFleet.relativeText($0, now: self.now) }
        let reading = Self.readingNote(window, measuredAt: self.row.measuredAt, now: self.now)
        let spokenTitle = window.title == "5h" ? "5-hour window" : window.title
        let spokenPercent = window.awaitingRead ? "Likely 0 percent used" : "\(percent) percent used"
        return HStack(alignment: .top, spacing: 6) {
            Text(window.title)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 50, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                self.meter(window, percent: percent)
                if let reading {
                    Text(reading).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .trailing, spacing: 2) {
                Text(reset)
                if let relative { Text(relative).font(.system(size: 11)) }
            }
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 126, alignment: .trailing)
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .contentShape(Rectangle())
        .help(Self.readingHelp(window))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([spokenTitle, spokenPercent, reading, reset, relative].compactMap(\.self)
            .joined(separator: ", "))
    }

    private func meter(_ window: UsagePoolAccountRow.Window, percent: Int) -> some View {
        HStack(spacing: 6) {
            UsageProgressBar(
                percent: window.displayedPercent,
                tint: window.isStale ? self.tint.opacity(0.45) : self.tint,
                accessibilityLabel: window.title,
                pacePercent: window.steadyPercent)
            Text(window.awaitingRead ? "≈0%" : "\(percent)%")
                .foregroundStyle(window.isStale ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .frame(width: 36, alignment: .trailing)
            Text(window.paceText)
                .foregroundStyle(window.pacePoints.map {
                    AnyShapeStyle(UsagePoolPaceGauge.color(UsagePoolPaceGauge.state(Double($0) / 100)))
                } ?? AnyShapeStyle(.tertiary))
                .frame(width: 26, alignment: .trailing)
                .help("Usage against an even pace")
        }
    }

    static func topUp(
        _ window: UsagePoolAccountRow.Window, now: Date, calendar: Calendar = .current) -> String
    {
        guard let date = window.topUp else { return "Reset time unknown" }
        let clock = UsagePoolViewModel.dateText(date, now: date, calendar: calendar)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)
            .map { calendar.isDate(date, inSameDayAs: $0) } == true
        let absolute = yesterday
            ? "yesterday \(clock)" : UsagePoolViewModel.dateText(date, now: now, calendar: calendar)
        return "\(window.awaitingRead ? "Reset" : "Resets") \(absolute)"
    }

    static func lastRead(_ measuredAt: Date?, now: Date, calendar: Calendar = .current) -> String {
        guard let measuredAt else { return "last read unavailable" }
        let age = UsagePoolFleet.age(measuredAt, now: now)
        let clock = UsagePoolViewModel.dateText(measuredAt, now: measuredAt, calendar: calendar)
        return "last read \(age) ago (\(clock))"
    }

    static func readingNote(_ window: UsagePoolAccountRow.Window, measuredAt: Date?, now: Date) -> String? {
        if window.awaitingRead { return "Estimated" }
        guard window.isStale else { return nil }
        return measuredAt.map { "as of \(UsagePoolFleet.age($0, now: now)) ago" } ?? "Last known reading"
    }

    private static func readingHelp(_ window: UsagePoolAccountRow.Window) -> String {
        if window.awaitingRead {
            let lastPercent = Int(window.usedPercent.rounded())
            return "Last read \(lastPercent)% before the scheduled reset. Usage since then is unknown."
        }
        return window.isStale ? "Last successful reading. Usage may have changed since then." : ""
    }
}

/// The Claude tab's header: how much of the week is left across readable logins, the pool's pace,
/// when they all run dry, and when the next one tops up. The one place to read Claude pace.
struct UsagePoolFleetStrip<Pace: View>: View {
    let fleet: UsagePoolFleet
    let total: Int
    let now: Date
    @ViewBuilder var pace: Pace

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("\(self.fleet.displayedHeadroomPoints)").font(.system(size: 22, weight: .semibold))
                Text("of \(Int(self.fleet.capacityPoints)) left").foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if self.fleet.readableCount < self.total {
                    Text("\(self.fleet.readableCount) of \(self.total) logins").font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            self.pace.padding(.vertical, 4)
            if !UsagePoolFleet.fleetRunwayText(self.fleet, now: self.now).isEmpty {
                Text(UsagePoolFleet.fleetRunwayText(self.fleet, now: self.now)).font(.subheadline)
                    .foregroundStyle(self.fleet.allExhausted != nil ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
            if let next = self.fleet.nextTopUp {
                HStack(spacing: 4) {
                    Text("Next top-up").foregroundStyle(.secondary)
                    Text(next.name).fontWeight(.medium)
                    Spacer(minLength: 4)
                    Text(UsagePoolFleet.topUpText(next.at, now: self.now))
                        .help(UsagePoolFleet.relativeText(next.at, now: self.now))
                }.font(.subheadline).lineLimit(1)
            }
        }
        .monospacedDigit()
        .accessibilityElement(children: .combine)
    }
}

extension UsagePoolAccountRow.Runway {
    fileprivate var isShort: Bool {
        if case .runsOut = self { true } else { false }
    }
}
