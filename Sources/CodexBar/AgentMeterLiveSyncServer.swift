import CodexBarCore
import Foundation
import Network

final class AgentMeterLiveSyncServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.zain.agentmeter.live-sync")
    private let fileURL: URL
    private let snapshotReader: AgentMeterLiveSnapshotReader
    private let serviceName: String
    private let logger = CodexBarLog.logger(LogCategories.agentMeterBridge)
    private let stateLock = NSLock()
    private let authorizer = AgentMeterBridgeRequestAuthorizer()
    private let pairingCoordinator: AgentMeterBridgePairingCoordinator
    private let defaults: UserDefaults
    private let credentials: any AgentMeterCredentialStoring
    private let advertise: Bool
    private let routeOverride: (lan: String?, tailscale: String?)?
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: AgentMeterLiveSyncHTTPConnection] = [:]
    private var legacyToken: String?
    private var publishedPort: UInt16?

    init(
        fileURL: URL = AgentMeterPhoneSnapshotStore.defaultURL(),
        serviceName: String = AgentMeterBridgeTokenStore.serviceName(),
        pairingCoordinator: AgentMeterBridgePairingCoordinator = .shared,
        defaults: UserDefaults = .standard,
        credentials: any AgentMeterCredentialStoring = AgentMeterKeychainCredentialStore(),
        advertise: Bool = true,
        routeOverride: (lan: String?, tailscale: String?)? = nil,
        includeLiveDetails: Bool = true)
    {
        self.fileURL = fileURL
        self.snapshotReader = AgentMeterLiveSnapshotReader(
            fileURL: fileURL, includeLiveDetails: includeLiveDetails, routeOverride: routeOverride)
        self.serviceName = serviceName
        self.pairingCoordinator = pairingCoordinator
        self.defaults = defaults
        self.credentials = credentials
        self.advertise = advertise
        self.routeOverride = routeOverride
    }

    var pairingURL: URL? {
        self.pairingInvitation?.url
    }

    var pairingInvitation: AgentMeterBridgePairingInvitation? {
        self.stateLock.lock()
        let port = self.publishedPort
        self.stateLock.unlock()
        guard let port else { return nil }
        let hosts = self.routeOverride ?? AgentMeterBridgeRuntimeStore.hosts()
        return self.pairingCoordinator.createInvitation(
            serviceName: self.serviceName,
            directHost: hosts.lan,
            tailscaleHost: hosts.tailscale,
            directPort: port)
    }

    var isRunning: Bool {
        self.stateLock.lock()
        defer { self.stateLock.unlock() }
        return self.publishedPort != nil
    }

    func start() {
        self.queue.async {
            self.startOnQueue()
        }
    }

    func stop() {
        self.queue.async {
            self.clearListener()
            for connection in self.connections.values {
                connection.cancel()
            }
            self.connections.removeAll()
            self.logger.info("AgentMeter live bridge stopped")
        }
    }

    private func startOnQueue() {
        if self.listener != nil { return }
        guard let token = self.currentToken() else {
            self.logger.error("AgentMeter live bridge could not start because its Keychain token is unavailable")
            return
        }
        self.legacyToken = token

        let preferred = AgentMeterBridgeRuntimeStore.preferredPort(defaults: self.defaults)
        self.startListener(on: preferred.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
    }

    private func startListener(on port: NWEndpoint.Port) {
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: port)
            if self.advertise {
                listener.service = NWListener.Service(name: self.serviceName, type: AgentMeterBridgeTokenStore.serviceType)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                self.handleListenerState(state, requestedPort: port)
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            self.listener = listener
            listener.start(queue: self.queue)
        } catch {
            if port != .any, (error as? NWError) == .posix(.EADDRINUSE) {
                self.startListener(on: .any)
            } else {
                self.logger.error("AgentMeter live bridge failed to create listener: \(error.localizedDescription)")
            }
        }
    }

    private func currentToken() -> String? {
        if let legacyToken {
            return legacyToken
        }
        return AgentMeterBridgeTokenStore.loadOrCreate(store: self.credentials)
    }

    private func tokenForRequest(deviceID: String?) -> String? {
        if let deviceID,
           !deviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return AgentMeterBridgeTokenStore.tokenForRequest(
                deviceID: deviceID, defaults: self.defaults, store: self.credentials)
        }
        return AgentMeterBridgeTokenStore.loadOrCreate(store: self.credentials) ?? self.legacyToken
    }

    private func handleListenerState(_ state: NWListener.State, requestedPort: NWEndpoint.Port) {
        switch state {
        case .ready:
            let port = self.listener?.port?.rawValue ?? 0
            if port > 0 {
                self.stateLock.lock()
                self.publishedPort = port
                self.stateLock.unlock()
                AgentMeterBridgeRuntimeStore.save(port: port, defaults: self.defaults)
            }
            self.logger.info(
                "AgentMeter live bridge ready",
                metadata: [
                    "port": "\(port)",
                    "serviceName": self.serviceName,
                ])
        case .waiting(.posix(.EADDRINUSE)) where requestedPort != .any,
             .failed(.posix(.EADDRINUSE)) where requestedPort != .any:
            self.clearListener()
            self.startListener(on: .any)
        case let .failed(error):
            self.logger.error("AgentMeter live bridge failed: \(error.localizedDescription)")
            self.clearListener()
        case .cancelled:
            self.clearListener()
        case .setup, .waiting:
            break
        @unknown default:
            break
        }
    }

    private func clearListener() {
        self.stateLock.lock()
        let port = self.publishedPort
        self.publishedPort = nil
        self.stateLock.unlock()
        if let port {
            AgentMeterBridgeRuntimeStore.clearOwned(port: port, defaults: self.defaults)
        }
        self.listener?.cancel()
        self.listener = nil
    }

    private func accept(_ connection: NWConnection) {
        let handler = AgentMeterLiveSyncHTTPConnection(
            connection: connection,
            queue: self.queue,
            fileURL: self.fileURL,
            snapshotReader: self.snapshotReader,
            tokenProvider: { [weak self] deviceID in self?.tokenForRequest(deviceID: deviceID) },
            authorizer: self.authorizer,
            pairingCoordinator: self.pairingCoordinator,
            defaults: self.defaults,
            credentials: self.credentials,
            onComplete: { [weak self] id in
                self?.connections.removeValue(forKey: id)
            })
        self.connections[handler.id] = handler
        handler.start()
    }
}

final class AgentMeterLiveSyncHTTPConnection: @unchecked Sendable {
    var id: ObjectIdentifier {
        ObjectIdentifier(self)
    }

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let fileURL: URL
    private let snapshotReader: AgentMeterLiveSnapshotReader
    private let tokenProvider: @Sendable (String?) -> String?
    private let authorizer: AgentMeterBridgeRequestAuthorizer
    private let pairingCoordinator: AgentMeterBridgePairingCoordinator
    private let defaults: UserDefaults
    private let credentials: any AgentMeterCredentialStoring
    private let onComplete: @Sendable (ObjectIdentifier) -> Void
    private var buffer = Data()
    private var finished = false

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        fileURL: URL,
        snapshotReader: AgentMeterLiveSnapshotReader,
        tokenProvider: @escaping @Sendable (String?) -> String?,
        authorizer: AgentMeterBridgeRequestAuthorizer,
        pairingCoordinator: AgentMeterBridgePairingCoordinator,
        defaults: UserDefaults = .standard,
        credentials: any AgentMeterCredentialStoring = AgentMeterKeychainCredentialStore(),
        onComplete: @escaping @Sendable (ObjectIdentifier) -> Void)
    {
        self.connection = connection
        self.queue = queue
        self.fileURL = fileURL
        self.snapshotReader = snapshotReader
        self.tokenProvider = tokenProvider
        self.authorizer = authorizer
        self.pairingCoordinator = pairingCoordinator
        self.defaults = defaults
        self.credentials = credentials
        self.onComplete = onComplete
    }

    func start() {
        self.connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.receive()
            case .failed, .cancelled:
                self?.finish()
            case .setup, .preparing, .waiting:
                break
            @unknown default:
                break
            }
        }
        self.connection.start(queue: self.queue)
    }

    func cancel() {
        self.connection.cancel()
        self.finish()
    }

    private func receive() {
        self.connection.receive(minimumIncompleteLength: 1, maximumLength: 8 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
            }
            if self.buffer.count > 64 * 1024 {
                self.send(.badRequest("Request too large"))
                return
            }
            if let header = self.buffer.range(of: Data("\r\n\r\n".utf8)) {
                do {
                    let request = try AgentMeterLiveSyncHTTPRequest(data: self.buffer[..<header.lowerBound])
                    let body = self.buffer[header.upperBound...]
                    if body.count >= request.contentLength {
                        self.handleRequest(request, body: Data(body.prefix(request.contentLength)))
                        return
                    }
                } catch {
                    self.send(.badRequest("Invalid HTTP request"))
                    return
                }
            }
            if isComplete || error != nil {
                self.send(.badRequest("Incomplete request"))
                return
            }
            self.receive()
        }
    }

    private func handleRequest(_ request: AgentMeterLiveSyncHTTPRequest, body: Data) {
        if let response = self.pushTokenResponse(request: request, body: body, defaults: self.defaults) {
            self.send(response)
            return
        }
        guard request.method == "GET" else {
            self.send(.methodNotAllowed("Only GET is supported"))
            return
        }
        switch request.path {
        case "/health":
            self.send(.json(["status": "ok", "service": "AgentMeter"]))
        case "/pair/start":
            guard let url = self.pairingCoordinator.startCodePairing() else {
                self.send(.notFound("Start a new pairing code on the Mac"))
                return
            }
            self.send(.json(["invitation": url.absoluteString]))
        case "/pair/exchange":
            guard let session = request.queryItems["session"],
                  let share = request.queryItems["share"].flatMap(Data.init(agentMeterBase64URL:)),
                  let remoteAddress = self.remoteAddress
            else {
                self.send(.badRequest("Invalid pairing exchange"))
                return
            }
            switch self.pairingCoordinator.exchangeCodeShare(
                sessionID: session, phoneShare: share, remoteAddress: remoteAddress)
            {
            case let .success(response): self.send(.json(response))
            case let .failure(error): self.sendPairingResult(.failure(error))
            }
        case "/pair/finish":
            self.sendPairingFinish(request: request)
        case "/snapshot":
            guard self.isAuthorized(request: request) else {
                self.send(.unauthorized("Pair this iPhone from the AgentMeter Mac menu"))
                return
            }
            self.sendSnapshot()
        default:
            self.send(.notFound("Unknown AgentMeter bridge route"))
        }
    }

    func pushTokenResponse(
        request: AgentMeterLiveSyncHTTPRequest, body: Data, defaults: UserDefaults = .standard)
        -> AgentMeterLiveSyncHTTPResponse?
    {
        guard request.path == "/push-token" else { return nil }
        guard request.method == "POST" else { return .methodNotAllowed("Use POST to register a push token") }
        return AgentMeterBridgeRuntimeStore.updatePushDevices(defaults: defaults) { devices in
            guard self.isAuthorized(request: request, body: body) else {
                return .unauthorized("Pair this iPhone from the AgentMeter Mac menu")
            }
            guard let registration = try? JSONDecoder().decode(AgentMeterPushDevice.self, from: body),
                  registration.isValid
            else { return .badRequest("Invalid push registration") }
            let deviceID = request.headers[AgentMeterBridgeTokenStore.deviceHeader]?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let key: String
            if let deviceID, !deviceID.isEmpty {
                key = deviceID
            } else {
                // Old pairing links authenticate with a shared token. The signed body supplies the phone identity.
                struct LegacyIdentity: Decodable { let installationID: UUID }
                guard let identity = try? JSONDecoder().decode(LegacyIdentity.self, from: body) else {
                    return .badRequest("Missing installation ID")
                }
                key = "legacy:\(identity.installationID.uuidString)"
            }
            devices = devices.filter { $0.value != registration }
            devices[key] = registration
            return .json(["status": "ok"])
        }
    }

    private var remoteAddress: Data? {
        guard case let .hostPort(host, _) = self.connection.endpoint else { return nil }
        switch host {
        case let .ipv4(address):
            return address.rawValue
        case let .ipv6(address):
            let bytes = address.rawValue
            // IPv4-mapped IPv6 addresses share the same limit as native IPv4.
            let mappedPrefix = Data(repeating: 0, count: 10) + Data([0xff, 0xff])
            return bytes.starts(with: mappedPrefix) ? Data(bytes.suffix(4)) : bytes
        default:
            return nil
        }
    }

    private func sendPairingFinish(request: AgentMeterLiveSyncHTTPRequest) {
        guard let attempt = request.queryItems["attempt"],
              let session = request.queryItems["session"], let proof = request.queryItems["proof"]
        else {
            self.send(.badRequest("Invalid pairing request"))
            return
        }
        self.sendPairingResult(self.pairingCoordinator.finishCodePairing(
            sessionID: session, attempt: attempt, proof: proof, defaults: self.defaults, store: self.credentials))
    }

    private func sendPairingResult(_ result: Result<Data, AgentMeterBridgePairingError>) {
        switch result {
        case let .success(data):
            self.send(.ok(data, contentType: "application/json; charset=utf-8"))
        case .failure(.invalidRequest):
            self.send(.badRequest("Invalid pairing request"))
        case .failure(.sessionNotFound), .failure(.sessionExpired):
            self.send(.notFound("Start a new pairing code on the Mac"))
        case .failure(.tooManyAttempts), .failure(.addressLimitReached):
            self.send(.notFound("Start a new pairing code on the Mac"))
        case .failure(.badProof):
            self.send(.unauthorized("Pairing code rejected"))
        case .failure(.keychainUnavailable), .failure(.encryptionFailed):
            self.send(.serverError("Pairing failed"))
        }
    }

    private func isAuthorized(request: AgentMeterLiveSyncHTTPRequest, body: Data? = nil) -> Bool {
        let deviceID = request.headers[AgentMeterBridgeTokenStore.deviceHeader]
        guard let token = self.tokenProvider(deviceID) else {
            if self.shouldWriteAuthorizationDiagnostic(request: request, deviceIDPresent: deviceID != nil) {
                self.writeAuthorizationDiagnostic(
                    result: "denied",
                    reason: "missingToken",
                    request: request,
                    deviceIDPresent: deviceID != nil)
            }
            return false
        }
        let result = request.authorizationResult(using: self.authorizer, token: token, body: body)
        switch result {
        case .allowed:
            self.writeAuthorizationDiagnostic(
                result: "allowed",
                reason: nil,
                request: request,
                deviceIDPresent: deviceID != nil)
            return true
        case let .denied(reason):
            if self.shouldWriteAuthorizationDiagnostic(request: request, deviceIDPresent: deviceID != nil) {
                self.writeAuthorizationDiagnostic(
                    result: "denied",
                    reason: reason.rawValue,
                    request: request,
                    deviceIDPresent: deviceID != nil)
            }
            return false
        }
    }

    private func shouldWriteAuthorizationDiagnostic(
        request: AgentMeterLiveSyncHTTPRequest,
        deviceIDPresent: Bool)
        -> Bool
    {
        deviceIDPresent
            || request.headers[AgentMeterBridgeRequestAuth.timestampHeader] != nil
            || request.headers[AgentMeterBridgeRequestAuth.nonceHeader] != nil
            || request.headers[AgentMeterBridgeRequestAuth.signatureHeader] != nil
    }

    private func writeAuthorizationDiagnostic(
        result: String,
        reason: String,
        request: AgentMeterLiveSyncHTTPRequest,
        deviceIDPresent: Bool)
    {
        self.writeAuthorizationDiagnostic(
            result: result,
            reason: Optional(reason),
            request: request,
            deviceIDPresent: deviceIDPresent)
    }

    private func writeAuthorizationDiagnostic(
        result: String,
        reason: String?,
        request: AgentMeterLiveSyncHTTPRequest,
        deviceIDPresent: Bool)
    {
        let url = self.fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("bridge-auth-diagnostics.json")
        let timestampAgeSeconds = request.headers[AgentMeterBridgeRequestAuth.timestampHeader]
            .flatMap(TimeInterval.init)
            .map { Int(Date().timeIntervalSince1970 - $0) }
        var payload: [String: Any] = [
            "schemaVersion": 1,
            "generatedAt": ISO8601DateFormatter().string(from: Date()),
            "result": result,
            "method": request.method,
            "path": request.path,
            "deviceIDPresent": deviceIDPresent,
        ]
        if let reason {
            payload["reason"] = reason
        }
        if let timestampAgeSeconds {
            payload["timestampAgeSeconds"] = timestampAgeSeconds
        }
        if let nonceLength = request.headers[AgentMeterBridgeRequestAuth.nonceHeader]?.count {
            payload["nonceLength"] = nonceLength
        }
        if let signatureLength = request.headers[AgentMeterBridgeRequestAuth.signatureHeader]?.count {
            payload["signatureLength"] = signatureLength
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        else {
            return
        }
        do {
            try AgentMeterFileSecurity.ensurePrivateDirectory(url.deletingLastPathComponent())
            try data.write(to: url, options: [.atomic])
            try AgentMeterFileSecurity.applyPrivateFilePermissions(url)
        } catch {
            return
        }
    }

    private func sendSnapshot() {
        self.snapshotReader.read(on: self.queue) { [weak self] response in
            self?.send(response)
        }
    }

    private func send(_ response: AgentMeterLiveSyncHTTPResponse) {
        if self.finished { return }
        self.connection.send(content: response.data, completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
            self?.finish()
        })
    }

    private func finish() {
        if self.finished { return }
        self.finished = true
        self.onComplete(self.id)
    }
}

final class AgentMeterLiveSnapshotReader: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.zain.agentmeter.live-sync.snapshot", qos: .utility)
    private let fileURL: URL
    private let includeLiveDetails: Bool
    private let routeOverride: (lan: String?, tailscale: String?)?
    private let clock = ContinuousClock()
    private var count: LiveAgentCount?
    private var countExpiresAt: ContinuousClock.Instant?

    init(fileURL: URL, includeLiveDetails: Bool = true, routeOverride: (lan: String?, tailscale: String?)? = nil) {
        self.fileURL = fileURL
        self.includeLiveDetails = includeLiveDetails
        self.routeOverride = routeOverride
    }

    func read(
        on replyQueue: DispatchQueue,
        completion: @escaping @Sendable (AgentMeterLiveSyncHTTPResponse) -> Void)
    {
        self.queue.async {
            let response = self.response()
            replyQueue.async { completion(response) }
        }
    }

    private func response() -> AgentMeterLiveSyncHTTPResponse {
        do {
            let data = try Data(contentsOf: self.fileURL)
            guard !AgentMeterPhoneSnapshotStore.containsSensitiveMaterial(data) else {
                return .serverError("Snapshot failed the AgentMeter secret scan")
            }
            var snapshot = try AgentMeterPhoneSnapshotStore.decoder.decode(AgentMeterPhoneSnapshot.self, from: data)
            guard self.includeLiveDetails else { return .ok(data, contentType: "application/json; charset=utf-8") }
            if self.countExpiresAt.map({ self.clock.now >= $0 }) ?? true {
                self.count = LiveAgentCount.read()
                self.countExpiresAt = self.clock.now + .seconds(2)
            }
            let now = Date()
            let mode = UsagePoolPresentation.ClaudeMode.load()
            let activeClaudeID: String? = if mode?.isFresh(at: now) == true {
                (try? UsagePoolClaudeCache.accounts(home: FileManager.default.homeDirectoryForCurrentUser, now: now))?
                    .first(where: UsagePoolViewModel.isInUse)?.id
            } else {
                nil
            }
            snapshot.updateLiveDetails(count: self.count, mode: mode, now: now, activeClaudeID: activeClaudeID)
            let liveData = try AgentMeterPhoneSnapshotStore.encoder.encode(snapshot)
            guard !AgentMeterPhoneSnapshotStore.containsSensitiveMaterial(liveData) else {
                return .serverError("Snapshot failed the AgentMeter secret scan")
            }
            // Re-advertise the current tailnet address to authenticated clients, including older pairings.
            let hosts = self.routeOverride ?? AgentMeterBridgeRuntimeStore.hosts()
            return .ok(liveData, contentType: "application/json; charset=utf-8", tailscaleHost: hosts.tailscale)
        } catch {
            return .serverError("No sanitized AgentMeter snapshot is available yet")
        }
    }
}

struct AgentMeterLiveSyncHTTPRequest {
    let method: String
    let path: String
    let queryItems: [String: String]
    let headers: [String: String]
    let contentLength: Int

    init(data: Data) throws {
        guard let headerBlock = String(data: data, encoding: .utf8)
        else {
            throw AgentMeterLiveSyncHTTPRequestError.invalid
        }
        var lines = headerBlock.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            throw AgentMeterLiveSyncHTTPRequestError.invalid
        }
        lines.removeFirst()
        let requestParts = requestLine.split(separator: " ")
        guard requestParts.count >= 2 else {
            throw AgentMeterLiveSyncHTTPRequestError.invalid
        }
        self.method = String(requestParts[0]).uppercased()
        let target = String(requestParts[1])
        let components = URLComponents(string: target)
        self.path = components?.path ?? target
        var parsedQueryItems: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            if let value = item.value {
                parsedQueryItems[item.name] = value
            }
        }
        self.queryItems = parsedQueryItems
        var parsedHeaders: [String: String] = [:]
        for line in lines {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let key = line[..<separator].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if key == "content-length", parsedHeaders[key] != nil {
                throw AgentMeterLiveSyncHTTPRequestError.invalid
            }
            if !key.isEmpty {
                parsedHeaders[key] = value
            }
        }
        guard parsedHeaders["transfer-encoding"] == nil,
              let length = Int(parsedHeaders["content-length"] ?? "0"), (0...1024).contains(length)
        else { throw AgentMeterLiveSyncHTTPRequestError.invalid }
        self.headers = parsedHeaders
        self.contentLength = length
    }

    func authorizationResult(
        using authorizer: AgentMeterBridgeRequestAuthorizer, token: String, body: Data?)
        -> AgentMeterBridgeAuthorizationResult
    {
        authorizer.authorizationResult(
            method: self.method, path: self.path, headers: self.headers, token: token, body: body)
    }
}

private enum AgentMeterLiveSyncHTTPRequestError: Error {
    case invalid
}

struct AgentMeterLiveSyncHTTPResponse: Sendable {
    let data: Data

    static func ok(_ body: Data, contentType: String, tailscaleHost: String? = nil) -> AgentMeterLiveSyncHTTPResponse {
        self.response(code: 200, reason: "OK", body: body, contentType: contentType, tailscaleHost: tailscaleHost)
    }

    static func json(_ values: [String: String]) -> AgentMeterLiveSyncHTTPResponse {
        let body = (try? JSONEncoder().encode(values)) ?? Data("{}".utf8)
        return self.ok(body, contentType: "application/json; charset=utf-8")
    }

    static func badRequest(_ message: String) -> AgentMeterLiveSyncHTTPResponse {
        self.error(code: 400, reason: "Bad Request", message: message)
    }

    static func unauthorized(_ message: String) -> AgentMeterLiveSyncHTTPResponse {
        self.error(code: 401, reason: "Unauthorized", message: message)
    }

    static func notFound(_ message: String) -> AgentMeterLiveSyncHTTPResponse {
        self.error(code: 404, reason: "Not Found", message: message)
    }

    static func methodNotAllowed(_ message: String) -> AgentMeterLiveSyncHTTPResponse {
        self.error(code: 405, reason: "Method Not Allowed", message: message)
    }

    static func serverError(_ message: String) -> AgentMeterLiveSyncHTTPResponse {
        self.error(code: 503, reason: "Service Unavailable", message: message)
    }

    private static func error(code: Int, reason: String, message: String) -> AgentMeterLiveSyncHTTPResponse {
        let body = (try? JSONEncoder().encode(["error": message])) ?? Data("{}".utf8)
        return self.response(code: code, reason: reason, body: body, contentType: "application/json; charset=utf-8")
    }

    private static func response(
        code: Int,
        reason: String,
        body: Data,
        contentType: String,
        tailscaleHost: String? = nil)
        -> AgentMeterLiveSyncHTTPResponse
    {
        var headers = "HTTP/1.1 \(code) \(reason)\r\n"
        headers += "Content-Type: \(contentType)\r\n"
        headers += "Content-Length: \(body.count)\r\n"
        if let tailscaleHost {
            headers += "X-AgentMeter-Tailscale-Host: \(tailscaleHost)\r\n"
        }
        headers += "Cache-Control: no-store\r\n"
        headers += "Connection: close\r\n"
        headers += "\r\n"
        var data = Data(headers.utf8)
        data.append(body)
        return AgentMeterLiveSyncHTTPResponse(data: data)
    }
}

extension AgentMeterPhoneSnapshot {
    mutating func updateLiveDetails(
        count: LiveAgentCount?, mode: UsagePoolPresentation.ClaudeMode?, now: Date, activeClaudeID: String? = nil)
    {
        func engine(_ breakdown: LiveAgentCount.Breakdown) -> AgentMeterPhoneAgents.Engine {
            .init(sessions: breakdown.sessions, subagents: breakdown.subagents)
        }
        self.agents = count.map {
            .init(claude: engine($0.claude), codex: engine($0.codex), gemini: engine($0.gemini), partial: $0.partial)
        }
        self.workSeats = nil
        self.nextSeat = nil
        self.lastSwitch = nil
        let claude = self.providers.filter { ($0.providerID ?? $0.id) == "claude" }
        guard !claude.isEmpty, let mode else { return }

        func name(_ slot: Int) -> String {
            let label = claude.first { $0.id == "claude:cswap:\(slot)" }?.accountLabel
            return UsagePoolPresentation.displayName(label ?? "Login \(slot)", index: slot - 1)
        }

        if let event = mode.lastSwitch {
            let allowance = event.windows.contains("sevenDay") ? "weekly allowance" : "5-hour allowance"
            let reason = switch event.decision {
            case "work-handoff": "Work seat reached its \(allowance)"
            case "recover-work": "Previous seat unavailable or needs sign-in"
            case "return-to-work": "Work allowance available again"
            case "overflow-to-personal":
                switch event.trigger {
                case "stuck": "Work usage stopped updating near its limit"
                case "pace": "Work was on pace to reach its \(allowance)"
                default: "Work seats were at or near their limit"
                }
            default: "Changed Claude login"
            }
            self.lastSwitch = .init(at: event.at, from: name(event.from), to: name(event.to), reason: reason)
        }

        let activeID = activeClaudeID ?? claude.first(where: { $0.isActiveCLI == true })?.id
        guard mode.isFresh(at: now), activeID == "claude:cswap:\(mode.activeAccount)",
              let seats = mode.workSeats else { return }
        for index in self.providers.indices where self.providers[index].id.hasPrefix("claude:cswap:") {
            self.providers[index].isActiveCLI = self.providers[index].id == activeID
        }
        self.workSeats = seats.map { seat in
            let role: AgentMeterPhoneWorkSeat.Role = switch seat.role {
            case .active: .active
            case .next: .next
            case .spent: .spent
            case .lost, .unreadable: .noSeat
            }
            return .init(
                account: seat.account, name: name(seat.account), role: role, fiveHour: seat.fiveHour, weekly: seat.weekly,
                fiveHourReset: seat.resets?.fiveHour.map(Date.init(timeIntervalSince1970:)),
                weeklyReset: seat.resets?.sevenDay.map(Date.init(timeIntervalSince1970:)),
                backAt: seat.backAt.map(Date.init(timeIntervalSince1970:)))
        }
        self.nextSeat = mode.nextSeat
    }
}
