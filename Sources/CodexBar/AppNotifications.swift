import AppKit
import CodexBarCore
import Foundation
@preconcurrency import UserNotifications

@MainActor
final class AppNotifications {
    static let shared = AppNotifications()

    private let centerProvider: @Sendable () -> UNUserNotificationCenter
    private let logger = CodexBarLog.logger(LogCategories.notifications)
    private var authorizationTask: Task<Bool, Never>?

    init(centerProvider: @escaping @Sendable () -> UNUserNotificationCenter = { UNUserNotificationCenter.current() }) {
        self.centerProvider = centerProvider
    }

    func requestAuthorizationOnStartup() {
        guard !Self.isRunningUnderTests else { return }
        _ = self.ensureAuthorizationTask()
    }

    func installDelegate(_ delegate: any UNUserNotificationCenterDelegate) {
        guard !Self.isRunningUnderTests else { return }
        self.centerProvider().delegate = delegate
    }

    func removeDelivered(identifiers: [String]) {
        guard !Self.isRunningUnderTests, !identifiers.isEmpty else { return }
        self.centerProvider().removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func post(
        idPrefix: String,
        title: String,
        body: String,
        badge: NSNumber? = nil,
        soundEnabled: Bool = true,
        identifier: String? = nil,
        interruptionLevel: UNNotificationInterruptionLevel = .active,
        threadIdentifier: String = "",
        relevanceScore: Double = 0,
        userInfo: [String: String] = [:],
        attachmentProvider: UsageProvider? = nil,
        pushKind: String? = nil,
        pushBody: String? = nil,
        pushEventID: String? = nil,
        isCurrent: @escaping @MainActor () -> Bool = { true })
    {
        guard !Self.isRunningUnderTests else { return }
        #if canImport(CryptoKit)
        if let pushEventID {
            Task {
                await Self.sendPush(
                    kind: pushKind, title: title, body: body, pushBody: pushBody, sound: soundEnabled, eventID: pushEventID)
            }
        }
        #endif
        let center = self.centerProvider()
        let logger = self.logger

        Task { @MainActor in
            let granted = await self.ensureAuthorized()
            guard granted else {
                logger.debug("not authorized; skipping post", metadata: ["prefix": idPrefix])
                return
            }

            guard isCurrent() else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = soundEnabled ? .default : nil
            content.badge = badge
            content.interruptionLevel = interruptionLevel
            content.threadIdentifier = threadIdentifier
            content.relevanceScore = relevanceScore
            content.userInfo = userInfo
            let attachment = attachmentProvider.flatMap { Self.makeAttachment(for: $0) }
            if let attachment { content.attachments = [attachment.value] }
            defer {
                if let attachment { try? FileManager.default.removeItem(at: attachment.source) }
            }

            let request = UNNotificationRequest(
                identifier: identifier ?? "codexbar-\(idPrefix)-\(UUID().uuidString)",
                content: content,
                trigger: nil)

            logger.info("posting", metadata: ["prefix": idPrefix])
            do {
                do {
                    try await center.add(request)
                } catch where attachment != nil {
                    guard isCurrent() else { return }
                    content.attachments = []
                    try await center.add(UNNotificationRequest(identifier: request.identifier, content: content, trigger: nil))
                }
                if isCurrent() {
                    #if canImport(CryptoKit)
                    if pushEventID == nil {
                        Task {
                            await Self.sendPush(
                                kind: pushKind, title: title, body: body, pushBody: pushBody, sound: soundEnabled)
                        }
                    }
                    #endif
                } else if let identifier {
                    self.removeDelivered(identifiers: [identifier])
                }
            } catch {
                let errorText = String(describing: error)
                logger.error("failed to post", metadata: ["prefix": idPrefix, "error": errorText])
            }
        }
    }

    #if canImport(CryptoKit)
    static func sendPush(
        kind: String?, title: String, body: String, pushBody: String? = nil, sound: Bool,
        eventID: String? = nil, sender: AgentMeterPushSender = .shared, defaultsSuite: String? = nil) async
    {
        guard let kind else { return }
        await sender.send(kind: kind, title: title, body: pushBody ?? body, sound: sound, eventID: eventID, defaultsSuite: defaultsSuite)
    }
    #endif

    // MARK: - Private

    private static func makeAttachment(for provider: UsageProvider) -> (value: UNNotificationAttachment, source: URL)? {
        guard let image = ProviderBrandIcon.image(for: provider),
              let bitmap = NSBitmapImageRep(
                  bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128, bitsPerSample: 8,
                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                  bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        let rect = NSRect(x: 0, y: 0, width: 128, height: 128)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.clear(rect)
        // A white tile keeps dark logos (Codex is black) readable on dark and light banners.
        NSColor.white.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 28, yRadius: 28).fill()
        image.draw(in: rect.insetBy(dx: 22, dy: 22))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        do {
            try png.write(to: url, options: .atomic)
            return (try UNNotificationAttachment(identifier: provider.rawValue, url: url), url)
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    private func ensureAuthorizationTask() -> Task<Bool, Never> {
        if let authorizationTask { return authorizationTask }
        let task = Task { @MainActor in
            await self.requestAuthorization()
        }
        self.authorizationTask = task
        return task
    }

    private func ensureAuthorized() async -> Bool {
        await self.ensureAuthorizationTask().value
    }

    private func requestAuthorization() async -> Bool {
        if let existing = await self.notificationAuthorizationStatus() {
            if existing == .authorized || existing == .provisional {
                return true
            }
            if existing == .denied {
                return false
            }
        }

        let center = self.centerProvider()
        return await withCheckedContinuation { continuation in
            center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                continuation.resume(returning: granted)
            }
        }
    }

    private func notificationAuthorizationStatus() async -> UNAuthorizationStatus? {
        let center = self.centerProvider()
        return await withCheckedContinuation { continuation in
            center.getNotificationSettings { settings in
                continuation.resume(returning: settings.authorizationStatus)
            }
        }
    }

    private static var isRunningUnderTests: Bool {
        // Swift Testing doesn't always set XCTest env vars, and removing XCTest imports from
        // the test target can make NSClassFromString("XCTestCase") return nil. If we're not
        // running inside an app bundle, treat it as "tests/headless" to avoid crashes when
        // accessing UNUserNotificationCenter.
        if Bundle.main.bundleURL.pathExtension != "app" { return true }
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil { return true }
        if env["TESTING_LIBRARY_VERSION"] != nil { return true }
        if env["SWIFT_TESTING"] != nil { return true }
        return NSClassFromString("XCTestCase") != nil
    }
}

@MainActor
final class PoolNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    private let openProvider: (UsageProvider) -> Void

    init(openProvider: @escaping (UsageProvider) -> Void) {
        self.openProvider = openProvider
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions
    {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async
    {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let value = response.notification.request.content.userInfo["provider"] as? String,
              let provider = UsageProvider(rawValue: value) else { return }
        await self.open(provider)
    }

    private func open(_ provider: UsageProvider) {
        self.openProvider(provider)
    }
}
