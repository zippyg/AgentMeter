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
            "Codex",
            "Gemini",
            "Some local sessions are only partially visible.",
        ] {
            let row = NSMenuItem(title: L(title), action: nil, keyEquivalent: "")
            row.isEnabled = false
            breakdown.addItem(row)
        }
        breakdown.items.last?.isHidden = true
        item.submenu = breakdown
        return item
    }

    func trackLiveAgents(in menu: NSMenu) {
        self.liveAgentMenuTask?.cancel()
        // Processes can exit without writing a session file. Poll only while the count is on screen.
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

        let engines = [(L("Claude"), count.claude), (L("Codex"), count.codex), (L("Gemini"), count.gemini)]
        guard rows.count == engines.count + 1 else { return }
        for (row, (name, breakdown)) in zip(rows, engines) {
            let title = "\(name) \(breakdown.summary)"
            if row.title != title {
                row.title = title
                row.setAccessibilityLabel([
                    name,
                    L("Top-level sessions: %lld", Int64(breakdown.sessions)),
                    L("Subagents: %lld", Int64(breakdown.subagents)),
                ].joined(separator: ", "))
            }
            row.isHidden = false
        }
        rows.last?.isHidden = !count.partial
    }
}
