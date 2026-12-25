import AppKit
import CodexBarCore
import Darwin
import KeyboardShortcuts
import Observation
import QuartzCore
import Security
import SwiftUI

@main
struct AgentMeterApp: App {
    /// The package's Info.plist sets this, and malloc reads it before main: freed scan memory goes back to macOS at
    /// once, where `malloc_zone_pressure_relief` returns nothing on macOS 27. From CodexBar #5795. The tools the app
    /// starts must not inherit it.
    static let allocatorEnvironmentKey = "MallocSpaceEfficient"

    static func removeAllocatorEnvironmentOverride() {
        unsetenv(self.allocatorEnvironmentKey)
    }

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var settings: SettingsStore
    @State private var store: UsageStore
    @State private var managedCodexAccountCoordinator: ManagedCodexAccountCoordinator
    @State private var codexAccountPromotionCoordinator: CodexAccountPromotionCoordinator
    private let preferencesSelection: PreferencesSelection
    private let account: AccountInfo

    init() {
        Self.removeAllocatorEnvironmentOverride()
        if let exitCode = AgentMeterLocalAutomationCommand.executeIfRequested() {
            Darwin.exit(exitCode)
        }

        let env = ProcessInfo.processInfo.environment
        let launchMode = AgentMeterLaunchMode(environment: env)
        let storedLevel = CodexBarLog.parseLevel(UserDefaults.standard.string(forKey: "debugLogLevel")) ?? .verbose
        let level = CodexBarLog.parseLevel(env["CODEXBAR_LOG_LEVEL"]) ?? storedLevel
        CodexBarLog.bootstrapIfNeeded(.init(
            destination: .oslog(subsystem: AgentMeterIdentity.logSubsystem),
            level: level,
            json: false))

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let gitCommit = AgentMeterProductIdentity.bundleMetadata(
            agentMeterKey: "AgentMeterGitCommit",
            upstreamKey: "CodexGitCommit") ?? "unknown"
        let buildTimestamp = AgentMeterProductIdentity.bundleMetadata(
            agentMeterKey: "AgentMeterBuildTimestamp",
            upstreamKey: "CodexBuildTimestamp") ?? "unknown"
        CodexBarLog.logger(LogCategories.app).info(
            "AgentMeter starting",
            metadata: [
                "version": version,
                "build": build,
                "git": gitCommit,
                "built": buildTimestamp,
            ])
        if launchMode.safeLaunchEnabled || launchMode.disablesProviderProbes || launchMode.disablesSecretMigration {
            CodexBarLog.logger(LogCategories.app).info(
                "AgentMeter launch mode active",
                metadata: [
                    "safeLaunch": launchMode.safeLaunchEnabled ? "1" : "0",
                    "providerProbesDisabled": launchMode.disablesProviderProbes ? "1" : "0",
                    "secretMigrationDisabled": launchMode.disablesSecretMigration ? "1" : "0",
                ])
        }

        KeychainAccessGate.isDisabled = UserDefaults.standard.bool(forKey: "debugDisableKeychainAccess")
        if launchMode.disablesKeychainAccess {
            KeychainAccessGate.forceDisabledForProcess(reason: "agentmeter-launch-mode")
        }
        KeychainPromptCoordinator.install()
        if MainThreadHangWatchdog.isEnabledForCurrentProcess {
            MainThreadHangWatchdog.shared.start()
        }

        let preferencesSelection = PreferencesSelection()
        let settings = SettingsStore(migrateSecretsOnLaunch: launchMode.migratesSecretsOnLaunch)
        settings.applyAgentMeterPersonalDefaultsIfNeeded()
        Self.applyLanguagePreference(from: settings)
        configureUsageFormatterLocalizationProvider()
        let managedCodexAccountCoordinator = ManagedCodexAccountCoordinator()
        managedCodexAccountCoordinator.onManagedAccountsDidChange = {
            _ = settings.refreshCodexAccountReconciliationAfterManagedAccountsDidChange()
        }
        _ = settings.persistResolvedCodexActiveSourceCorrectionIfNeeded()
        let fetcher = UsageFetcher()
        let browserDetection = BrowserDetection(cacheTTL: BrowserDetection.defaultCacheTTL)
        let account = launchMode.accountInfo(fetcher: fetcher)
        let store = UsageStore(
            fetcher: fetcher,
            browserDetection: browserDetection,
            settings: settings,
            startupBehavior: launchMode.startupBehavior,
            deferBackgroundWorkUntilStatusItem: true)
        let codexAccountPromotionCoordinator = CodexAccountPromotionCoordinator(
            settingsStore: settings,
            usageStore: store,
            managedAccountCoordinator: managedCodexAccountCoordinator)
        self.preferencesSelection = preferencesSelection
        _settings = State(wrappedValue: settings)
        _store = State(wrappedValue: store)
        _managedCodexAccountCoordinator = State(wrappedValue: managedCodexAccountCoordinator)
        _codexAccountPromotionCoordinator = State(wrappedValue: codexAccountPromotionCoordinator)
        self.account = account
        CodexBarLog.setLogLevel(settings.debugLogLevel)
        self.appDelegate.configure(.init(
            store: store,
            settings: settings,
            account: account,
            selection: preferencesSelection,
            managedCodexAccountCoordinator: managedCodexAccountCoordinator,
            codexAccountPromotionCoordinator: codexAccountPromotionCoordinator,
            launchMode: launchMode))
    }

    @SceneBuilder
    var body: some Scene {
        // Hidden 1×1 window to keep SwiftUI's lifecycle alive so `Settings` scene
        // shows the native toolbar tabs even though the UI is AppKit-based.
        WindowGroup("AgentMeterLifecycleKeepalive") {
            HiddenWindowView()
        }
        .defaultSize(width: 20, height: 20)
        .windowStyle(.hiddenTitleBar)

        Settings {
            PreferencesView(
                settings: self.settings,
                store: self.store,
                updater: self.appDelegate.updaterController,
                selection: self.preferencesSelection,
                managedCodexAccountCoordinator: self.managedCodexAccountCoordinator,
                codexAccountPromotionCoordinator: self.codexAccountPromotionCoordinator,
                runProviderLoginFlow: { provider in
                    await self.appDelegate.runProviderLoginFlow(provider)
                },
                phoneActionController: { self.appDelegate.phoneActionController() })
        }
        .defaultSize(width: PreferencesTab.general.preferredWidth, height: PreferencesTab.general.preferredHeight)
        .windowResizability(.contentSize)
    }

    private func openSettings(tab: PreferencesTab) {
        self.preferencesSelection.tab = tab
        NSApp.activate(ignoringOtherApps: true)
        _ = NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
    }

    private static func applyLanguagePreference(from settings: SettingsStore) {
        let language = settings.appLanguage
        if language.isEmpty {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([language], forKey: "AppleLanguages")
        }
    }
}

// MARK: - Updater abstraction

@MainActor
protocol UpdaterProviding: AnyObject {
    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    var isAvailable: Bool { get }
    var unavailableReason: String? { get }
    var updateStatus: UpdateStatus { get }
    func checkForUpdates(_ sender: Any?)
    func installUpdate()
}

/// No-op updater used for debug builds and non-bundled runs to suppress Sparkle dialogs.
final class DisabledUpdaterController: UpdaterProviding {
    var automaticallyChecksForUpdates: Bool = false
    var automaticallyDownloadsUpdates: Bool = false
    let isAvailable: Bool = false
    let unavailableReason: String?
    let updateStatus = UpdateStatus()

    init(unavailableReason: String? = nil) {
        self.unavailableReason = unavailableReason
    }

    func checkForUpdates(_ sender: Any?) {}
    func installUpdate() {}
}

@MainActor
@Observable
final class UpdateStatus {
    static let disabled = UpdateStatus()
    var isUpdateReady: Bool

    init(isUpdateReady: Bool = false) {
        self.isUpdateReady = isUpdateReady
    }
}

#if canImport(Sparkle) && ENABLE_SPARKLE
import Sparkle

@MainActor
final class SparkleUpdaterController: NSObject, UpdaterProviding, SPUUpdaterDelegate {
    private final class ImmediateInstallHandler: @unchecked Sendable {
        private let handler: () -> Void

        init(_ handler: @escaping () -> Void) {
            self.handler = handler
        }

        func install() {
            self.handler()
        }
    }

    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false,
        updaterDelegate: self,
        userDriverDelegate: nil)
    let updateStatus = UpdateStatus()
    let unavailableReason: String? = nil
    private var immediateInstallHandler: ImmediateInstallHandler?

    init(savedAutoUpdate: Bool) {
        super.init()
        let updater = self.controller.updater
        updater.automaticallyChecksForUpdates = savedAutoUpdate
        updater.automaticallyDownloadsUpdates = savedAutoUpdate
        self.controller.startUpdater()
    }

    var automaticallyChecksForUpdates: Bool {
        get { self.controller.updater.automaticallyChecksForUpdates }
        set { self.controller.updater.automaticallyChecksForUpdates = newValue }
    }

    var automaticallyDownloadsUpdates: Bool {
        get { self.controller.updater.automaticallyDownloadsUpdates }
        set { self.controller.updater.automaticallyDownloadsUpdates = newValue }
    }

    var isAvailable: Bool {
        true
    }

    func checkForUpdates(_ sender: Any?) {
        self.controller.checkForUpdates(sender)
    }

    func installUpdate() {
        guard let immediateInstallHandler else {
            self.controller.checkForUpdates(nil)
            return
        }

        immediateInstallHandler.install()
    }

    nonisolated func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        _ = updater
        _ = item
    }

    nonisolated func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        _ = updater
        _ = item
        _ = error
        Task { @MainActor in
            self.immediateInstallHandler = nil
            self.updateStatus.isUpdateReady = false
        }
    }

    nonisolated func userDidCancelDownload(_ updater: SPUUpdater) {
        _ = updater
        Task { @MainActor in
            self.immediateInstallHandler = nil
            self.updateStatus.isUpdateReady = false
        }
    }

    nonisolated func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void)
        -> Bool
    {
        _ = updater
        _ = item
        let installHandler = ImmediateInstallHandler(immediateInstallHandler)
        Task { @MainActor in
            self.immediateInstallHandler = installHandler
            self.updateStatus.isUpdateReady = true
        }
        return true
    }

    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        _ = updater
        _ = error
        Task { @MainActor in
            self.immediateInstallHandler = nil
            self.updateStatus.isUpdateReady = false
        }
    }

    nonisolated func updater(
        _ updater: SPUUpdater,
        userDidMake choice: SPUUserUpdateChoice,
        forUpdate updateItem: SUAppcastItem,
        state: SPUUserUpdateState)
    {
        let downloaded = state.stage == .downloaded
        Task { @MainActor in
            switch choice {
            case .install, .skip:
                self.immediateInstallHandler = nil
                self.updateStatus.isUpdateReady = false
            case .dismiss:
                self.updateStatus.isUpdateReady = downloaded
            @unknown default:
                self.immediateInstallHandler = nil
                self.updateStatus.isUpdateReady = false
            }
        }
    }

    nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        UpdateChannel.current.allowedSparkleChannels
    }
}

private func isDeveloperIDSigned(bundleURL: URL) -> Bool {
    var staticCode: SecStaticCode?
    guard SecStaticCodeCreateWithPath(bundleURL as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
          let code = staticCode else { return false }

    var infoCF: CFDictionary?
    guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
          let info = infoCF as? [String: Any],
          let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
          let leaf = certs.first else { return false }

    if let summary = SecCertificateCopySubjectSummary(leaf) as String? {
        return summary.hasPrefix("Developer ID Application:")
    }
    return false
}

@MainActor
private func makeUpdaterController() -> UpdaterProviding {
    let bundleURL = Bundle.main.bundleURL
    let isBundledApp = bundleURL.pathExtension == "app"
    guard isBundledApp else {
        return DisabledUpdaterController(unavailableReason: "Updates unavailable in this build.")
    }

    if InstallOrigin.isHomebrewCask(appBundleURL: bundleURL) {
        return DisabledUpdaterController(
            unavailableReason: "Updates managed by Homebrew. Run: brew upgrade --cask steipete/tap/codexbar")
    }

    guard isDeveloperIDSigned(bundleURL: bundleURL) else {
        return DisabledUpdaterController(unavailableReason: "Updates unavailable in this build.")
    }

    let defaults = UserDefaults.standard
    let autoUpdateKey = "autoUpdateEnabled"
    // Default to true for first launch; fall back to saved preference thereafter.
    let savedAutoUpdate = (defaults.object(forKey: autoUpdateKey) as? Bool) ?? true
    return SparkleUpdaterController(savedAutoUpdate: savedAutoUpdate)
}
#else
private func makeUpdaterController() -> UpdaterProviding {
    DisabledUpdaterController()
}
#endif

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    struct Dependencies {
        let store: UsageStore
        let settings: SettingsStore
        let account: AccountInfo
        let selection: PreferencesSelection
        let managedCodexAccountCoordinator: ManagedCodexAccountCoordinator
        let codexAccountPromotionCoordinator: CodexAccountPromotionCoordinator
        let launchMode: AgentMeterLaunchMode
    }

    let updaterController: UpdaterProviding = makeUpdaterController()
    private let confettiOverlayController = ScreenConfettiOverlayController()
    private let confettiLogger = CodexBarLog.logger(LogCategories.confetti)
    private lazy var poolNotificationDelegate = PoolNotificationDelegate { [weak self] provider in
        guard let self else { return }
        self.ensureStatusController()
        (self.statusController as? StatusItemController)?.openUsagePool(fromNotificationFor: provider)
    }
    private var statusController: StatusItemControlling?
    private var store: UsageStore?
    private var settings: SettingsStore?
    private var account: AccountInfo?
    private var preferencesSelection: PreferencesSelection?
    private var managedCodexAccountCoordinator: ManagedCodexAccountCoordinator?
    private var codexAccountPromotionCoordinator: CodexAccountPromotionCoordinator?
    private var launchMode: AgentMeterLaunchMode?
    private var liveSyncServer: AgentMeterLiveSyncServer?
    private var hasScheduledStatusControllerStartup = false
    private var statusControllerStartupWorkItem: DispatchWorkItem?
    private var hasInstalledWeeklyLimitResetObserver = false
    var statusControllerStartupDelayOverride: TimeInterval?
    var sessionActivityNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    private var sessionActivityObserverTokens: [NSObjectProtocol] = []
    static var sessionIsActiveProvider: @MainActor () -> Bool = {
        SessionActivityMonitor.currentSessionIsActive()
    }

    var terminateActiveProcessesForAppShutdown: () -> Void = {
        TTYCommandRunner.terminateActiveProcessesForAppShutdown()
    }

    func configure(_ dependencies: Dependencies) {
        self.store = dependencies.store
        self.settings = dependencies.settings
        self.account = dependencies.account
        self.preferencesSelection = dependencies.selection
        self.managedCodexAccountCoordinator = dependencies.managedCodexAccountCoordinator
        self.codexAccountPromotionCoordinator = dependencies.codexAccountPromotionCoordinator
        self.launchMode = dependencies.launchMode
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        AppNotifications.shared.installDelegate(self.poolNotificationDelegate)
        self.configureAppIconForMacOSVersion()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if self.launchMode?.requestsNotificationAuthorizationOnStartup ?? true {
            AppNotifications.shared.requestAuthorizationOnStartup()
        }
        self.installSessionActivityObservers()
        self.startSessionOwnedAppWork()
        KeyboardShortcuts.onKeyUp(for: .openMenu) { [weak self] in
            // KeyboardShortcuts dispatches both normal and menu-tracking hotkeys on the main event loop.
            MainActor.assumeIsolated {
                self?.statusController?.openMenuFromShortcut()
            }
        }
        if !self.hasInstalledWeeklyLimitResetObserver {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(self.handleWeeklyLimitResetNotification(_:)),
                name: .codexbarWeeklyLimitReset,
                object: nil)
            self.hasInstalledWeeklyLimitResetObserver = true
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(self.handleAgentMeterBridgeEnabledDidChange(_:)),
            name: .agentMeterBridgeEnabledDidChange,
            object: nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        self.removeSessionActivityObservers()
        self.liveSyncServer?.stop()
        self.statusController?.prepareForAppShutdown()
        self.confettiOverlayController.dismiss()
        self.dismissAppKitWindowsForShutdown()
        self.terminateActiveProcessesForAppShutdown()
    }

    func runProviderLoginFlow(_ provider: UsageProvider) async {
        self.ensureStatusController()
        guard let statusController else { return }
        await statusController.runLoginFlowFromSettings(provider: provider)
    }

    func phoneActionController() -> StatusItemController? {
        self.ensureStatusController()
        return self.statusController as? StatusItemController
    }

    @objc private func handleWeeklyLimitResetNotification(_ notification: Notification) {
        guard let event = notification.object as? WeeklyLimitResetEvent else { return }
        guard self.settings?.confettiOnWeeklyLimitResetsEnabled == true else { return }
        let origin = self.statusController?.celebrationOriginPoint(for: event.provider)
        self.confettiLogger.info(
            "Triggering confetti",
            metadata: [
                "provider": event.provider.rawValue,
                "accountIdentifier": event.accountIdentifier,
                "originKnown": origin == nil ? "0" : "1",
            ])
        self.confettiOverlayController.play(originInScreen: origin)
    }

    @objc private func handleAgentMeterBridgeEnabledDidChange(_ notification: Notification) {
        self.configureLiveSyncServer()
    }

    private func startSessionOwnedAppWork() {
        guard Self.sessionIsActiveProvider() else {
            self.stopSessionOwnedAppWork()
            return
        }
        self.scheduleStatusControllerStartup()
        self.configureLiveSyncServer()
    }

    private func stopSessionOwnedAppWork() {
        self.statusControllerStartupWorkItem?.cancel()
        self.statusControllerStartupWorkItem = nil
        self.liveSyncServer?.stop()
        self.liveSyncServer = nil
        self.statusController?.prepareForAppShutdown()
        self.statusController = nil
        self.hasScheduledStatusControllerStartup = false
    }

    private func installSessionActivityObservers() {
        guard self.sessionActivityObserverTokens.isEmpty else { return }
        let center = self.sessionActivityNotificationCenter
        self.sessionActivityObserverTokens = [
            center.addObserver(
                forName: NSWorkspace.sessionDidResignActiveNotification,
                object: nil,
                queue: .main)
            { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stopSessionOwnedAppWork()
                }
            },
            center.addObserver(
                forName: NSWorkspace.sessionDidBecomeActiveNotification,
                object: nil,
                queue: .main)
            { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.startSessionOwnedAppWork()
                }
            },
        ]
    }

    private func removeSessionActivityObservers() {
        let center = self.sessionActivityNotificationCenter
        for token in self.sessionActivityObserverTokens {
            center.removeObserver(token)
        }
        self.sessionActivityObserverTokens.removeAll()
    }

    private func configureLiveSyncServer() {
        guard Self.sessionIsActiveProvider() else {
            self.liveSyncServer?.stop()
            self.liveSyncServer = nil
            return
        }
        guard self.settings?.agentMeterBridgeEnabled == true else {
            self.liveSyncServer?.stop()
            self.liveSyncServer = nil
            return
        }
        if self.liveSyncServer == nil {
            let server = AgentMeterLiveSyncServer()
            self.liveSyncServer = server
            server.start()
        }
    }

    private func scheduleStatusControllerStartup() {
        guard !self.hasScheduledStatusControllerStartup else { return }
        self.hasScheduledStatusControllerStartup = true
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if Self.sessionIsActiveProvider(), self.hasScheduledStatusControllerStartup {
                    self.completeStatusControllerStartup()
                } else {
                    self.statusControllerStartupWorkItem = nil
                    self.hasScheduledStatusControllerStartup = false
                }
            }
        }
        self.statusControllerStartupWorkItem = workItem
        let delay = self.statusControllerStartupDelayOverride ?? 0
        if delay <= 0 {
            workItem.perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        }
    }

    private func completeStatusControllerStartup() {
        guard Self.sessionIsActiveProvider(), self.hasScheduledStatusControllerStartup else { return }
        self.statusControllerStartupWorkItem = nil
        self.ensureStatusController()
    }

    /// Use the classic (non-Liquid Glass) app icon on macOS versions before 26.
    private func configureAppIconForMacOSVersion() {
        if #unavailable(macOS 26) {
            self.applyClassicAppIcon()
        }
    }

    private func applyClassicAppIcon() {
        guard let classicIcon = Self.loadClassicIcon() else { return }
        NSApp.applicationIconImage = classicIcon
    }

    private static func loadClassicIcon() -> NSImage? {
        guard let url = self.classicIconURL(),
              let image = NSImage(contentsOf: url)
        else {
            return nil
        }
        return image
    }

    private static func classicIconURL() -> URL? {
        Bundle.main.url(forResource: "Icon-classic", withExtension: "icns")
    }

    private func dismissAppKitWindowsForShutdown() {
        guard let app = NSApp else { return }
        for window in app.windows {
            window.orderOut(nil)
        }
    }

    private func ensureStatusController() {
        if self.statusController != nil { return }

        if let store,
           let settings,
           let account,
           let selection = self.preferencesSelection,
           let managedCodexAccountCoordinator,
           let codexAccountPromotionCoordinator
        {
            self.statusController = StatusItemController.factory(
                store,
                settings,
                account,
                self.updaterController,
                selection,
                managedCodexAccountCoordinator,
                codexAccountPromotionCoordinator)
            // Let AppKit display the status item before starting transcript and provider work.
            DispatchQueue.main.async { store.startBackgroundWorkAfterStatusItemAppears() }
            return
        }

        // Defensive fallback: this should not be hit in normal app lifecycle.
        CodexBarLog.logger(LogCategories.app)
            .error("StatusItemController fallback path used; settings/store mismatch likely.")
        assertionFailure("StatusItemController fallback path used; check app lifecycle wiring.")
        let fallbackLaunchMode = self.launchMode ??
            AgentMeterLaunchMode(environment: ProcessInfo.processInfo.environment)
        let fallbackSettings = SettingsStore(
            migrateSecretsOnLaunch: fallbackLaunchMode.migratesSecretsOnLaunch)
        let fetcher = UsageFetcher()
        let browserDetection = BrowserDetection(cacheTTL: BrowserDetection.defaultCacheTTL)
        let fallbackAccount = fallbackLaunchMode.accountInfo(fetcher: fetcher)
        let fallbackStore = UsageStore(
            fetcher: fetcher,
            browserDetection: browserDetection,
            settings: fallbackSettings,
            startupBehavior: fallbackLaunchMode.startupBehavior,
            deferBackgroundWorkUntilStatusItem: true)
        let fallbackManagedCodexAccountCoordinator = ManagedCodexAccountCoordinator()
        let fallbackCodexAccountPromotionCoordinator = CodexAccountPromotionCoordinator(
            settingsStore: fallbackSettings,
            usageStore: fallbackStore,
            managedAccountCoordinator: fallbackManagedCodexAccountCoordinator)
        self.statusController = StatusItemController.factory(
            fallbackStore,
            fallbackSettings,
            fallbackAccount,
            self.updaterController,
            PreferencesSelection(),
            fallbackManagedCodexAccountCoordinator,
            fallbackCodexAccountPromotionCoordinator)
        DispatchQueue.main.async { fallbackStore.startBackgroundWorkAfterStatusItemAppears() }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}
