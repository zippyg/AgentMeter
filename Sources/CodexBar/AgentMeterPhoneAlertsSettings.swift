#if canImport(CryptoKit)
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AgentMeterPhoneAlertsSettings: View {
    @AppStorage(AgentMeterPushSender.lastResultKey) private var lastResult = "No pushes sent yet"
    @State private var keyAdded = false
    @State private var editingKey = false
    @State private var keyFile: URL?
    @State private var keyID = ""
    @State private var teamID = AgentMeterPushSender.teamID
    @State private var saving = false
    @State private var message: String?

    var body: some View {
        SettingsSection(title: "Phone alerts", caption: self.keyAdded ? "Apple push key added" : "No Apple push key added") {
            // A phone can register independently while this settings section is visible.
            TimelineView(.periodic(from: .now, by: 2)) { _ in
                let count = AgentMeterBridgeRuntimeStore.pushDevices().count
                Text("\(count) \(count == 1 ? "phone" : "phones") registered")
                Button("Send test alert") {
                    Task {
                        await AgentMeterPushSender.shared.send(
                            kind: "agentmeter-test", title: "AgentMeter test alert",
                            body: "Phone alerts are set up on your Mac.")
                    }
                }
                .disabled(!self.keyAdded || count == 0 || self.saving)
            }
            Text("Last push result: \(self.lastResult)")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("Add Apple push key...") { self.pickKey() }
                .disabled(self.saving)
            if self.editingKey {
                TextField("Key ID", text: self.$keyID)
                TextField("Team ID", text: self.$teamID)
                HStack {
                    Button("Save to Keychain") { Task { await self.saveKey() } }
                    Button("Cancel") {
                        self.keyFile = nil
                        self.editingKey = false
                        self.message = nil
                    }
                }
                .disabled(self.saving)
            }
            if let message {
                Text(message).font(.footnote)
            }
        }
        .task { self.keyAdded = await AgentMeterPushSender.shared.keyAdded() }
    }

    private func pickKey() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "p8") ?? .data]
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            self.keyFile = url
            let name = url.deletingPathExtension().lastPathComponent
            self.keyID = name.hasPrefix("AuthKey_") ? String(name.dropFirst("AuthKey_".count)) : ""
            self.message = nil
            self.editingKey = true
        }
    }

    private func saveKey() async {
        guard let keyFile else { return }
        self.saving = true
        defer { self.saving = false }
        do {
            let pem = try String(contentsOf: keyFile, encoding: .utf8)
            try await AgentMeterPushSender.shared.saveKey(
                pem: pem,
                id: self.keyID.trimmingCharacters(in: .whitespacesAndNewlines),
                team: self.teamID.trimmingCharacters(in: .whitespacesAndNewlines))
            self.keyFile = nil
            self.editingKey = false
            self.keyAdded = true
            self.message = "Saved to Keychain. You can delete the downloaded file."
        } catch AgentMeterPushSender.KeyError.invalidIdentifier {
            self.message = "Enter the 10-character Apple Key ID and Team ID."
        } catch {
            self.message = "Could not save the push key. Check the .p8 file and Keychain access."
        }
    }
}
#endif
