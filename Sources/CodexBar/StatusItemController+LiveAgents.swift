import AppKit

extension StatusItemController {
    private static let liveAgentsMenuID = NSUserInterfaceItemIdentifier("liveAgentCount")

    func makeLiveAgentCountItem() -> NSMenuItem {
        let item = NSMenuItem(title: L("Counting live agents…"), action: nil, keyEquivalent: "")
        item.identifier = Self.liveAgentsMenuID
        item.representedObject = Self.liveAgentsMenuID.rawValue
        item.isEnabled = true
        let breakdown = NSMenu()
        for title in [
            "Claude",
            "Top-level sessions",
            "Subagents",
            "Codex",
            "Top-level sessions",
            "Subagents",
            "Gemini",
            "Top-level sessions",
            "Subagents",
            "Some local sessions are only partially visible.",
        ] {
            let row = NSMenuItem(title: L(title), action: nil, keyEquivalent: "")
            row.indentationLevel = title == "Top-level sessions" || title == "Subagents" ? 1 : 0
            row.isEnabled = false
            breakdown.addItem(row)
        }
        breakdown.items.last?.isHidden = true
        item.submenu = breakdown
        return item
    }

    func trackLiveAgents(in menu: NSMenu) {
        self.liveAgentMenuTask?.cancel()
        self.liveAgentMenuTask = Task { @MainActor [weak menu] in
            while !Task.isCancelled, let menu {
                if menu.items.contains(where: { $0.identifier == Self.liveAgentsMenuID }) {
                    let latest = await Task.detached(priority: .utility) { LiveAgentCount.read() }.value
                    guard !Task.isCancelled else { return }
                    if let item = menu.items.first(where: { $0.identifier == Self.liveAgentsMenuID }) {
                        Self.updateLiveAgentCount(item, count: latest)
                    }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    static func updateLiveAgentCount(_ item: NSMenuItem, count: LiveAgentCount?) {
        guard let rows = item.submenu?.items else { return }
        guard let count else {
            item.title = L("Live agent count unavailable")
            for row in rows {
                row.isHidden = true
            }
            return
        }
        let title = count.partial ? L("Observed agents: %lld", Int64(count.total)) :
            L("Live agents: %lld", Int64(count.total))
        if item.title != title { item.title = title }

        let titles = [
            L("Claude"), L("Top-level sessions: %lld", Int64(count.claude.sessions)),
            L("Subagents: %lld", Int64(count.claude.subagents)),
            L("Codex"), L("Top-level sessions: %lld", Int64(count.codex.sessions)),
            L("Subagents: %lld", Int64(count.codex.subagents)),
            L("Gemini"), L("Top-level sessions: %lld", Int64(count.gemini.sessions)),
            L("Subagents: %lld", Int64(count.gemini.subagents)),
            L("Some local sessions are only partially visible."),
        ]
        guard rows.count == titles.count else { return }
        for (index, row) in rows.enumerated() {
            if row.title != titles[index] { row.title = titles[index] }
            row.isHidden = index == rows.count - 1 && !count.partial
        }
    }
}
