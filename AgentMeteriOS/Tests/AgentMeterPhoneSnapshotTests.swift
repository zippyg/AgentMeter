import Network
import XCTest

final class AgentMeterPhoneSnapshotTests: XCTestCase {
    func test_sampleSnapshotContainsClaudeAndCodex() throws {
        let snapshot = AgentMeterSampleData.snapshot(now: Date(timeIntervalSince1970: 1_812_998_400))

        XCTAssertEqual(snapshot.providers.map(\.id), ["claude", "codex"])
        XCTAssertEqual(snapshot.claude?.displayName, "Claude")
        XCTAssertEqual(snapshot.codex?.displayName, "Codex")
        XCTAssertEqual(snapshot.claude?.primaryWindow?.usedPercent, 42)
        XCTAssertEqual(snapshot.codex?.weeklyWindow?.usedPercent, 51)
    }

    func test_sampleJSONRoundTripsWithoutSecrets() throws {
        let data = AgentMeterSampleData.jsonData
        let decoded = try JSONDecoder.agentMeter.decode(AgentMeterPhoneSnapshot.self, from: data)
        let text = String(decoding: data, as: UTF8.self)

        XCTAssertEqual(decoded.providers.count, 2)
        XCTAssertFalse(text.localizedCaseInsensitiveContains("cookie"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("bearer"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("apiKey"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("secret"))
    }

    func test_bridgeRequestBuilderKeepsSignatureHeaderIsolated() throws {
        let signature = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNO123"
        let request = AgentMeterBridgeHTTPRequestBuilder.snapshotRequest(
            timestamp: "1780000000",
            nonce: "abcDEF1234567890_abcDEF1234567890",
            signature: signature,
            deviceID: nil)
        let lines = request.components(separatedBy: "\r\n")
        let signatureLine = try XCTUnwrap(lines.first { $0.hasPrefix("X-AgentMeter-Bridge-Signature: ") })

        XCTAssertEqual(signatureLine, "X-AgentMeter-Bridge-Signature: \(signature)")
        XCTAssertTrue(lines.contains("Connection: close"))
        XCTAssertTrue(request.hasSuffix("\r\n\r\n"))
    }

    func test_securePairingInvitationDoesNotRequireTokenInURL() throws {
        let macKey = String(repeating: "A", count: 43)
        let url = try XCTUnwrap(URL(string: """
        agentmeter://pair?v=2&service=AgentMeter%20Test&type=_agentmeter._tcp&session=abcdefghijklmnopqrstuv&macKey=\(macKey)&host=127.0.0.1&port=54042
        """))
        let invitation = try XCTUnwrap(AgentMeterBridgePairingInvitation(url: url))

        XCTAssertEqual(invitation.serviceName, "AgentMeter Test")
        XCTAssertEqual(invitation.sessionID, "abcdefghijklmnopqrstuv")
        XCTAssertEqual(invitation.macPublicKey, macKey)
        XCTAssertEqual(invitation.directHost, "127.0.0.1")
        XCTAssertEqual(invitation.directPort, 54042)
        XCTAssertNil(invitation.tailscaleHost)
        let tailscaleURL = try XCTUnwrap(URL(string: url.absoluteString + "&tailscaleHost=100.64.12.3"))
        XCTAssertEqual(AgentMeterBridgePairingInvitation(url: tailscaleURL)?.tailscaleHost, "100.64.12.3")
        XCTAssertNil(AgentMeterBridgePairing(url: url))
    }

    func test_manualPairingUsesAddressWithoutBonjour() throws {
        let endpoint = try XCTUnwrap(AgentMeterBridgeClient.manualPairingEndpoint("100.64.12.3:54042"))
        XCTAssertEqual(endpoint, .hostPort(host: "100.64.12.3", port: 54042))
        XCTAssertEqual(AgentMeterBridgeClient.manualPairingEndpoint("100.64.12.3"),
                       .hostPort(host: "100.64.12.3", port: 60975))
        XCTAssertEqual(AgentMeterBridgeClient.manualPairingEndpoint("[::1]:54042"),
                       .hostPort(host: "::1", port: 54042))
        XCTAssertNil(AgentMeterBridgeClient.manualPairingEndpoint("mac.local:"))
        XCTAssertNil(AgentMeterBridgeClient.manualPairingEndpoint("100.64.12.3:0"))
        XCTAssertNil(AgentMeterBridgeClient.manualPairingEndpoint("100.64.12.3/other"))
    }

    func test_pairingFinishRequestDoesNotTransmitCodeOrToken() throws {
        let request = AgentMeterBridgeHTTPRequestBuilder.pairingFinishRequest(
            sessionID: "abcdefghijklmnopqrstuv",
            clientPublicKey: "client_public_key_value",
            proof: "proof_value")

        XCTAssertTrue(request.hasPrefix("GET /pair/finish?"))
        XCTAssertTrue(request.contains("session=abcdefghijklmnopqrstuv"))
        XCTAssertTrue(request.contains("clientKey=client_public_key_value"))
        XCTAssertTrue(request.contains("proof=proof_value"))
        XCTAssertFalse(request.localizedCaseInsensitiveContains("token"))
        XCTAssertFalse(request.localizedCaseInsensitiveContains("code"))
        XCTAssertTrue(request.hasSuffix("\r\n\r\n"))
    }

    func test_storeLoadsMacContractSnapshotAndFiltersToPrimaryProviders() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentmeter-ios-store-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileURL = directory.appendingPathComponent(AgentMeterPhoneSnapshotStore.filename)
        defer { try? FileManager.default.removeItem(at: directory) }

        let json = """
        {
          "generatedAt": "2026-06-14T17:12:00Z",
          "providers": [
            {
              "dailyUsage": [
                {
                  "costUSD": 1.25,
                  "dayKey": "2026-06-14",
                  "totalTokens": 123000
                }
              ],
              "displayName": "Gemini",
              "id": "gemini",
              "source": {
                "confidence": "private",
                "label": "Hidden fixture"
              },
              "status": "ok",
              "updatedAt": "2026-06-14T17:11:00Z",
              "windows": []
            },
            {
              "accountLabel": "Personal",
              "dailyUsage": [
                {
                  "costUSD": 2.16,
                  "dayKey": "2026-06-14",
                  "totalTokens": 252000
                }
              ],
              "displayName": "Codex",
              "id": "codex",
              "plan": "Plus",
              "source": {
                "confidence": "derived",
                "detail": "Local JSONL usage projection",
                "label": "Local snapshot"
              },
              "staleAfter": "2026-06-14T17:27:00Z",
              "status": "ok",
              "tokenUsage": {
                "currencyCode": "USD",
                "last30DaysCostUSD": 37.2,
                "last30DaysLabel": "30d",
                "last30DaysTokens": 4600000,
                "sessionCostUSD": 2.16,
                "sessionLabel": "Today",
                "sessionTokens": 252000
              },
              "updatedAt": "2026-06-14T17:11:00Z",
              "windows": [
                {
                  "id": "session",
                  "remainingPercent": 76,
                  "resetDescription": "3h",
                  "resetsAt": "2026-06-14T20:12:00Z",
                  "title": "Session",
                  "usedPercent": 24,
                  "windowMinutes": 300
                }
              ]
            },
            {
              "dailyUsage": [],
              "displayName": "Claude",
              "id": "claude",
              "source": {
                "confidence": "local",
                "label": "Local snapshot"
              },
              "status": "stale",
              "updatedAt": "2026-06-14T17:10:00Z",
              "windows": [
                {
                  "id": "session",
                  "remainingPercent": 58,
                  "title": "Session",
                  "usedPercent": 42,
                  "windowMinutes": 300
                }
              ]
            }
          ]
        }
        """
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: fileURL)

        let snapshot = try XCTUnwrap(try AgentMeterPhoneSnapshotStore.load(fileURL: fileURL))

        XCTAssertEqual(snapshot.providers.map(\.id), ["claude", "codex"])
        XCTAssertEqual(snapshot.codex?.tokenUsage?.sessionTokens, 252_000)
        XCTAssertEqual(snapshot.codex?.dailyUsage.first?.costUSD, 2.16)
        XCTAssertEqual(snapshot.claude?.primaryWindow?.usedPercent, 42)
    }

    func test_phoneSnapshotNormalizesLegacyQuotaAliasesForPrimaryProviders() throws {
        let aliases = """
        { "id": "primary", "title": "Session", "usedPercent": 19 },
        { "id": "secondary", "title": "Weekly", "usedPercent": 32 }
        """
        let canonical = """
        {
          "id": "session",
          "title": "Session",
          "usedPercent": 19,
          "resetsAt": "2026-08-26T22:00:00Z",
          "windowMinutes": 300
        },
        {
          "id": "weekly",
          "title": "Weekly",
          "usedPercent": 32,
          "resetsAt": "2026-08-30T02:00:00Z",
          "windowMinutes": 10080
        }
        """

        for providerID in ["claude", "codex"] {
            for aliasFirst in [true, false] {
                let windows = aliasFirst ? "\(aliases),\(canonical)" : "\(canonical),\(aliases)"
                let json = """
                {
                  "generatedAt": "2026-08-26T19:00:00Z",
                  "providers": [{
                    "displayName": "\(providerID)",
                    "id": "\(providerID)",
                    "source": { "confidence": "derived", "label": "AgentMeter snapshot" },
                    "status": "ok",
                    "updatedAt": "2026-08-26T19:00:00Z",
                    "windows": [\(windows)]
                  }]
                }
                """

                let snapshot = try JSONDecoder.agentMeter.decode(
                    AgentMeterPhoneSnapshot.self,
                    from: Data(json.utf8))
                let provider = try XCTUnwrap(snapshot.providers.first)

                XCTAssertEqual(provider.windows.map(\.id), ["session", "weekly"])
                XCTAssertNotNil(provider.primaryWindow?.resetsAt)
                XCTAssertEqual(provider.primaryWindow?.windowMinutes, 300)
                XCTAssertEqual(provider.weeklyWindow?.windowMinutes, 10080)
            }
        }
    }

    func test_quotaAliasNormalizationPreservesCanonicalWindowSemantics() throws {
        let now = Date(timeIntervalSince1970: 1_812_998_400)
        let aliasOnly = AgentMeterPhoneProvider.fixture(
            id: "claude",
            now: now,
            windows: [
                AgentMeterPhoneUsageWindow(
                    id: "secondary",
                    title: "Weekly",
                    usedPercent: 32,
                    remainingPercent: 68,
                    resetsAt: nil,
                    resetDescription: nil,
                    windowMinutes: 10080),
            ])
        XCTAssertEqual(aliasOnly.windows.map(\.id), ["weekly"])
        XCTAssertNil(aliasOnly.primaryWindow)
        XCTAssertEqual(aliasOnly.weeklyWindow?.usedPercent, 32)

        let nonPrimary = AgentMeterPhoneProvider.fixture(
            id: "gemini",
            now: now,
            windows: [
                AgentMeterPhoneUsageWindow(
                    id: "primary",
                    title: "Flash",
                    usedPercent: 12,
                    remainingPercent: 88,
                    resetsAt: nil,
                    resetDescription: nil,
                    windowMinutes: nil),
                AgentMeterPhoneUsageWindow(
                    id: "secondary",
                    title: "Pro",
                    usedPercent: 24,
                    remainingPercent: 76,
                    resetsAt: nil,
                    resetDescription: nil,
                    windowMinutes: nil),
            ])
        XCTAssertEqual(nonPrimary.windows.map(\.id), ["primary", "secondary"])
        XCTAssertEqual(nonPrimary.primaryWindow?.title, "Flash")
        XCTAssertEqual(nonPrimary.weeklyWindow?.title, "Pro")
    }

    func test_storeSavesPrimaryProjectionWithoutSecrets() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentmeter-ios-save-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileURL = directory.appendingPathComponent(AgentMeterPhoneSnapshotStore.filename)
        defer { try? FileManager.default.removeItem(at: directory) }

        var snapshot = AgentMeterSampleData.snapshot(now: Date(timeIntervalSince1970: 1_812_998_400))
        snapshot.providers.append(AgentMeterPhoneProvider(
            id: "gemini",
            displayName: "Gemini",
            accountLabel: nil,
            plan: nil,
            windows: [],
            tokenUsage: nil,
            dailyUsage: [],
            source: AgentMeterPhoneSource(confidence: .local, label: "fixture"),
            status: .ok,
            updatedAt: snapshot.generatedAt,
            staleAfter: nil))

        try AgentMeterPhoneSnapshotStore.save(snapshot, fileURL: fileURL)

        let data = try Data(contentsOf: fileURL)
        let text = String(decoding: data, as: UTF8.self)
        let decoded = try JSONDecoder.agentMeter.decode(AgentMeterPhoneSnapshot.self, from: data)

        XCTAssertEqual(decoded.providers.map(\.id), ["claude", "codex"])
        XCTAssertFalse(text.localizedCaseInsensitiveContains("cookie"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("bearer"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("apiKey"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("secret"))
    }

    func test_storeRejectsSensitiveMaterialBeforeWriting() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentmeter-ios-secret-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileURL = directory.appendingPathComponent(AgentMeterPhoneSnapshotStore.filename)
        defer { try? FileManager.default.removeItem(at: directory) }

        var snapshot = AgentMeterSampleData.snapshot(now: Date(timeIntervalSince1970: 1_812_998_400))
        snapshot.providers[0].source.detail = "Bearer token fixture"

        XCTAssertThrowsError(try AgentMeterPhoneSnapshotStore.save(snapshot, fileURL: fileURL)) { error in
            XCTAssertEqual(error as? AgentMeterPhoneSnapshotStoreError, .sensitiveMaterialDetected)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func test_importSnapshotPersistsPrimaryProjection() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentmeter-ios-import-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let importURL = directory.appendingPathComponent("snapshot.json")
        let fileURL = directory.appendingPathComponent(AgentMeterPhoneSnapshotStore.filename)
        defer { try? FileManager.default.removeItem(at: directory) }

        var snapshot = AgentMeterSampleData.snapshot(now: Date(timeIntervalSince1970: 1_812_998_400))
        snapshot.providers.append(AgentMeterPhoneProvider(
            id: "gemini",
            displayName: "Gemini",
            accountLabel: nil,
            plan: nil,
            windows: [],
            tokenUsage: nil,
            dailyUsage: [],
            source: AgentMeterPhoneSource(confidence: .local, label: "fixture"),
            status: .ok,
            updatedAt: snapshot.generatedAt,
            staleAfter: nil))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try AgentMeterPhoneSnapshotStore.encoder.encode(snapshot).write(to: importURL)

        let imported = try AgentMeterPhoneSnapshotStore.importSnapshot(from: importURL, fileURL: fileURL)
        let persisted = try XCTUnwrap(try AgentMeterPhoneSnapshotStore.load(fileURL: fileURL))

        XCTAssertEqual(imported.providers.map(\.id), ["claude", "codex"])
        XCTAssertEqual(persisted.providers.map(\.id), ["claude", "codex"])
    }

    func test_importSnapshotRejectsSensitiveRawInputBeforeWriting() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentmeter-ios-import-secret-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let importURL = directory.appendingPathComponent("snapshot.json")
        let fileURL = directory.appendingPathComponent(AgentMeterPhoneSnapshotStore.filename)
        defer { try? FileManager.default.removeItem(at: directory) }

        var object = try JSONSerialization.jsonObject(with: AgentMeterSampleData.jsonData) as? [String: Any]
        object?["apiKey"] = "fixture-value"
        let data = try JSONSerialization.data(withJSONObject: object as Any, options: [.prettyPrinted])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: importURL)

        XCTAssertThrowsError(try AgentMeterPhoneSnapshotStore.importSnapshot(from: importURL, fileURL: fileURL)) { error in
            XCTAssertEqual(error as? AgentMeterPhoneSnapshotStoreError, .sensitiveMaterialDetected)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func test_loadOrSampleReturnsEmptySnapshotWhenCacheIsMissing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentmeter-ios-missing-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileURL = directory.appendingPathComponent(AgentMeterPhoneSnapshotStore.filename)
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = AgentMeterPhoneSnapshotStore.loadOrSample(
            fileURL: fileURL,
            now: Date(timeIntervalSince1970: 1_812_998_400))

        XCTAssertEqual(result.source, .missing(fileURL))
        XCTAssertTrue(result.snapshot.providers.isEmpty)
        XCTAssertTrue(result.snapshot.isEmpty)
        XCTAssertFalse(result.snapshot.isSampleData)
        XCTAssertFalse(result.snapshot.isStale(reference: Date(timeIntervalSince1970: 1_812_998_400)))
    }

    func test_snapshotIsGloballyStaleOnlyWhenEveryProviderIsStale() throws {
        let now = Date(timeIntervalSince1970: 1_812_998_400)
        var snapshot = AgentMeterSampleData.snapshot(now: now)
        snapshot.providers[0].staleAfter = now.addingTimeInterval(-60)
        snapshot.providers[1].staleAfter = now.addingTimeInterval(60)

        XCTAssertFalse(snapshot.isStale(reference: now))
        XCTAssertTrue(snapshot.hasStaleProvider(reference: now))
        XCTAssertEqual(snapshot.providers[0].displayStatus(reference: now), .stale)
        XCTAssertEqual(snapshot.providers[1].displayStatus(reference: now), .ok)

        snapshot.providers[1].status = .stale

        XCTAssertTrue(snapshot.isStale(reference: now))
    }

    func test_usageRangesExposeKnownWindowsWithoutInventingLifetimeTotals() throws {
        let snapshot = AgentMeterSampleData.snapshot(now: Date(timeIntervalSince1970: 1_812_998_400))
        let insights = AgentMeterPhoneInsights(snapshot: snapshot)

        XCTAssertEqual(insights.totals(for: .currentSession).tokens, 670_000)
        XCTAssertEqual(try XCTUnwrap(insights.totals(for: .currentSession).costUSD), 6.98, accuracy: 0.0001)
        XCTAssertEqual(insights.totals(for: .weekly).tokens, 1_720_000)
        XCTAssertEqual(try XCTUnwrap(insights.totals(for: .weekly).costUSD), 17.93, accuracy: 0.0001)
        XCTAssertEqual(insights.totals(for: .all).tokens, 13_500_000)
        XCTAssertEqual(try XCTUnwrap(insights.totals(for: .all).costUSD), 128.60, accuracy: 0.0001)
        XCTAssertNil(insights.totals(for: .fullTime).tokens)
        XCTAssertNil(insights.totals(for: .fullTime).costUSD)
    }

    func test_formatterUsesNAForUnavailableMetricValues() throws {
        XCTAssertEqual(AgentMeterFormat.compactNumber(nil), "NA")
        XCTAssertEqual(AgentMeterFormat.money(nil), "NA")
        XCTAssertEqual(AgentMeterFormat.percent(nil), "NA")
    }

    func test_agentMeterIdentityUsesOwnMarkInsteadOfProviderIcon() throws {
        XCTAssertEqual(AgentMeterIdentityAsset.imageName, "AgentMeterIdentityIcon")
        XCTAssertNil(AgentMeterProviderAsset.iconName(for: "agentmeter"))
        XCTAssertEqual(AgentMeterProviderAsset.iconName(for: "claudeCode"), "ClaudeCodeIcon")
    }

    func test_resetTextUsesResetsAtAndDoesNotDuplicatePrefixes() throws {
        let now = Date(timeIntervalSince1970: 1_812_998_400)
        let window = AgentMeterPhoneUsageWindow(
            id: "session",
            title: "Session",
            usedPercent: 20,
            remainingPercent: 80,
            resetsAt: now.addingTimeInterval(90 * 60),
            resetDescription: "Resets in 2h",
            windowMinutes: 300)

        XCTAssertEqual(AgentMeterFormat.resetText(for: window, from: now), "Resets in 1h 30m")
        XCTAssertEqual(
            AgentMeterFormat.resetText(resetsAt: nil, resetDescription: "2h", from: now),
            "Resets in 2h")
        XCTAssertEqual(
            AgentMeterFormat.resetText(resetsAt: nil, resetDescription: "Resets in 2h", from: now),
            "Resets in 2h")
        XCTAssertEqual(
            AgentMeterFormat.resetText(resetsAt: nil, resetDescription: "Jun 17 at 2:19AM", from: now),
            "Resets Jun 17 at 2:19AM")
        XCTAssertEqual(
            AgentMeterFormat.resetMetricText(resetsAt: window.resetsAt, resetDescription: window.resetDescription, from: now),
            "1h 30m")
        XCTAssertEqual(
            AgentMeterFormat.resetMetricText(resetsAt: nil, resetDescription: "Jun 17 at 2:19AM", from: now),
            "Jun 17 at 2:19AM")
        XCTAssertNil(AgentMeterFormat.resetText(
            resetsAt: now.addingTimeInterval(-60),
            resetDescription: "Resets in 2h",
            from: now))
    }

    func test_paceProjectionShowsEmptyBeforeResetWhenUsageRateIsTooHigh() throws {
        let generatedAt = Date(timeIntervalSince1970: 1_812_998_400)
        let window = AgentMeterPhoneUsageWindow(
            id: "session",
            title: "Session",
            usedPercent: 50,
            remainingPercent: 50,
            resetsAt: generatedAt.addingTimeInterval(2 * 60 * 60),
            resetDescription: "2h",
            windowMinutes: 180)

        let projection = try XCTUnwrap(window.paceProjection(
            observedAt: generatedAt,
            referenceDate: generatedAt))

        XCTAssertTrue(projection.emptiesBeforeReset)
        XCTAssertEqual(projection.markerPercent, 2.0 / 3.0, accuracy: 0.0001)
    }

    func test_paceProjectionSuppressesExpiredAndAlreadyPassedForecasts() throws {
        let referenceDate = Date(timeIntervalSince1970: 1_812_998_400)
        let expired = AgentMeterPhoneUsageWindow(
            id: "weekly",
            title: "Weekly",
            usedPercent: 13,
            remainingPercent: 87,
            resetsAt: referenceDate.addingTimeInterval(-60),
            resetDescription: nil,
            windowMinutes: 10080)
        XCTAssertNil(expired.paceProjection(
            observedAt: referenceDate.addingTimeInterval(-7 * 24 * 60 * 60),
            referenceDate: referenceDate))

        let forecastAlreadyPassed = AgentMeterPhoneUsageWindow(
            id: "session",
            title: "Session",
            usedPercent: 90,
            remainingPercent: 10,
            resetsAt: referenceDate.addingTimeInterval(2 * 60 * 60),
            resetDescription: nil,
            windowMinutes: 600)
        XCTAssertNil(forecastAlreadyPassed.paceProjection(
            observedAt: referenceDate.addingTimeInterval(-2 * 60 * 60),
            referenceDate: referenceDate))
    }

    func test_providerProjectionUsesObservationTimeAndSuppressesStaleData() throws {
        let referenceDate = Date(timeIntervalSince1970: 1_812_998_400)
        let window = AgentMeterPhoneUsageWindow(
            id: "session",
            title: "Session",
            usedPercent: 50,
            remainingPercent: 50,
            resetsAt: referenceDate.addingTimeInterval(2 * 60 * 60),
            resetDescription: nil,
            windowMinutes: 180)
        var provider = AgentMeterPhoneProvider.fixture(
            id: "codex",
            now: referenceDate,
            windows: [window])

        let projection = try XCTUnwrap(provider.paceProjection(for: window, referenceDate: referenceDate))
        XCTAssertEqual(projection.markerPercent, 2.0 / 3.0, accuracy: 0.0001)

        provider.staleAfter = referenceDate
        XCTAssertNil(provider.paceProjection(for: window, referenceDate: referenceDate))
    }

    func test_defaultURLUsesFallbackWhenAppGroupIsNotConfigured() throws {
        let fileManager = FileManager.default

        let defaultURL = AgentMeterPhoneSnapshotStore.defaultURL(
            fileManager: fileManager,
            infoDictionary: [AgentMeterPhoneSnapshotStore.appGroupIdentifierInfoKey: ""])

        XCTAssertEqual(defaultURL, AgentMeterPhoneSnapshotStore.fallbackURL(fileManager: fileManager))
    }

    func test_configuredAppGroupIdentifierAcceptsOnlyGroupPrefixedValues() throws {
        XCTAssertNil(AgentMeterPhoneSnapshotStore.configuredAppGroupIdentifier(infoDictionary: [:]))
        XCTAssertNil(AgentMeterPhoneSettings.configuredAppGroupIdentifier(infoDictionary: [:]))
        XCTAssertNil(AgentMeterPhoneSnapshotStore.configuredAppGroupIdentifier(infoDictionary: [
            AgentMeterPhoneSnapshotStore.appGroupIdentifierInfoKey: "  ",
        ]))
        XCTAssertNil(AgentMeterPhoneSnapshotStore.configuredAppGroupIdentifier(infoDictionary: [
            AgentMeterPhoneSnapshotStore.appGroupIdentifierInfoKey: "TEAM123456.com.zain.agentmeter",
        ]))
        XCTAssertNil(AgentMeterPhoneSnapshotStore.configuredAppGroupIdentifier(infoDictionary: [
            AgentMeterPhoneSnapshotStore.appGroupIdentifierInfoKey: "group.",
        ]))
        XCTAssertEqual(
            AgentMeterPhoneSnapshotStore.configuredAppGroupIdentifier(infoDictionary: [
                AgentMeterPhoneSnapshotStore.appGroupIdentifierInfoKey: " group.com.saintyhird.agentmeter ",
            ]),
            "group.com.saintyhird.agentmeter")
        XCTAssertEqual(
            AgentMeterPhoneSettings.configuredAppGroupIdentifier(infoDictionary: [
                AgentMeterPhoneSnapshotStore.appGroupIdentifierInfoKey: " group.com.saintyhird.agentmeter ",
            ]),
            "group.com.saintyhird.agentmeter")
    }

    func test_activitySnapshotIsSmallAndCombined() throws {
        #if canImport(ActivityKit)
        let snapshot = AgentMeterActivitySnapshot(snapshot: AgentMeterSampleData.snapshot())

        XCTAssertEqual(snapshot.providers.map(\.id), ["claude", "codex"])
        XCTAssertEqual(snapshot.providers.count, 2)
        XCTAssertEqual(snapshot.peakSessionUsedPercent, 42)

        let claude = try XCTUnwrap(snapshot.providers.first { $0.id == "claude" })
        XCTAssertEqual(claude.sessionWindow?.id, "session")
        XCTAssertEqual(claude.sessionWindow?.title, "Session")
        XCTAssertEqual(claude.sessionWindow?.usedPercent, 42)
        XCTAssertEqual(claude.weeklyWindow?.id, "weekly")
        XCTAssertEqual(claude.weeklyWindow?.title, "Weekly")
        XCTAssertEqual(claude.weeklyWindow?.usedPercent, 63)
        XCTAssertNotNil(claude.updatedAt)

        let codex = try XCTUnwrap(snapshot.providers.first { $0.id == "codex" })
        XCTAssertEqual(codex.sessionWindow?.id, "session")
        XCTAssertEqual(codex.sessionWindow?.title, "Session")
        XCTAssertEqual(codex.sessionWindow?.usedPercent, 24)
        XCTAssertEqual(codex.weeklyWindow?.id, "weekly")
        XCTAssertEqual(codex.weeklyWindow?.title, "Weekly")
        XCTAssertEqual(codex.weeklyWindow?.usedPercent, 51)
        XCTAssertNotNil(codex.updatedAt)
        #endif
    }

    func test_activityProviderDecodesLegacyStateWithoutObservationMetadata() throws {
        #if canImport(ActivityKit)
        let json = """
        {
          "displayName": "Claude",
          "id": "claude",
          "sessionWindow": null,
          "status": "ok",
          "weeklyWindow": null
        }
        """

        let provider = try JSONDecoder.agentMeter.decode(AgentMeterActivityProvider.self, from: Data(json.utf8))
        XCTAssertNil(provider.updatedAt)
        XCTAssertNil(provider.staleAfter)
        XCTAssertTrue(provider.isStale(
            reference: Date(timeIntervalSince1970: 1_812_998_400),
            activityIsStale: true))
        #endif
    }

    func test_dailyUsageChartKeepsLatestSevenDaysAndNormalizesByTokens() throws {
        let points = (1...9).map { day in
            AgentMeterPhoneDailyUsagePoint(
                dayKey: "2026-06-\(String(format: "%02d", day))",
                totalTokens: day * 100,
                costUSD: Double(day))
        }

        let model = AgentMeterDailyUsageChartModel(dailyUsage: points)

        XCTAssertEqual(model.points.map(\.dayKey), [
            "2026-06-03",
            "2026-06-04",
            "2026-06-05",
            "2026-06-06",
            "2026-06-07",
            "2026-06-08",
            "2026-06-09",
        ])
        XCTAssertEqual(model.points.last?.normalizedHeight, 1)
        XCTAssertEqual(model.points.first?.shortLabel, "03")
        XCTAssertEqual(model.totalTokens, 4_200)
        XCTAssertEqual(model.totalCostUSD, 42)
    }

    func test_dailyUsageChartFallsBackToCostWhenTokensAreMissing() throws {
        let points = [
            AgentMeterPhoneDailyUsagePoint(dayKey: "2026-06-12", totalTokens: nil, costUSD: 1.5),
            AgentMeterPhoneDailyUsagePoint(dayKey: "2026-06-13", totalTokens: nil, costUSD: 3.0),
        ]

        let model = AgentMeterDailyUsageChartModel(dailyUsage: points)

        XCTAssertNil(model.totalTokens)
        XCTAssertEqual(model.totalCostUSD, 4.5)
        XCTAssertEqual(model.points.map(\.normalizedHeight), [0.5, 1.0])
    }

    func test_phoneInsightsAggregatePrimarySnapshot() throws {
        let now = Date(timeIntervalSince1970: 1_812_998_400)
        let snapshot = AgentMeterSampleData.snapshot(now: now)

        let insights = AgentMeterPhoneInsights(snapshot: snapshot, referenceDate: now)

        XCTAssertEqual(insights.providerCount, 2)
        XCTAssertEqual(insights.attentionProviderCount, 0)
        XCTAssertEqual(insights.totalSessionTokens, 670_000)
        XCTAssertEqual(try XCTUnwrap(insights.totalSessionCostUSD), 6.98, accuracy: 0.0001)
        XCTAssertEqual(insights.currencyCode, "USD")
        XCTAssertEqual(insights.peakSessionUsage?.providerID, "claude")
        XCTAssertEqual(insights.peakSessionUsage?.usedPercent, 42)
        XCTAssertEqual(insights.nextReset?.providerID, "claude")
        XCTAssertEqual(insights.combinedDailyUsage.count, 3)
        XCTAssertEqual(insights.combinedDailyUsage.first?.dayKey, "2026-06-12")
        XCTAssertEqual(insights.combinedDailyUsage.last?.dayKey, "2026-06-14")
        XCTAssertEqual(insights.combinedDailyUsage.last?.totalTokens, 670_000)
        XCTAssertEqual(try XCTUnwrap(insights.combinedDailyUsage.last?.costUSD), 6.98, accuracy: 0.0001)
    }

    func test_phoneInsightsExcludeStaleProvidersAndExpiredResets() throws {
        let now = Date(timeIntervalSince1970: 1_812_998_400)
        var staleSnapshot = AgentMeterSampleData.snapshot(now: now)
        for index in staleSnapshot.providers.indices {
            staleSnapshot.providers[index].staleAfter = now
        }
        let staleInsights = AgentMeterPhoneInsights(snapshot: staleSnapshot, referenceDate: now)
        XCTAssertEqual(staleInsights.attentionProviderCount, 2)
        XCTAssertNil(staleInsights.nextReset)

        var expiredSnapshot = AgentMeterSampleData.snapshot(now: now)
        for providerIndex in expiredSnapshot.providers.indices {
            expiredSnapshot.providers[providerIndex].staleAfter = now.addingTimeInterval(60)
            for windowIndex in expiredSnapshot.providers[providerIndex].windows.indices {
                expiredSnapshot.providers[providerIndex].windows[windowIndex].resetsAt = now.addingTimeInterval(-60)
                expiredSnapshot.providers[providerIndex].windows[windowIndex].resetDescription = nil
            }
        }
        let expiredInsights = AgentMeterPhoneInsights(snapshot: expiredSnapshot, referenceDate: now)
        XCTAssertEqual(expiredInsights.attentionProviderCount, 0)
        XCTAssertNil(expiredInsights.nextReset)
    }
}

private extension AgentMeterPhoneProvider {
    static func fixture(
        id: String,
        now: Date,
        windows: [AgentMeterPhoneUsageWindow])
        -> AgentMeterPhoneProvider
    {
        AgentMeterPhoneProvider(
            id: id,
            displayName: id.capitalized,
            windows: windows,
            source: AgentMeterPhoneSource(confidence: .derived, label: "fixture"),
            status: .ok,
            updatedAt: now,
            staleAfter: now.addingTimeInterval(60))
    }
}

private extension JSONDecoder {
    static var agentMeter: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

extension AgentMeterPhoneSnapshotTests {
    func test_twoClaudeAccountsSurviveProjectionAndRoundTrip() throws {
        let json = #"""
        {"schemaVersion":3,"generatedAt":"2027-01-15T08:00:00Z","providers":[
          {"id":"claude:cswap:1","providerID":"claude","accountID":"cswap:1","accountLabel":"Account 1",
           "displayName":"Claude","isActiveCLI":false,"windows":[{"id":"session","title":"5-hour","usedPercent":15}],
           "source":{"confidence":"local","label":"claude-swap"},"updatedAt":"2027-01-15T08:00:00Z"},
          {"id":"claude:cswap:2","providerID":"claude","accountID":"cswap:2","accountLabel":"Account 2",
           "displayName":"Claude","isActiveCLI":true,"windows":[{"id":"weekly","title":"Weekly","usedPercent":25}],
           "source":{"confidence":"local","label":"claude-swap"},"updatedAt":"2027-01-15T08:00:00Z"},
          {"id":"codex","displayName":"Codex","windows":[],"creditsUsed":4,"creditsRemaining":6,
           "spend":{"used":2,"currencyCode":"GBP"},
           "source":{"confidence":"derived","label":"test"},"updatedAt":"2027-01-15T08:00:00Z"}
        ]}
        """#
        let snapshot = try JSONDecoder.agentMeter.decode(AgentMeterPhoneSnapshot.self, from: Data(json.utf8))
        let projected = snapshot.primaryProjection()
        XCTAssertEqual(projected.providers.count, 3)
        XCTAssertEqual(projected.claude?.accountID, "cswap:2")
        XCTAssertNil(projected.claude?.primaryWindow)
        XCTAssertEqual(projected.claude?.accountDisplayLabel, "Account 2 · Active")
        XCTAssertEqual(projected.codex?.creditsUsed, 4)
        XCTAssertEqual(projected.codex?.spend?.currencyCode, "GBP")
        let encoded = try JSONEncoder().encode(projected)
        XCTAssertEqual(try JSONDecoder().decode(AgentMeterPhoneSnapshot.self, from: encoded), projected)
    }
}

extension AgentMeterPhoneSnapshotTests {
    func testLiveDetailsDecodeMacSnapshotAndSurviveCacheProjection() throws {
        let json = #"""
        {"schemaVersion":3,"generatedAt":"2027-01-15T08:00:00Z","providers":[],
         "agents":{"claude":{"working":6,"open":10,"subagents":2},
                   "codex":{"working":9,"open":9,"subagents":0},"partial":true},
         "workSeats":[{"account":2,"name":"Work-1","role":"active","fiveHour":35,"weekly":62,
                       "fiveHourReset":"2027-01-15T13:00:00Z"},
                      {"account":3,"name":"Work-2","role":"next","weekly":19}],
         "nextSeat":3,
         "lastSwitch":{"at":1800000000.25,"from":"Personal","to":"Work-1","reason":"Work allowance available again"}}
        """#
        let snapshot = try JSONDecoder.agentMeter.decode(AgentMeterPhoneSnapshot.self, from: Data(json.utf8))
        let projection = snapshot.primaryProjection()
        XCTAssertEqual(projection, snapshot)
        XCTAssertEqual(projection.agents?.claude, .init(sessions: 4, subagents: 2))
        XCTAssertEqual(projection.agents?.total, 15)
        XCTAssertEqual(projection.workSeats?.map(\.role), [.active, .next])
        XCTAssertEqual(projection.nextSeat, 3)
        XCTAssertEqual(projection.lastSwitch?.at, 1_800_000_000.25)
        let encoded = try JSONEncoder().encode(projection)
        XCTAssertEqual(try JSONDecoder().decode(AgentMeterPhoneSnapshot.self, from: encoded), snapshot)
    }

    func testOlderSnapshotOmitsLiveDetails() throws {
        let json = #"{"generatedAt":"2027-01-15T08:00:00Z","providers":[]}"#
        let snapshot = try JSONDecoder.agentMeter.decode(AgentMeterPhoneSnapshot.self, from: Data(json.utf8))
        XCTAssertNil(snapshot.agents)
        XCTAssertNil(snapshot.workSeats)
        XCTAssertNil(snapshot.nextSeat)
        XCTAssertNil(snapshot.lastSwitch)
    }

    func testFutureLiveDetailsPreserveUsage() throws {
        let json = #"""
        {"generatedAt":"2027-01-15T08:00:00Z",
         "providers":[{"id":"claude","displayName":"Claude","updatedAt":"2027-01-15T08:00:00Z",
                       "status":"future","source":{"confidence":"future","label":"Claude"},
                       "windows":[{"id":"session","title":"Session","usedPercent":32}]}],
         "agentCount":"future","nextSeat":"future","lastSwitch":"future",
         "workSeats":[{"account":2,"name":"Work-1","role":"future","fiveHour":35}]}
        """#
        let snapshot = try JSONDecoder.agentMeter.decode(AgentMeterPhoneSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snapshot.providers.first?.windows.first?.usedPercent, 32)
        XCTAssertEqual(snapshot.providers.first?.status, .unknown)
        XCTAssertEqual(snapshot.providers.first?.source.confidence, .unknown)
        XCTAssertEqual(snapshot.workSeats?.first?.role, .unknown)
        XCTAssertEqual(snapshot.workSeats?.first?.fiveHour, 35)
        XCTAssertNil(snapshot.agents)
        XCTAssertNil(snapshot.nextSeat)
        XCTAssertNil(snapshot.lastSwitch)
    }

    @MainActor
    func testSnapshotModelReloadsCacheOnForegroundOnly() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let cached = AgentMeterPhoneSnapshot(
            snapshotSequence: 4, generatedAt: Date(timeIntervalSince1970: 1_800_000_000), providers: [])
        let model = AgentMeterSnapshotModel(fileURL: url, loadPairing: { nil })
        try AgentMeterPhoneSnapshotStore.save(cached, fileURL: url)
        model.refreshFromBridgeOrCache()
        XCTAssertEqual(model.snapshot.snapshotSequence, 0)
        model.setForeground(true)
        XCTAssertEqual(model.snapshot.snapshotSequence, 4)
        XCTAssertEqual(model.bridgeMessage, "Mac bridge not paired")

        model.setForeground(false)
        var updated = cached
        updated.snapshotSequence = 5
        try AgentMeterPhoneSnapshotStore.save(updated, fileURL: url)
        model.refreshFromBridgeOrCache()
        XCTAssertEqual(model.snapshot.snapshotSequence, 4)
        model.setForeground(true)
        XCTAssertEqual(model.snapshot.snapshotSequence, 5)
    }

    func testForegroundPollingBacksOffAndMarksOldReadsStale() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var status = AgentMeterBridgeStatus()
        XCTAssertEqual(status.pollDelay, .seconds(5))
        status.received(at: now)
        XCTAssertEqual(status.updateLabel(snapshotDate: .distantPast, now: now.addingTimeInterval(8)), "Updated 8s ago")
        XCTAssertFalse(status.isStale(at: now.addingTimeInterval(14)))
        XCTAssertTrue(status.isStale(at: now.addingTimeInterval(15)))
        for seconds in [10, 20, 40, 80, 80] {
            status.failed()
            XCTAssertEqual(status.pollDelay, .seconds(seconds))
        }
        status.received(at: now.addingTimeInterval(80))
        XCTAssertEqual(status.pollDelay, .seconds(5))
        XCTAssertFalse(status.isStale(at: now.addingTimeInterval(81)))
    }

    func testQuotaResetAndSeatLabelsUseMacClockWording() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2027, month: 1, day: 15, hour: 18))!
        let back = now.addingTimeInterval(3600)
        let spent = AgentMeterPhoneWorkSeat(
            account: 2, name: "Work-1", role: .spent, fiveHour: 100, weekly: 50,
            fiveHourReset: back, weeklyReset: nil, backAt: back)
        XCTAssertEqual(AgentMeterFormat.quotaResetText(back, from: now, calendar: calendar), "Resets 19:00")
        XCTAssertEqual(AgentMeterFormat.quotaResetText(now.addingTimeInterval(-3600), from: now, calendar: calendar),
                       "Reset 17:00")
        XCTAssertEqual(spent.roleLabel(now: now, calendar: calendar), "Spent · back 19:00")
    }
}

extension AgentMeterPhoneSnapshotTests {
    func testBridgeTriesRememberedTailscaleBeforeLANAndBonjour() async throws {
        let bonjour = NWEndpoint.service(name: "Test", type: "_agentmeter._tcp", domain: "local.", interface: nil)
        let lan = NWEndpoint.hostPort(host: "192.0.2.10", port: 54042)
        let tailscale = NWEndpoint.hostPort(host: "100.64.12.3", port: 54042)
        for working in [tailscale, lan] {
            var attempts: [NWEndpoint] = []
            let (endpoint, route) = try await AgentMeterBridgeClient.withReachableRoute(
                lan: lan, tailscale: tailscale, lastRoute: .tailscale,
                discover: {
                    XCTFail("A working direct route should skip discovery")
                    return bonjour
                },
                request: { endpoint, _ in
                    attempts.append(endpoint)
                    guard endpoint == working else { throw AgentMeterBridgeError.connectionFailed }
                    return endpoint
                })
            XCTAssertEqual(endpoint, working)
            XCTAssertEqual(route, working == tailscale ? .tailscale : .home)
            XCTAssertEqual(attempts, working == tailscale ? [tailscale] : [tailscale, lan])
        }
    }

    func testBridgeFallsBackFromLANToTailscaleBeforeBonjour() async throws {
        let bonjour = NWEndpoint.service(name: "Test", type: "_agentmeter._tcp", domain: "local.", interface: nil)
        let lan = NWEndpoint.hostPort(host: "192.0.2.10", port: 54042)
        let tailscale = NWEndpoint.hostPort(host: "100.64.12.3", port: 54042)
        let order = [lan, tailscale, bonjour]
        for working in order {
            var attempts: [NWEndpoint] = []
            let (endpoint, route) = try await AgentMeterBridgeClient.withReachableRoute(
                lan: lan, tailscale: tailscale, discover: { bonjour },
                request: { endpoint, _ in
                    attempts.append(endpoint)
                    guard endpoint == working else { throw AgentMeterBridgeError.connectionFailed }
                    return endpoint
                })
            XCTAssertEqual(endpoint, working)
            XCTAssertEqual(route, working == tailscale ? .tailscale : .home)
            XCTAssertEqual(attempts, Array(order.prefix(through: try XCTUnwrap(order.firstIndex(of: working)))))
        }
    }

    func testCellularBridgePrefersTailscaleEvenWhenHomeWasLast() async throws {
        let lan = NWEndpoint.hostPort(host: "192.0.2.10", port: 54042)
        let tailscale = NWEndpoint.hostPort(host: "100.64.12.3", port: 54042)
        let (endpoint, route) = try await AgentMeterBridgeClient.withReachableRoute(
            lan: lan, tailscale: tailscale, lastRoute: .home, prefersTailscale: true,
            discover: {
                XCTFail("Cellular reconnection must skip Bonjour")
                throw AgentMeterBridgeError.discoveryTimedOut
            },
            request: { endpoint, _ in
                XCTAssertEqual(endpoint, tailscale)
                return endpoint
            })
        XCTAssertEqual(endpoint, tailscale)
        XCTAssertEqual(route, .tailscale)
    }

    @MainActor
    func testUsablePathRetriesFailedSyncWithoutWaitingForBackoff() async throws {
        let pairing = try XCTUnwrap(AgentMeterBridgePairing(
            serviceName: "Test", token: String(repeating: "x", count: 32), tailscaleHost: "100.64.12.3",
            directPort: 54042))
        let first = XCTestExpectation(description: "Initial failed sync")
        let second = XCTestExpectation(description: "Retry after the path becomes usable")
        var attempts: [Bool] = []
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AgentMeterSnapshotModel(fileURL: fileURL, loadPairing: { pairing }, fetchSnapshot: { _, _, prefersTailscale in
            attempts.append(prefersTailscale)
            (attempts.count == 1 ? first : second).fulfill()
            throw AgentMeterBridgeError.connectionFailed
        })
        model.setForeground(true, makePathMonitor: { nil })
        defer { model.setForeground(false) }
        model.networkPathChanged(reachable: true, cellular: false)
        let firstResult = await XCTWaiter.fulfillment(of: [first], timeout: 2)
        XCTAssertEqual(firstResult, .completed)
        XCTAssertEqual(model.bridgeStatus.failures, 1)
        model.networkPathChanged(reachable: false, cellular: true)
        model.networkPathChanged(reachable: true, cellular: true)
        let secondResult = await XCTWaiter.fulfillment(of: [second], timeout: 2)
        XCTAssertEqual(secondResult, .completed)
        XCTAssertEqual(attempts, [false, true])
        XCTAssertEqual(model.bridgeStatus.failures, 2)
    }

    func testBridgeReportsUnreachableAndPreservesAuthorizationFailure() async {
        let lan = NWEndpoint.hostPort(host: "192.0.2.10", port: 54042)
        let tailscale = NWEndpoint.hostPort(host: "100.64.12.3", port: 54042)
        for failure in [AgentMeterBridgeError.connectionFailed, .unauthorized] {
            var attempts: [NWEndpoint] = []
            do {
                _ = try await AgentMeterBridgeClient.withReachableRoute(
                    lan: lan, tailscale: tailscale, discover: { throw AgentMeterBridgeError.discoveryTimedOut },
                    request: { endpoint, _ -> Data in
                        attempts.append(endpoint)
                        throw failure
                    })
                XCTFail("Expected the bridge request to fail")
            } catch {
                let authorizationFailed = failure == .unauthorized
                XCTAssertEqual(error as? AgentMeterBridgeError, authorizationFailed ? .unauthorized : .unreachable)
                XCTAssertEqual(attempts, [lan, tailscale])
            }
        }
    }

    func testBridgeRemembersLastSuccessfulRoute() throws {
        let suite = "AgentMeterBridgeRouteTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertNil(AgentMeterBridgePairingStore.lastRoute(defaults: defaults))
        AgentMeterBridgePairingStore.remember(.tailscale, defaults: defaults)
        XCTAssertEqual(AgentMeterBridgePairingStore.lastRoute(defaults: defaults), .tailscale)
        AgentMeterBridgePairingStore.remember(.home, defaults: defaults)
        XCTAssertEqual(AgentMeterBridgePairingStore.lastRoute(defaults: defaults), .home)
    }
}
