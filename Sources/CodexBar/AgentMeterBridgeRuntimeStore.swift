import Darwin
import Foundation

enum AgentMeterBridgeRuntimeStore {
    private static let portKey = "agentMeterBridgePort"
    private static let preferredPortKey = "agentMeterBridgePreferredPort"
    private static let ownerPIDKey = "agentMeterBridgeOwnerPID"

    private static let pushDevicesKey = "agentmeter.bridge.pushDevices"
    private static let pushDevicesLock = NSLock()

    static func pushDevices(defaults: UserDefaults = .standard) -> [String: AgentMeterPushDevice] {
        self.pushDevicesLock.withLock { self.loadPushDevices(defaults: defaults) }
    }

    static func updatePushDevices<Result>(
        defaults: UserDefaults = .standard,
        _ update: (inout [String: AgentMeterPushDevice]) -> Result)
        -> Result
    {
        self.pushDevicesLock.withLock {
            let previous = self.loadPushDevices(defaults: defaults)
            var devices = previous
            let result = update(&devices)
            if devices != previous {
                defaults.set(try? JSONEncoder().encode(devices), forKey: self.pushDevicesKey)
            }
            return result
        }
    }

    private static func loadPushDevices(defaults: UserDefaults) -> [String: AgentMeterPushDevice] {
        defaults.data(forKey: self.pushDevicesKey).flatMap {
            try? JSONDecoder().decode([String: AgentMeterPushDevice].self, from: $0)
        } ?? [:]
    }

    static func save(port: UInt16, processID: pid_t = getpid(), defaults: UserDefaults = .standard) {
        if self.validPort(defaults.integer(forKey: self.preferredPortKey)) == nil {
            defaults.set(Int(self.preferredPort(defaults: defaults) ?? port), forKey: self.preferredPortKey)
        }
        defaults.set(Int(port), forKey: self.portKey)
        defaults.set(Int(processID), forKey: self.ownerPIDKey)
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: self.portKey)
        defaults.removeObject(forKey: self.ownerPIDKey)
    }

    static func clearOwned(
        port expectedPort: UInt16? = nil,
        processID: pid_t = getpid(),
        defaults: UserDefaults = .standard)
    {
        if let expectedPort,
           currentPort(defaults: defaults) != expectedPort
        {
            return
        }
        let ownerPID = defaults.integer(forKey: Self.ownerPIDKey)
        guard ownerPID == 0 || ownerPID == Int(processID) else { return }
        Self.clear(defaults: defaults)
    }

    static func currentPort(defaults: UserDefaults = .standard) -> UInt16? {
        self.validPort(defaults.integer(forKey: self.portKey))
    }

    static func preferredPort(defaults: UserDefaults = .standard) -> UInt16? {
        self.validPort(defaults.integer(forKey: self.preferredPortKey)) ?? self.currentPort(defaults: defaults)
    }

    private static func validPort(_ raw: Int) -> UInt16? {
        guard raw > 0 else { return nil }
        return UInt16(exactly: raw)
    }

    static func activePort(
        defaults: UserDefaults = .standard,
        processIsRunning: (pid_t) -> Bool = Self.isProcessRunning,
        legacyHealthProbe: (UInt16) -> Bool = Self.legacyHealthProbe(port:))
        -> UInt16?
    {
        guard let port = currentPort(defaults: defaults) else { return nil }
        let ownerPID = defaults.integer(forKey: Self.ownerPIDKey)
        if ownerPID > 0 {
            guard processIsRunning(pid_t(ownerPID)),
                  legacyHealthProbe(port)
            else {
                return nil
            }
            return port
        }
        return legacyHealthProbe(port) ? port : nil
    }

    static func hosts() -> (lan: String?, tailscale: String?) {
        self.selectHosts(from: self.interfaceAddresses())
    }

    static func selectHosts(from addresses: [(interface: String, host: String)]) -> (lan: String?, tailscale: String?) {
        (
            addresses.first { !$0.host.hasPrefix("169.254.") && !self.isTailscaleAddress($0.host, on: $0.interface) }?.host,
            addresses.first { self.isTailscaleAddress($0.host, on: $0.interface) }?.host)
    }

    static func isTailscaleAddress(_ host: String, on interface: String) -> Bool {
        var address = in_addr()
        guard interface.hasPrefix("utun"), inet_pton(AF_INET, host, &address) == 1 else { return false }
        return UInt32(bigEndian: address.s_addr) & 0xFFC0_0000 == 0x6440_0000
    }

    private static func interfaceAddresses() -> [(interface: String, host: String)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }

        var addresses: [(interface: String, host: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let address = current.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET)
            else {
                continue
            }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                address,
                socklen_t(address.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST)
            guard result == 0 else { continue }
            let endIndex = host.firstIndex(of: 0) ?? host.endIndex
            let bytes = host[..<endIndex].map { UInt8(bitPattern: $0) }
            guard let candidate = String(bytes: bytes, encoding: .utf8) else { continue }
            addresses.append((String(cString: current.pointee.ifa_name), candidate))
        }
        return addresses
    }

    private static func isProcessRunning(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private static func legacyHealthProbe(port: UInt16) -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/health") else { return false }
        let semaphore = DispatchSemaphore(value: 0)
        let result = LockedBool()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1.5)
        request.httpMethod = "GET"
        URLSession.shared.dataTask(with: request) { data, response, _ in
            defer { semaphore.signal() }
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200,
                  let data,
                  let body = String(data: data, encoding: .utf8)
            else {
                return
            }
            result.value = body.contains("\"service\":\"AgentMeter\"") ||
                body.contains("\"service\": \"AgentMeter\"")
        }.resume()
        if semaphore.wait(timeout: .now() + 2) == .timedOut {
            return false
        }
        return result.value
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var rawValue = false

    var value: Bool {
        get {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.rawValue
        }
        set {
            self.lock.lock()
            self.rawValue = newValue
            self.lock.unlock()
        }
    }
}
