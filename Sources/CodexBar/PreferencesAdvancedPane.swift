import AppKit
import CodexBarCore
import CoreImage.CIFilterBuiltins
import KeyboardShortcuts
import SwiftUI

@MainActor
struct AdvancedPane: View {
    @Bindable var settings: SettingsStore
    @State private var isInstallingCLI = false
    @State private var cliStatus: String?

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 16) {
                SettingsSection(contentSpacing: 8) {
                    Text(L("section_keyboard_shortcut"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                    HStack(alignment: .center, spacing: 12) {
                        Text(L("open_menu_shortcut_title"))
                            .font(.body)
                        Spacer()
                        KeyboardShortcuts.Recorder(for: .openMenu)
                    }
                    Text(L("open_menu_shortcut_subtitle"))
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                }

                Divider()

                SettingsSection(contentSpacing: 10) {
                    HStack(spacing: 12) {
                        Button {
                            Task { await self.installCLI() }
                        } label: {
                            if self.isInstallingCLI {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(L("install_cli"))
                            }
                        }
                        .disabled(self.isInstallingCLI)

                        if let status = self.cliStatus {
                            Text(status)
                                .font(.footnote)
                                .foregroundStyle(.tertiary)
                                .lineLimit(2)
                        }
                    }
                    Text(L("install_cli_subtitle"))
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                }

                Divider()

                SettingsSection(contentSpacing: 10) {
                    PreferenceToggleRow(
                        title: L("show_debug_settings_title"),
                        subtitle: L("show_debug_settings_subtitle"),
                        binding: self.$settings.debugMenuEnabled)
                    PreferenceToggleRow(
                        title: L("surprise_me_title"),
                        subtitle: L("surprise_me_subtitle"),
                        binding: self.$settings.randomBlinkEnabled)
                    PreferenceToggleRow(
                        title: L("weekly_limit_confetti_title"),
                        subtitle: L("weekly_limit_confetti_subtitle"),
                        binding: self.$settings.confettiOnWeeklyLimitResetsEnabled)
                }

                Divider()

                SettingsSection(contentSpacing: 10) {
                    PreferenceToggleRow(
                        title: L("hide_personal_info_title"),
                        subtitle: L("hide_personal_info_subtitle"),
                        binding: self.$settings.hidePersonalInfo)
                    PreferenceToggleRow(
                        title: L("show_provider_storage_usage_title"),
                        subtitle: L("show_provider_storage_usage_subtitle"),
                        binding: self.$settings.providerStorageFootprintsEnabled)
                }

                Divider()

                SettingsSection(
                    title: "AgentMeter defaults",
                    caption: "Restore the Claude plus Codex primary view, percent-used bars, " +
                        "and Gemini/Antigravity opt-in state. Credentials, token accounts, " +
                        "and provider auth modes are left untouched.")
                {
                    Button {
                        self.settings.restoreAgentMeterViewDefaults()
                    } label: {
                        Label("Restore AgentMeter view", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(.bordered)
                }

                Divider()

                SettingsSection(
                    title: L("section_keychain_access"),
                    caption: L("keychain_access_caption"))
                {
                    PreferenceToggleRow(
                        title: L("disable_keychain_access_title"),
                        subtitle: L("disable_keychain_access_subtitle"),
                        binding: self.$settings.debugDisableKeychainAccess)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }
}

@MainActor
struct AgentMeterPhonePane: View {
    let phoneActionController: @MainActor () -> StatusItemController?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SettingsSection(title: "iPhone") {
                    // Pairing can complete on the phone without a local settings change.
                    TimelineView(.periodic(from: .now, by: 2)) { _ in
                        let count = AgentMeterBridgeTokenStore.pairedDeviceCount()
                        Text("\(count) paired \(count == 1 ? "phone" : "phones")")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("Pair iPhone") { self.phoneActionController()?.startPhonePairing() }
                        Button("Reset Paired Phones") { self.phoneActionController()?.resetPhonePairings() }
                    }
                    HStack {
                        Button(L("Export Snapshot...")) { self.phoneActionController()?.exportPhoneSnapshot() }
                        Button(L("Copy Snapshot Path")) { self.phoneActionController()?.copyPhoneSnapshotPath() }
                    }
                }

                Divider()

                #if canImport(CryptoKit)
                AgentMeterPhoneAlertsSettings()
                #endif
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }
}

struct AgentMeterPhonePairingSheet: View {
    let invitation: AgentMeterBridgePairingInvitation
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pair iPhone with AgentMeter").font(.headline)
            Text("On your iPhone, tap Pair with Mac, select this Mac, and enter this code.")
                .foregroundStyle(.secondary)
            Text(self.invitation.code)
                .font(.system(size: 44, weight: .semibold, design: .monospaced))
                .textSelection(.enabled)
            // The pairing session can use up its code before the sheet closes.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if AgentMeterBridgePairingCoordinator.shared.isCodeUsedUp(sessionID: self.invitation.sessionID) {
                    Text("This code was used up. Make a new one.")
                } else {
                    Text("Expires in 5 minutes. Each device gets 2 tries. Close this window to get a new code.")
                        .foregroundStyle(.secondary)
                }
            }
            if let port = self.invitation.directPort {
                ForEach([self.invitation.directHost, self.invitation.tailscaleHost].compactMap { $0 }, id: \.self) { host in
                    Text("\(host):\(port)").font(.footnote.monospaced()).textSelection(.enabled)
                }
            }
            DisclosureGroup("Pair by link or QR code") {
                if let qrImage = Self.qrImage(for: self.invitation.url) {
                    Image(decorative: qrImage, scale: 1)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 200, height: 200)
                        .padding(12)
                        .background(.white)
                        .accessibilityLabel("iPhone pairing QR code")
                }
            }
            HStack {
                Button(self.copied ? "Link Copied" : "Copy Link") {
                    NSPasteboard.general.clearContents()
                    self.copied = NSPasteboard.general.setString(self.invitation.url.absoluteString, forType: .string)
                }
                Spacer()
                Button("Done") { self.dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    private static func qrImage(for url: URL) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}

extension AdvancedPane {
    private func installCLI() async {
        if self.isInstallingCLI { return }
        self.isInstallingCLI = true
        defer { self.isInstallingCLI = false }

        let helperURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/CodexBarCLI")
        let fm = FileManager.default
        guard fm.fileExists(atPath: helperURL.path) else {
            self.cliStatus = L("cli_not_found")
            return
        }

        let destinations = [
            "/usr/local/bin/codexbar",
            "/opt/homebrew/bin/codexbar",
        ]

        var results: [String] = []
        for dest in destinations {
            let dir = (dest as NSString).deletingLastPathComponent
            guard fm.fileExists(atPath: dir) else { continue }
            guard fm.isWritableFile(atPath: dir) else {
                results.append("No write access: \(dir)")
                continue
            }

            if fm.fileExists(atPath: dest) {
                if Self.isLink(atPath: dest, pointingTo: helperURL.path) {
                    results.append("Installed: \(dir)")
                } else {
                    results.append("Exists: \(dir)")
                }
                continue
            }

            do {
                try fm.createSymbolicLink(atPath: dest, withDestinationPath: helperURL.path)
                results.append("Installed: \(dir)")
            } catch {
                results.append("Failed: \(dir)")
            }
        }

        self.cliStatus = results.isEmpty
            ? L("no_writable_bin_dirs")
            : results.joined(separator: " · ")
    }

    private static func isLink(atPath path: String, pointingTo destination: String) -> Bool {
        guard let link = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return false }
        let dir = (path as NSString).deletingLastPathComponent
        let resolved = URL(fileURLWithPath: link, relativeTo: URL(fileURLWithPath: dir))
            .standardizedFileURL
            .path
        return resolved == destination
    }
}
