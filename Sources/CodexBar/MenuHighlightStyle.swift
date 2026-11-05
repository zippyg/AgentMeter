import SwiftUI

// Explicit EnvironmentKey types instead of SwiftUI's `@Entry` macro. `@Entry` needs the
// SwiftUIMacros compiler plugin, which ships with Xcode but not with the Command Line Tools,
// so `swift build` failed on a CLT-only Mac. The keys below are what `@Entry` expands to.
// swiftformat:disable environmentEntry

private struct MenuItemHighlightedKey: EnvironmentKey {
    static var defaultValue: Bool {
        false
    }
}

private struct MenuCardRefreshMonitorKey: EnvironmentKey {
    static var defaultValue: MenuCardRefreshMonitor? {
        nil
    }
}

extension EnvironmentValues {
    var menuItemHighlighted: Bool {
        get { self[MenuItemHighlightedKey.self] }
        set { self[MenuItemHighlightedKey.self] = newValue }
    }

    /// Optional live-refresh monitor injected into menu card views so the provider card
    /// subtitle can reflect the in-flight "Refreshing…" state in place while the NSMenu
    /// stays open, without rebuilding the menu during AppKit tracking.
    var menuCardRefreshMonitor: MenuCardRefreshMonitor? {
        get { self[MenuCardRefreshMonitorKey.self] }
        set { self[MenuCardRefreshMonitorKey.self] = newValue }
    }
}

enum MenuHighlightStyle {
    static let selectionText = Color(nsColor: .selectedMenuItemTextColor)
    static let normalPrimaryText = Color(nsColor: .controlTextColor)
    static let normalSecondaryText = Color(nsColor: .secondaryLabelColor)

    static func primary(_ highlighted: Bool) -> Color {
        highlighted ? self.selectionText : self.normalPrimaryText
    }

    static func secondary(_ highlighted: Bool) -> Color {
        highlighted ? self.selectionText : self.normalSecondaryText
    }

    static func error(_ highlighted: Bool) -> Color {
        highlighted ? self.selectionText : Color(nsColor: .systemRed)
    }

    static func progressTrack(_ highlighted: Bool) -> Color {
        highlighted ? self.selectionText.opacity(0.22) : Color(nsColor: .tertiaryLabelColor).opacity(0.22)
    }

    static func progressTint(_ highlighted: Bool, fallback: Color) -> Color {
        highlighted ? self.selectionText : fallback
    }

    static func selectionBackground(_ highlighted: Bool) -> Color {
        highlighted ? Color(nsColor: .selectedContentBackgroundColor) : .clear
    }
}
