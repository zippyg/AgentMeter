import Darwin
import Foundation
import Testing
@testable import AgentMeter

struct AgentMeterBridgeRuntimeStoreTests {
    @Test
    func `save records the active bridge owner`() throws {
        let defaults = try self.makeDefaults("save-records-owner")

        AgentMeterBridgeRuntimeStore.save(port: 54042, processID: 1234, defaults: defaults)

        #expect(AgentMeterBridgeRuntimeStore.currentPort(defaults: defaults) == 54042)
        #expect(AgentMeterBridgeRuntimeStore.activePort(
            defaults: defaults,
            processIsRunning: { $0 == 1234 },
            legacyHealthProbe: { $0 == 54042 }) == 54042)
    }

    @Test
    func `owned clear does not remove another process port`() throws {
        let defaults = try self.makeDefaults("clear-preserves-other-owner")
        AgentMeterBridgeRuntimeStore.save(port: 54042, processID: 1234, defaults: defaults)

        AgentMeterBridgeRuntimeStore.clearOwned(port: 54042, processID: 5678, defaults: defaults)

        #expect(AgentMeterBridgeRuntimeStore.currentPort(defaults: defaults) == 54042)
    }

    @Test
    func `owned clear removes the matching process port`() throws {
        let defaults = try self.makeDefaults("clear-removes-matching-owner")
        AgentMeterBridgeRuntimeStore.save(port: 54042, processID: 1234, defaults: defaults)

        AgentMeterBridgeRuntimeStore.clearOwned(port: 54042, processID: 1234, defaults: defaults)

        #expect(AgentMeterBridgeRuntimeStore.currentPort(defaults: defaults) == nil)
    }

    @Test
    func `active port rejects dead owned process`() throws {
        let defaults = try self.makeDefaults("active-rejects-dead-owner")
        AgentMeterBridgeRuntimeStore.save(port: 54042, processID: 1234, defaults: defaults)

        let port = AgentMeterBridgeRuntimeStore.activePort(
            defaults: defaults,
            processIsRunning: { _ in false },
            legacyHealthProbe: { _ in true })

        #expect(port == nil)
    }

    @Test
    func `active port rejects running owner with failed health probe`() throws {
        let defaults = try self.makeDefaults("active-rejects-running-owner-failed-health")
        AgentMeterBridgeRuntimeStore.save(port: 54042, processID: 1234, defaults: defaults)

        let port = AgentMeterBridgeRuntimeStore.activePort(
            defaults: defaults,
            processIsRunning: { $0 == 1234 },
            legacyHealthProbe: { _ in false })

        #expect(port == nil)
    }

    @Test
    func `active port validates legacy values by health probe`() throws {
        let defaults = try self.makeDefaults("active-validates-legacy")
        defaults.set(54042, forKey: "agentMeterBridgePort")

        let activePort = AgentMeterBridgeRuntimeStore.activePort(
            defaults: defaults,
            processIsRunning: { _ in false },
            legacyHealthProbe: { $0 == 54042 })

        #expect(activePort == 54042)

        let deadPort = AgentMeterBridgeRuntimeStore.activePort(
            defaults: defaults,
            processIsRunning: { _ in false },
            legacyHealthProbe: { _ in false })

        #expect(deadPort == nil)
    }

    @Test
    func `preferred port survives a clean stop and fallback`() throws {
        let suite = "AgentMeterBridgeRuntimeStoreTests-restart-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(AgentMeterBridgeRuntimeStore.preferredPort(defaults: defaults) == nil)

        defaults.set(54042, forKey: "agentMeterBridgePort")
        #expect(AgentMeterBridgeRuntimeStore.preferredPort(defaults: defaults) == 54042)
        AgentMeterBridgeRuntimeStore.save(port: 54042, processID: 1234, defaults: defaults)
        AgentMeterBridgeRuntimeStore.clearOwned(port: 54042, processID: 1234, defaults: defaults)

        let restarted = try #require(UserDefaults(suiteName: suite))
        #expect(AgentMeterBridgeRuntimeStore.currentPort(defaults: restarted) == nil)
        #expect(AgentMeterBridgeRuntimeStore.preferredPort(defaults: restarted) == 54042)

        AgentMeterBridgeRuntimeStore.save(port: 54043, processID: 5678, defaults: restarted)
        AgentMeterBridgeRuntimeStore.clearOwned(port: 54042, processID: 1234, defaults: defaults)
        #expect(AgentMeterBridgeRuntimeStore.currentPort(defaults: restarted) == 54043)
        #expect(AgentMeterBridgeRuntimeStore.preferredPort(defaults: restarted) == 54042)
        AgentMeterBridgeRuntimeStore.clearOwned(port: 54043, processID: 5678, defaults: restarted)
        #expect(AgentMeterBridgeRuntimeStore.currentPort(defaults: restarted) == nil)
        #expect(AgentMeterBridgeRuntimeStore.preferredPort(defaults: restarted) == 54042)
    }

    @Test
    func `fallback preserves the legacy port on upgrade`() throws {
        let defaults = try self.makeDefaults("fallback-preserves-legacy")
        defaults.set(54042, forKey: "agentMeterBridgePort")

        AgentMeterBridgeRuntimeStore.save(port: 54043, defaults: defaults)

        #expect(AgentMeterBridgeRuntimeStore.currentPort(defaults: defaults) == 54043)
        #expect(AgentMeterBridgeRuntimeStore.preferredPort(defaults: defaults) == 54042)
    }

    @Test
    func `selects the LAN and Tailscale hosts independently`() {
        let hosts = AgentMeterBridgeRuntimeStore.selectHosts(from: [
            ("en0", "169.254.3.4"), ("utun3", "100.64.12.3"), ("en0", "192.168.1.9"),
        ])
        #expect(hosts.lan == "192.168.1.9")
        #expect(hosts.tailscale == "100.64.12.3")
        #expect(AgentMeterBridgeRuntimeStore.selectHosts(from: [("utun3", "100.100.1.1")]).lan == nil)
        let carrier = AgentMeterBridgeRuntimeStore.selectHosts(from: [("en0", "100.100.1.1")])
        #expect(carrier.lan == "100.100.1.1")
        #expect(carrier.tailscale == nil)
    }

    @Test
    func `Tailscale address range includes both endpoints`() {
        for host in ["100.64.0.0", "100.127.255.255"] {
            #expect(AgentMeterBridgeRuntimeStore.isTailscaleAddress(host, on: "utun3"))
        }
        for host in ["100.63.255.255", "100.128.0.0", "192.168.1.4", "100.64.0.0.example", "::1"] {
            #expect(!AgentMeterBridgeRuntimeStore.isTailscaleAddress(host, on: "utun3"))
        }
    }

    private func makeDefaults(_ name: String) throws -> UserDefaults {
        let suiteName = "AgentMeterBridgeRuntimeStoreTests-\(name)-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}
