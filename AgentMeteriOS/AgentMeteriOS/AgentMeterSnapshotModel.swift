import Foundation
import UserNotifications
import WidgetKit

@MainActor
final class AgentMeterSnapshotModel: ObservableObject {
    @Published private(set) var snapshot: AgentMeterPhoneSnapshot
    @Published private(set) var sourceMessage: String
    @Published private(set) var bridgeMessage: String
    @Published private(set) var pendingPairingInvitation: AgentMeterBridgePairingInvitation?
    @Published private(set) var isCompletingPairing = false
    @Published private(set) var bridgeStatus = AgentMeterBridgeStatus()

    private let fileURL: URL
    private let loadPairing: () -> AgentMeterBridgePairing?
    private let bridgeClient = AgentMeterBridgeClient()
    private var bridgeTask: Task<Void, Never>?
    private var isForeground = false
    private var lastWidgetReloadAt: Date?

    init(
        fileURL: URL = AgentMeterPhoneSnapshotStore.defaultURL(),
        loadPairing: @escaping () -> AgentMeterBridgePairing? = { AgentMeterBridgePairingStore.load() })
    {
        #if targetEnvironment(simulator)
        AgentMeterSimulatorPairingBootstrap.applyIfPresent()
        #endif
        self.fileURL = fileURL
        self.loadPairing = loadPairing
        let result = AgentMeterPhoneSnapshotStore.loadOrSample(fileURL: fileURL)
        self.snapshot = result.snapshot
        self.sourceMessage = Self.message(for: result.source)
        self.bridgeMessage = loadPairing() == nil
            ? "Mac bridge not paired"
            : "Mac bridge paired"
    }

    func setForeground(_ isForeground: Bool) {
        guard self.isForeground != isForeground else { return }
        self.isForeground = isForeground
        if isForeground {
            self.refreshFromBridgeOrCache()
        } else {
            self.bridgeTask?.cancel()
            self.bridgeTask = nil
        }
    }

    func refreshFromBridgeOrCache() {
        guard self.isForeground else { return }
        let result = AgentMeterPhoneSnapshotStore.loadOrSample(fileURL: self.fileURL)
        self.snapshot = result.snapshot
        self.sourceMessage = Self.message(for: result.source)
        if case .cache = result.source {
            self.observeSwitch()
        }
        self.restartBridgeSync()
    }

    private func restartBridgeSync() {
        guard self.isForeground else { return }
        self.bridgeTask?.cancel()
        guard let pairing = self.loadPairing() else {
            self.bridgeTask = nil
            self.bridgeMessage = "Mac bridge not paired"
            return
        }
        self.bridgeTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.syncFromBridge(pairing: pairing) else { return }
                try? await Task.sleep(for: delay)
            }
        }
    }

    @discardableResult
    func handlePairingURL(_ url: URL) -> Bool {
        if let invitation = AgentMeterBridgePairingInvitation(url: url) {
            self.pendingPairingInvitation = invitation
            self.bridgeMessage = "Enter Mac pairing code"
            return true
        }
        guard let pairing = AgentMeterBridgePairing(url: url) else { return false }
        do {
            try AgentMeterBridgePairingStore.save(pairing)
            self.bridgeMessage = "Paired to \(pairing.serviceName)"
            self.bridgeStatus = .init()
            self.restartBridgeSync()
            return true
        } catch {
            self.bridgeMessage = "Pairing failed"
            return false
        }
    }

    func cancelPendingPairing() {
        self.pendingPairingInvitation = nil
        if self.loadPairing() == nil {
            self.bridgeMessage = "Mac bridge not paired"
        }
    }

    func completePendingPairing(code: String) {
        guard let invitation = self.pendingPairingInvitation,
              !self.isCompletingPairing
        else {
            return
        }
        self.isCompletingPairing = true
        self.bridgeMessage = "Pairing \(invitation.serviceName)"
        Task { @MainActor in
            defer { self.isCompletingPairing = false }
            do {
                let pairing = try await self.bridgeClient.completePairing(invitation: invitation, code: code)
                try AgentMeterBridgePairingStore.save(pairing)
                self.pendingPairingInvitation = nil
                self.bridgeMessage = "Paired to \(pairing.serviceName)"
                self.bridgeStatus = .init()
                self.restartBridgeSync()
            } catch {
                self.bridgeMessage = Self.bridgeMessage(for: error)
            }
        }
    }

    @discardableResult
    func importSnapshot(from url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        do {
            self.snapshot = try AgentMeterPhoneSnapshotStore.importSnapshot(from: url, fileURL: self.fileURL)
            self.sourceMessage = "Imported snapshot"
            self.bridgeStatus = .init()
            self.observeSwitch()
            return true
        } catch {
            self.sourceMessage = "Import failed"
            return false
        }
    }

    private func syncFromBridge(pairing: AgentMeterBridgePairing) async -> Duration {
        do {
            let (snapshot, route) = try await self.bridgeClient.fetchSnapshot(
                pairing: pairing, lastRoute: AgentMeterBridgePairingStore.lastRoute())
            try Task.checkCancellation()
            if snapshot != self.snapshot {
                try AgentMeterPhoneSnapshotStore.save(snapshot, fileURL: self.fileURL)
                self.snapshot = snapshot
            }
            let now = Date()
            self.bridgeStatus.received(at: now)
            self.sourceMessage = "Mac bridge live"
            AgentMeterBridgePairingStore.remember(route)
            self.bridgeMessage = "Live from \(pairing.serviceName) · \(route.title)"
            self.observeSwitch()
            // The widget reads the latest cached poll on its own timeline.
            if self.lastWidgetReloadAt.map({ now.timeIntervalSince($0) >= 15 * 60 }) ?? true {
                self.lastWidgetReloadAt = now
                WidgetCenter.shared.reloadAllTimelines()
            }
        } catch {
            if !Task.isCancelled {
                self.bridgeStatus.failed()
                self.bridgeMessage = Self.bridgeMessage(for: error)
            }
        }
        return self.bridgeStatus.pollDelay
    }

    private func observeSwitch() {
        let event = self.snapshot.lastSwitch
        guard self.isForeground, AgentMeterPhoneSwitch.markSeen(event, in: .standard), let event else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = "Claude switched logins"
            content.body = "\(event.summary) · \(event.reason)"
            content.sound = .default
            try? await center.add(UNNotificationRequest(
                identifier: "agentmeter.claude-switch.\(event.at)", content: content, trigger: nil))
        }
    }

    private static func message(for source: AgentMeterPhoneSnapshotSource) -> String {
        switch source {
        case .cache:
            "Local snapshot cache"
        case .missing:
            "No Mac snapshot imported"
        case .sample:
            "Sample data"
        }
    }

    private static func bridgeMessage(for error: Error) -> String {
        guard let bridgeError = error as? AgentMeterBridgeError else {
            return "Bridge unavailable"
        }
        switch bridgeError {
        case .notPaired:
            return "Mac bridge not paired"
        case .unreachable:
            return bridgeError.localizedDescription
        case .discoveryTimedOut:
            return "Mac bridge not found"
        case .connectionFailed:
            return "Bridge connection failed"
        case .unauthorized:
            return "Bridge token rejected"
        case .badResponse:
            return "Bridge response invalid"
        case .snapshotRejected:
            return "Snapshot rejected"
        case .keychainUnavailable:
            return "Keychain unavailable"
        case .pairingCodeMismatch:
            return "Pairing code rejected"
        }
    }
}

#if targetEnvironment(simulator)
private enum AgentMeterSimulatorPairingBootstrap {
    private static let environmentKey = "AGENTMETER_SIMULATOR_PAIRING"
    private static let resultKey = "agentmeter.bridge.simulatorBootstrapResult"

    private struct Payload: Decodable {
        let serviceName: String
        let token: String
        let deviceID: String?
        let directHost: String
        let directPort: UInt16
    }

    static func applyIfPresent(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let encoded = environment[Self.environmentKey],
              let data = Data(base64Encoded: encoded),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              let pairing = AgentMeterBridgePairing(
                  serviceName: payload.serviceName,
                  token: payload.token,
                  deviceID: payload.deviceID,
                  directHost: payload.directHost,
                  directPort: payload.directPort)
        else {
            return
        }
        let defaults = UserDefaults.standard
        AgentMeterBridgePairingStore.clear(defaults: defaults)
        do {
            try AgentMeterBridgePairingStore.save(pairing, defaults: defaults)
            let loaded = AgentMeterBridgePairingStore.load(defaults: defaults)
            defaults.set(loaded?.token == pairing.token ? "saved" : "tokenMismatchAfterSave", forKey: Self.resultKey)
        } catch {
            defaults.set("saveFailed", forKey: Self.resultKey)
        }
    }
}
#endif
