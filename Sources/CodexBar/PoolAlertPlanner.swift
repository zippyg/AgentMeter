import CodexBarCore
import Foundation

struct PoolAlertPlanner {
    enum Level: Equatable {
        case passive, active, timeSensitive
    }

    struct Post: Equatable {
        let id: String
        let kind: String
        let provider: UsageProvider
        let title: String
        let body: String
        let level: Level

        var pushKind: String? {
            switch self.kind {
            case "claude-switch", "claude-weekly-spent", "claude-switch-failed",
                 "claude-use-reset", "codex-use-reset", "claude-all-used-up", "codex-all-used-up":
                self.kind
            default:
                nil
            }
        }

        var pushBody: String? {
            self.kind == "claude-switch-failed" ? "Switch accounts manually on your Mac." : nil
        }
    }

    struct Reset {
        let id: String?
        let expiresAt: Date?
        var count = 1
        var usableNow = true
    }

    struct Login {
        let id: String
        let name: String
        var isPersonal = false
        var reading: UsagePoolAccountRow.ReadingStatus = .live
        var session: RateWindow?
        var weekly: RateWindow?
        var resets: [Reset] = []
    }

    struct Receipts: Codable, Equatable {
        struct Overflow: Codable, Equatable {
            let id: String
            let window: String?
            let personalWeekly: Double?
        }

        struct Outage: Codable, Equatable {
            let id: String
            let minute: Int
            var end: Date
        }

        var lastSwitch: TimeInterval?
        var lastFailure: TimeInterval?
        var overflow: Overflow?
        var failureID: String?
        var signInID: String?
        var signInAccount: String?
        var outages: [String: Outage] = [:]
        var seen: [String] = []
        var switches: [TimeInterval] = []
        var suppressSwitchesUntil: Date?
        var day: Date?
        var dailyCount = 0
    }

    struct Plan {
        var receipts: Receipts
        var posts: [Post] = []
        var removals: [String] = []
    }

    let now: Date
    var calendar: Calendar = .current
    let enabled: Bool
    let logins: [UsageProvider: [Login]]
    var mode: UsagePoolPresentation.ClaudeMode?
    var firstModeEvaluation = false

    func evaluate(receipts: Receipts) -> Plan {
        var plan = Plan(receipts: receipts)
        let today = self.calendar.startOfDay(for: self.now)
        if plan.receipts.day != today {
            plan.receipts.day = today
            plan.receipts.dailyCount = 0
        }

        if let mode = self.mode {
            self.evaluateSwitcher(mode, in: &plan)
        }
        for provider in [UsageProvider.claude, .codex] {
            guard let logins = self.logins[provider] else { continue }
            self.evaluateOutage(provider, logins: logins, in: &plan)
            self.evaluateExpiry(provider, logins: logins, in: &plan)
        }
        plan.receipts.seen = Array(plan.receipts.seen.suffix(256))
        return plan
    }

    private func evaluateSwitcher(_ mode: UsagePoolPresentation.ClaudeMode, in plan: inout Plan) {
        let logins = self.logins[.claude] ?? []
        func name(_ number: Int) -> String {
            logins.first { $0.id == "claude:cswap:\(number)" }?.name ?? "Login \(number)"
        }

        // A switch from long ago (the app was closed) is history, not news.
        func recent(_ at: TimeInterval) -> Bool { self.now.timeIntervalSince1970 - at <= 1800 }
        if let event = mode.lastSwitch, event.at > (plan.receipts.lastSwitch ?? 0) {
            plan.receipts.lastSwitch = event.at
            let id = "claude-switch-\(Self.timestamp(event.at))"
            let window = event.windows.first
            let previous = plan.receipts.overflow
            if event.decision == "overflow-to-personal" {
                plan.receipts.overflow = .init(id: id, window: window, personalWeekly: event.personalWeekly)
            } else if event.decision == "return-to-work" {
                if let previous { plan.removals.append(previous.id) }
                plan.receipts.overflow = nil
            }
            let suppressed = self.recordSwitch(at: event.at, in: &plan)
            if !self.firstModeEvaluation, recent(event.at), !suppressed, self.enabled, self.logins[.claude] != nil {
                let to = name(event.to)
                let from = name(event.from)
                switch event.decision {
                case "overflow-to-personal":
                    let time = mode.nextResetAt.map { self.time(Date(timeIntervalSince1970: $0)) }
                    let seats = mode.workSeats ?? []
                    let bothSpent = seats.filter { $0.role == .spent }.count >= 2
                        && !seats.contains { $0.role == .active || $0.role == .next }
                    self.post(
                        .init(id: id, kind: "claude-switch", provider: .claude, title: "Claude moved to \(to)",
                              body: self.overflowBody(event, from: from, time: time, bothSpent: bothSpent),
                              level: .active), in: &plan)
                case "work-handoff":
                    let seat = mode.workSeats?.first { $0.account == event.from }
                    let reset = seat?.backAt ?? (window == "sevenDay" ? seat?.resets?.sevenDay : seat?.resets?.fiveHour)
                    let time = reset.map { self.time(Date(timeIntervalSince1970: $0)) }
                    let weekly = window == "sevenDay" || (seat?.weekly ?? 0) >= 95
                    let allowance = weekly ? "weekly allowance" : "5 hours"
                    let back = time.map { " Back at \($0)." } ?? ""
                    self.post(
                        .init(id: id, kind: "claude-switch", provider: .claude, title: "Claude on \(to)",
                              body: "\(from) used its \(allowance)." + back, level: .passive), in: &plan)
                case "recover-work":
                    self.post(
                        .init(id: id, kind: "claude-switch", provider: .claude, title: "Claude moved to \(to)",
                              body: "\(from) lost its seat or needs sign-in.", level: .active), in: &plan)
                case "return-to-work":
                    let personal = logins.first { $0.id == "claude:cswap:\(event.from)" }
                    let weekly = personal.flatMap { self.weeklyPercent($0) }
                    let body = self.returnBody(previous, personalWeekly: weekly)
                    self.post(
                        .init(id: id, kind: "claude-switch", provider: .claude, title: "Claude back on \(to)", body: body, level: .passive),
                        in: &plan)
                default: break
                }
            }
        }

        if let failure = mode.lastFailure, failure.at > (plan.receipts.lastSwitch ?? 0) {
            if failure.at > (plan.receipts.lastFailure ?? 0) {
                plan.receipts.lastFailure = failure.at
                self.remove(plan.receipts.failureID, in: &plan)
                plan.receipts.failureID = nil
                let id = "claude-switch-failed-\(Self.timestamp(failure.at))"
                let detail = failure.errors.last.flatMap { $0.isEmpty ? nil : " (\($0.prefix(60)))" } ?? ""
                let body = "\(name(failure.from)) is out but the move to \(name(failure.to)) failed\(detail). Switch by hand."
                if !self.firstModeEvaluation, recent(failure.at), self.post(
                    .init(id: id, kind: "claude-switch-failed", provider: .claude, title: "Claude switch failed", body: body, level: .timeSensitive),
                    in: &plan)
                {
                    plan.receipts.failureID = id
                }
            }
        } else if let lastFailure = plan.receipts.lastFailure, (plan.receipts.lastSwitch ?? 0) >= lastFailure {
            self.remove(plan.receipts.failureID, in: &plan)
            plan.receipts.failureID = nil
        }

        guard self.logins[.claude] != nil else { return }
        for notice in mode.notices ?? [] where notice.kind == "weekly-spent" {
            let slot = notice.account
            guard let seat = mode.workSeats?.first(where: { $0.account == slot }), !seat.unavailable else { continue }
            let login = logins.first { $0.id == "claude:cswap:\(slot)" }
            guard login?.reading != .noSeat,
                  let reset = seat.resets?.sevenDay ?? login?.weekly?.resetsAt?.timeIntervalSince1970,
                  reset > self.now.timeIntervalSince1970 else { continue }
            let prefix = "claude-weekly-spent-\(slot)-"
            // Both reset sources are estimates. Match the original receipt across clock boundaries.
            guard !Self.hasSeenReset(prefix: prefix, estimate: reset, tolerance: 86400, in: plan.receipts) else { continue }
            let id = prefix + Self.timestamp(reset)
            let move = notice.suggestedAccount.map { " Move its seat to \(name($0)) (fresh)." } ?? " No spare login to move its seat to."
            let body = "\(name(slot)) used its weekly allowance." + move
            if self.post(.init(id: id, kind: "claude-weekly-spent", provider: .claude, title: "Move a work seat", body: body,
                               level: .active), in: &plan)
            {
                plan.receipts.seen.append(id)
            }
        }

        let activeID = "claude:cswap:\(mode.activeAccount)"
        let active = logins.first { $0.id == activeID }
        if plan.receipts.signInAccount != activeID || active?.reading == .live {
            self.remove(plan.receipts.signInID, in: &plan)
            plan.receipts.signInID = nil
            plan.receipts.signInAccount = nil
        }
        if let active, active.reading == .signInNeeded, plan.receipts.signInAccount == nil {
            let id = "claude-sign-in-\(mode.activeAccount)"
            let body = "\(active.name) is the active work login and needs /login."
            if self.post(.init(id: id, kind: "claude-sign-in", provider: .claude, title: "Claude needs sign-in", body: body,
                               level: .timeSensitive), in: &plan)
            {
                plan.receipts.signInAccount = activeID
                plan.receipts.signInID = id
            }
        }
    }

    private func recordSwitch(at timestamp: TimeInterval, in plan: inout Plan) -> Bool {
        let cutoff = self.now.addingTimeInterval(-1800).timeIntervalSince1970
        plan.receipts.switches = plan.receipts.switches.filter { $0 >= cutoff }
        if timestamp >= cutoff { plan.receipts.switches.append(timestamp) }
        plan.receipts.switches = Array(plan.receipts.switches.suffix(3))
        if let until = plan.receipts.suppressSwitchesUntil, until > self.now { return true }
        guard !self.firstModeEvaluation, self.enabled, self.logins[.claude] != nil,
              plan.receipts.switches.count >= 3 else { return false }
        let count = plan.receipts.switches.count
        let body = "\(count) switches in 30 minutes. Check the Claude tab."
        self.post(.init(id: "claude-flapping-\(Self.timestamp(timestamp))", kind: "claude-flapping", provider: .claude,
                        title: "Claude switcher is flapping", body: body, level: .passive), in: &plan)
        plan.receipts.suppressSwitchesUntil = self.now.addingTimeInterval(1800)
        return true
    }

    private func overflowBody(
        _ event: UsagePoolPresentation.ClaudeMode.Switch, from: String, time: String?, bothSpent: Bool
    ) -> String {
        let source = event.windows.first
        let window = switch source {
        case "fiveHour": "5h"
        case "sevenDay": "weekly"
        default: nil as String?
        }
        let percent = source.flatMap { (event.workPct?[$0] ?? nil).flatMap(Self.percent) }
        let reason: String
        if bothSpent {
            reason = source == "sevenDay" ? "Both work seats are used up." : "Both work seats used their 5 hours."
        } else if let window, let percent {
            switch event.trigger {
            case "stuck":
                reason = "\(from) stopped updating at \(percent)% (\(window)), so it is treated as full."
            case "pace":
                reason = "\(from) on pace to run out within minutes (\(window) at \(percent)%)."
            default:
                reason = "\(from) about to run out (\(window) at \(percent)%)."
            }
        } else {
            reason = "\(from) about to run out."
        }
        return reason + (time.map { " Back on work at \($0)." } ?? " Back on work time unknown.")
    }

    private func returnBody(_ previous: Receipts.Overflow?, personalWeekly: Double?) -> String {
        let window = switch previous?.window {
        case "fiveHour": "5h"
        case "sevenDay": "Weekly"
        default: "Work"
        }
        var body = "\(window) window reset."
        if let start = previous?.personalWeekly, let personalWeekly,
           personalWeekly >= start, let used = Self.percent(personalWeekly - start)
        {
            body += " Personal used \(used)% while covering."
        }
        return body
    }

    private func evaluateOutage(_ provider: UsageProvider, logins: [Login], in plan: inout Plan) {
        let name = provider == .claude ? "Claude" : "Codex"
        let providerKey = provider.rawValue
        let mode = provider == .claude ? self.mode.flatMap { mode in
            (0...900).contains(self.now.timeIntervalSince1970 - mode.updatedAt) && mode.mode == "both_dry" ? mode : nil
        } : nil
        var boundaries: [(login: Login, end: Date?)] = []
        let readable = logins.filter { $0.reading == .live && ($0.session != nil || $0.weekly != nil) }
        for login in readable {
            let full = [login.session, login.weekly].compactMap { $0 }.filter {
                $0.usedPercent >= 100 && $0.resetsAt.map { $0 > self.now } != false
            }
            if !full.isEmpty {
                let ends = full.compactMap(\.resetsAt)
                boundaries.append((login, ends.count == full.count ? ends.max() : nil))
            }
        }
        let allUsed = !readable.isEmpty && boundaries.count == readable.count
        if let mode {
            // The switcher can identify a wall before the usage endpoint reports 100%.
            let workID = mode.workAccount.map { "claude:cswap:\($0)" }
            for login in logins where login.reading == .live || login.reading == .stale {
                let role = login.isPersonal ? "personal" : (login.id == workID ? "work" : nil)
                guard let role, !boundaries.contains(where: { $0.login.id == login.id }) else { continue }
                let resets = (mode.resets?[role] ?? nil)?.values.compactMap { $0 } ?? []
                let end = resets.map(Date.init(timeIntervalSince1970:)).filter { $0 > self.now }.min()
                boundaries.append((login, end))
            }
        }

        let ordered = boundaries.compactMap { item in item.end.map { (name: item.login.name, end: $0) } }
            .sorted { $0.end < $1.end }
        let end = mode?.nextResetAt.map(Date.init(timeIntervalSince1970:))
            ?? (ordered.count == boundaries.count ? ordered.first?.end : nil)
        let previous = plan.receipts.outages[providerKey]
        guard allUsed || mode != nil, let end, end > self.now else {
            let recovered = (!readable.isEmpty && !allUsed && mode == nil) || end.map { $0 <= self.now } == true
            if recovered || previous.map({ $0.end <= self.now }) == true {
                self.remove(previous?.id, in: &plan)
                plan.receipts.outages[providerKey] = nil
            }
            return
        }
        // Reset estimates can move during a single outage. Keep the original notification until recovery.
        if let previous {
            if previous.end > self.now || end.timeIntervalSince(previous.end) <= 15 * 60 {
                plan.receipts.outages[providerKey]?.end = end
                return
            }
            self.remove(previous.id, in: &plan)
            plan.receipts.outages[providerKey] = nil
        }
        guard end.timeIntervalSince(self.now) > 7200, !boundaries.isEmpty else { return }

        let minute = Int((end.timeIntervalSince1970 / 60).rounded())
        let prefix = "\(providerKey)-outage-"
        guard !Self.hasSeenReset(prefix: prefix, estimate: Double(minute), tolerance: 15, in: plan.receipts) else { return }
        let best = boundaries.map(\.login).map { login in
            (login.name, self.savedResets(login).filter(\.usableNow).reduce(0) { $0 + $1.count })
        }.max { $0.1 < $1.1 }
        let post: Post
        if let (login, count) = best, count > 0 {
            let names = boundaries.map(\.login.name).joined(separator: " and ")
            let countdown = UsagePoolViewModel.countdown(to: end, now: self.now)
            let body = "\(names) used up until \(self.time(end)) (\(countdown)). \(login) has \(count) "
                + (count == 1 ? "reset saved." : "resets saved.")
            post = .init(id: "\(providerKey)-use-reset-\(minute)", kind: "\(providerKey)-use-reset",
                         provider: provider,
                         title: "\(name) out: use a banked reset?", body: body, level: .timeSensitive)
        } else {
            let lines = ordered.prefix(3).map { "\($0.name) back \(self.time($0.end))." }
            guard !lines.isEmpty else { return }
            post = .init(id: "\(providerKey)-all-used-up-\(minute)", kind: "\(providerKey)-all-used-up",
                         provider: provider,
                         title: "\(name): all logins used up", body: (lines + ["No banked resets."]).joined(separator: " "),
                         level: .timeSensitive)
        }
        if self.post(post, in: &plan) {
            plan.receipts.seen.append(prefix + String(minute))
            plan.receipts.outages[providerKey] = .init(id: post.id, minute: minute, end: end)
        }
    }

    private func evaluateExpiry(_ provider: UsageProvider, logins: [Login], in plan: inout Plan) {
        let name = provider == .claude ? "Claude" : "Codex"
        for login in logins {
            guard let weekly = self.weeklyPercent(login), weekly >= 20, let percent = Self.percent(weekly) else { continue }
            let resets = self.savedResets(login).sorted { ($0.expiresAt ?? .distantFuture) < ($1.expiresAt ?? .distantFuture) }
            let total = resets.reduce(0) { $0 + $1.count }
            var index = 1
            for reset in resets {
                defer { index += reset.count }
                guard let expiry = reset.expiresAt, expiry.timeIntervalSince(self.now) <= 86400 else { continue }
                let id = "\(provider.rawValue)-reset-expiry-\(reset.id ?? login.id)-\(Self.minute(expiry))"
                guard !plan.receipts.seen.contains(id) else { continue }
                let day = self.calendar.isDate(expiry, inSameDayAs: self.now) ? "today" : "tomorrow"
                let noun = total == 1 ? "reset" : "resets"
                let body = "\(login.name): \(index) of \(total) saved \(noun) expires \(self.time(expiry)). "
                    + "Weekly is \(percent)% used, so using it now gains you \(percent)%."
                if self.post(.init(id: id, kind: "\(provider.rawValue)-reset-expiry", provider: provider,
                                   title: "\(name) reset expires \(day)", body: body,
                                   level: .active), in: &plan)
                {
                    plan.receipts.seen.append(id)
                }
            }
        }
    }

    @discardableResult
    private func post(_ post: Post, in plan: inout Plan) -> Bool {
        guard self.enabled, self.logins[post.provider] != nil, plan.receipts.dailyCount < 8 else { return false }
        plan.posts.append(post)
        plan.receipts.dailyCount += 1
        if plan.receipts.dailyCount == 8 {
            let day = plan.receipts.day ?? self.now
            plan.posts.append(.init(
                id: "pool-alerts-paused-\(Self.minute(day))", kind: "pool-alerts-paused", provider: post.provider,
                title: "AgentMeter paused alerts for today",
                body: "Too many changes today. Open AgentMeter to see the latest.", level: .passive))
        }
        return true
    }

    private func remove(_ id: String?, in plan: inout Plan) {
        if let id { plan.removals.append(id) }
    }

    private func weeklyPercent(_ login: Login) -> Double? {
        guard login.reading == .live, let weekly = login.weekly,
              weekly.resetsAt.map({ $0 > self.now }) != false else { return nil }
        return weekly.usedPercent
    }

    private func savedResets(_ login: Login) -> [Reset] {
        login.resets.filter { $0.count > 0 && $0.expiresAt.map { $0 > self.now } != false }
    }

    private func time(_ date: Date) -> String {
        UsagePoolViewModel.dateText(date, now: self.now, calendar: self.calendar)
    }

    private static func percent(_ value: Double) -> Int? { Int(exactly: value.rounded()) }
    private static func minute(_ date: Date) -> Int { Int(date.timeIntervalSince1970 / 60) }
    private static func hasSeenReset(prefix: String, estimate: Double, tolerance: Double, in receipts: Receipts) -> Bool {
        receipts.seen.contains { id in
            guard id.hasPrefix(prefix), let previous = Double(id.dropFirst(prefix.count)) else { return false }
            return abs(previous - estimate) <= tolerance
        }
    }

    private static func timestamp(_ value: TimeInterval) -> String {
        Int(exactly: value).map(String.init) ?? String(value)
    }
}
