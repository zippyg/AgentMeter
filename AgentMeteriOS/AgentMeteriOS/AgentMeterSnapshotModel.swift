import Foundation
import Network
import Observation
import WidgetKit

@MainActor
@Observable
final class AgentMeterSnapshotModel {
    private(set) var snapshot: AgentMeterPhoneSnapshot
    private(set) var sourceMessage: String
    private(set) var bridgeMessage: String
    private(set) var pendingPairingInvitation: AgentMeterBridgePairingInvitation?
    private(set) var pairingEndpoint: NWEndpoint?
    private(set) var pairingMacName: String?
    private(set) var pairingError: String?
    private(set) var isCompletingPairing = false
    private(set) var bridgeStatus = AgentMeterBridgeStatus()

    private let fileURL: URL
    private let loadPairing: () -> AgentMeterBridgePairing?
    typealias SnapshotFetch = (AgentMeterBridgePairing, AgentMeterBridgeRoute?, Bool) async throws
        -> (AgentMeterPhoneSnapshot, AgentMeterBridgeRoute, NWEndpoint, String?)

    private let bridgeClient = AgentMeterBridgeClient()
    private let fetchSnapshot: SnapshotFetch
    private var pathMonitor: NWPathMonitor?
    private var prefersTailscale = false
    private var bridgeTask: Task<Void, Never>?
    private(set) var isForeground = false
    private var lastWidgetReloadAt: Date?

    init(
        fileURL: URL = AgentMeterPhoneSnapshotStore.defaultURL(),
        loadPairing: @escaping () -> AgentMeterBridgePairing? = { AgentMeterBridgePairingStore.load() },
        fetchSnapshot: SnapshotFetch? = nil)
    {
        #if targetEnvironment(simulator)
        AgentMeterSimulatorPairingBootstrap.applyIfPresent()
        #endif
        self.fileURL = fileURL
        self.loadPairing = loadPairing
        let client = self.bridgeClient
        self.fetchSnapshot = fetchSnapshot ?? { pairing, route, prefersTailscale in
            try await client.fetchSnapshot(pairing: pairing, lastRoute: route, prefersTailscale: prefersTailscale)
        }
        let result = AgentMeterPhoneSnapshotStore.loadOrSample(fileURL: fileURL)
        self.snapshot = result.snapshot
        self.sourceMessage = Self.message(for: result.source)
        self.bridgeMessage = loadPairing() == nil
            ? "Mac bridge not paired"
            : "Mac bridge paired"
    }

    func setForeground(_ isForeground: Bool, makePathMonitor: () -> NWPathMonitor? = { NWPathMonitor() }) {
        guard self.isForeground != isForeground else { return }
        self.isForeground = isForeground
        if isForeground {
            guard let monitor = makePathMonitor() else { return }
            self.pathMonitor = monitor
            monitor.pathUpdateHandler = { [weak self, weak monitor] path in
                let reachable = path.status == .satisfied
                let cellular = path.usesInterfaceType(.cellular)
                Task { @MainActor in
                    guard let self, let monitor, self.pathMonitor === monitor else { return }
                    self.networkPathChanged(reachable: reachable, cellular: cellular)
                }
            }
            monitor.start(queue: .global(qos: .utility))
        } else {
            self.pathMonitor?.cancel()
            self.pathMonitor = nil
            self.bridgeTask?.cancel()
            self.bridgeTask = nil
        }
    }

    func networkPathChanged(reachable: Bool, cellular: Bool) {
        guard self.isForeground else { return }
        self.prefersTailscale = cellular
        if reachable {
            self.restartBridgeSync()
        } else {
            self.bridgeTask?.cancel()
            self.bridgeTask = nil
            if self.loadPairing() != nil { self.bridgeMessage = "Bridge connection failed" }
        }
    }

    func refreshFromBridgeOrCache() {
        guard self.isForeground else { return }
        let result = AgentMeterPhoneSnapshotStore.loadOrSample(fileURL: self.fileURL)
        if self.snapshot != result.snapshot {
            self.snapshot = result.snapshot
            self.sourceMessage = Self.message(for: result.source)
        }
        self.restartBridgeSync()
    }

    private func restartBridgeSync() {
        guard self.isForeground else { return }
        self.bridgeTask?.cancel()
        guard var pairing = self.loadPairing() else {
            self.bridgeTask = nil
            self.bridgeMessage = "Mac bridge not paired"
            return
        }
        AgentMeterPhonePushRegistration.requestPermission()
        self.bridgeTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.syncFromBridge(pairing: &pairing) else { return }
                try? await Task.sleep(for: delay)
            }
        }
    }

    @discardableResult
    func handlePairingURL(_ url: URL) -> Bool {
        if let invitation = AgentMeterBridgePairingInvitation(url: url) {
            guard !self.isCompletingPairing else { return true }
            self.cancelPendingPairing()
            self.pendingPairingInvitation = invitation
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

    func nearbyMacs() -> AsyncStream<[AgentMeterBridgeClient.NearbyMac]> {
        self.bridgeClient.nearbyMacs()
    }

    func selectMac(name: String, endpoint: NWEndpoint) {
        guard !self.isCompletingPairing else { return }
        self.cancelPendingPairing()
        self.pairingMacName = name
        self.pairingEndpoint = endpoint
    }

    func cancelPendingPairing() {
        guard !self.isCompletingPairing else { return }
        self.pendingPairingInvitation = nil
        self.pairingEndpoint = nil
        self.pairingMacName = nil
        self.pairingError = nil
    }

    func completePendingPairing(code: String) {
        let invitation = self.pendingPairingInvitation
        let endpoint = self.pairingEndpoint
        guard invitation != nil || endpoint != nil, !self.isCompletingPairing else { return }
        self.isCompletingPairing = true
        self.pairingError = nil
        Task { @MainActor in
            do {
                let pairing: AgentMeterBridgePairing
                if let invitation {
                    pairing = try await self.bridgeClient.completePairing(invitation: invitation, code: code)
                } else {
                    guard let endpoint else { return }
                    pairing = try await self.bridgeClient.completeCodePairing(endpoint: endpoint, code: code)
                }
                do {
                    try AgentMeterBridgePairingStore.save(pairing)
                } catch {
                    throw AgentMeterBridgeError.pairingDidNotFinish
                }
                self.isCompletingPairing = false
                self.cancelPendingPairing()
                self.bridgeMessage = "Paired to \(pairing.serviceName)"
                self.bridgeStatus = .init()
                self.restartBridgeSync()
            } catch {
                self.isCompletingPairing = false
                self.pairingError = error.localizedDescription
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
            return true
        } catch {
            self.sourceMessage = "Import failed"
            return false
        }
    }

    private func syncFromBridge(pairing: inout AgentMeterBridgePairing) async -> Duration {
        do {
            let (snapshot, route, endpoint, tailscaleHost) = try await self.fetchSnapshot(
                pairing, AgentMeterBridgePairingStore.lastRoute(), self.prefersTailscale)
            try Task.checkCancellation()
            if let tailscaleHost, tailscaleHost != pairing.tailscaleHost {
                AgentMeterBridgePairingStore.rememberTailscaleHost(tailscaleHost)
                pairing.tailscaleHost = tailscaleHost
            }
            if snapshot != self.snapshot {
                try AgentMeterPhoneSnapshotStore.save(snapshot, fileURL: self.fileURL)
                self.snapshot = snapshot
            }
            let now = Date()
            self.bridgeStatus.received(at: now)
            if self.sourceMessage != "Mac bridge live" { self.sourceMessage = "Mac bridge live" }
            if AgentMeterBridgePairingStore.lastRoute() != route { AgentMeterBridgePairingStore.remember(route) }
            let liveMessage = "Live from \(pairing.serviceName) · \(route.title)"
            if self.bridgeMessage != liveMessage { self.bridgeMessage = liveMessage }
            // The widget reads the latest cached poll on its own timeline.
            if self.lastWidgetReloadAt.map({ now.timeIntervalSince($0) >= 15 * 60 }) ?? true {
                self.lastWidgetReloadAt = now
                WidgetCenter.shared.reloadAllTimelines()
            }
            if let registration = AgentMeterPhonePushRegistration.current {
                let receipt = registration.receipt(pairing: pairing)
                let defaults = UserDefaults.standard
                if !AgentMeterPushRegistration.isConfirmed(receipt, defaults: defaults, now: now) {
                    do {
                        try await self.bridgeClient.registerPushToken(registration, pairing: pairing, endpoint: endpoint)
                        try Task.checkCancellation()
                        AgentMeterPushRegistration.confirm(receipt, defaults: defaults)
                    } catch {
                        // Retry on the next successful snapshot without disturbing live sync.
                    }
                }
            }
        } catch {
            if !Task.isCancelled {
                self.bridgeStatus.failed()
                self.bridgeMessage = Self.bridgeMessage(for: error)
            }
        }
        // A split tunnel can appear without changing the default path reported by NWPathMonitor.
        return pairing.tailscaleHost == nil ? self.bridgeStatus.pollDelay : .seconds(5)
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
        case .pairingCodeMismatch, .pairingUnavailable, .pairingDidNotFinish:
            return bridgeError.localizedDescription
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
