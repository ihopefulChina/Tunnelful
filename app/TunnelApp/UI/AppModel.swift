import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: Self { self }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var description: String {
        switch self {
        case .system: return "外观会随 macOS 的显示设置自动切换。"
        case .light: return "始终使用清晰明亮的浅色外观。"
        case .dark: return "始终使用柔和克制的深色外观。"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var applicationAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

struct PublishDraft: Equatable, Sendable {
    var tunnelName = ""
    var hostname = ""
    var service = ""
    var path = ""

    var isBlank: Bool {
        tunnelName.isEmpty && hostname.isEmpty && service.isEmpty && path.isEmpty
    }
}

private struct EnvironmentReportSignature: Equatable {
    var installation: CloudflaredInstallation?
    var configDocument: CloudflaredConfigDocument?
    var tunnelState: TunnelDiscoveryState
    var resolvedTunnelID: UUID?
    var launchAtLoginState: LaunchAtLoginState
    var startTunnelOnLaunch: Bool
    var loginState: CloudflaredLoginController.State
}

protocol ConfigurationValidating: Sendable {
    func validate(installation: CloudflaredInstallation, configURL: URL) async throws -> String
}

struct OfficialConfigurationValidator: ConfigurationValidating {
    func validate(installation: CloudflaredInstallation, configURL: URL) async throws -> String {
        try await CloudflaredClient(installation: installation).validate(configURL: configURL)
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var installation: CloudflaredInstallation?
    @Published private(set) var discoveredConfigURLs: [URL] = []
    @Published private(set) var configDocument: CloudflaredConfigDocument?
    @Published var configurationDraft: CloudflaredConfigDocument? {
        didSet {
            guard configurationDraft != oldValue else { return }
            lastValidationMessage = nil
            lastValidationSucceeded = false
        }
    }
    @Published private(set) var tunnels: [CloudflaredTunnel] = []
    @Published private(set) var tunnelDiscoveryState: TunnelDiscoveryState = .notChecked
    @Published private(set) var isRefreshing = false
    @Published private(set) var isRefreshingTunnels = false
    @Published private(set) var isApplyingConfiguration = false
    @Published private(set) var originCheck: OriginCheckSnapshot?
    @Published private(set) var lastValidationMessage: String?
    @Published private(set) var lastValidationSucceeded = false
    @Published var publishDraft = PublishDraft()
    @Published private(set) var lastBackupURL: URL?
    @Published private(set) var pendingDNSPlan: DNSRoutePlan?
    @Published var activationPrompt: ConfigurationActivationPrompt?
    @Published private(set) var isRoutingDNS = false
    @Published private(set) var lastDNSRouteMessage: String?
    @Published private(set) var launchAtLoginState: LaunchAtLoginState
    @Published private(set) var startupAutomationMessage: String?
    @Published var alertMessage: String?
    @Published var requestedSection: AppSection?
    @Published private(set) var alertPresenterID: UUID?
    @Published private(set) var activationPresenterID: UUID?
    @Published var appearance: AppAppearance {
        didSet {
            userDefaults.set(appearance.rawValue, forKey: Self.appearanceKey)
            applyAppearance()
        }
    }
    @Published var startTunnelOnLaunch: Bool {
        didSet { userDefaults.set(startTunnelOnLaunch, forKey: Self.startTunnelOnLaunchKey) }
    }
    @Published var transportProtocol: TunnelTransportProtocol {
        didSet { userDefaults.set(transportProtocol.rawValue, forKey: Self.transportProtocolKey) }
    }

    let processController: TunnelProcessController
    let loginController: CloudflaredLoginController

    private static let namedCredentialKey = "selectedNamedTunnelCredential"
    private static let selectedTunnelIDKey = "selectedConfigurationTunnelID"
    private static let selectedPathKey = "selectedConfigurationPath"
    private static let selectedIdentityKey = "selectedConfigurationIdentity"
    private var selectedAccountContext: TunnelAccountContext?
    private var synchronizedPublishDraft = PublishDraft()
    private static let appearanceKey = "appearance"
    private static let preferredExecutablePathKey = "preferredExecutablePath"
    private static let startTunnelOnLaunchKey = "startTunnelOnLaunch"
    private static let transportProtocolKey = "transportProtocol"

    private let detector: CloudflaredExecutableDetector
    private let locator: ConfigurationLocator
    private let store: CloudflaredConfigurationStore
    private let originChecker: OriginHealthChecker
    private let environmentInspector: EnvironmentInspector
    private let launchAtLoginManager: any LaunchAtLoginManaging
    private let configurationValidator: any ConfigurationValidating
    private let fileManager: FileManager
    private let userDefaults: UserDefaults
    private var preferredExecutableURL: URL?
    private var hasEvaluatedStartupAutomation = false
    private var tunnelRefreshGeneration = 0
    private var originCheckGeneration = 0
    private var bootstrapGeneration = 0
    private var pendingBootstrap = false
    private var cachedEnvironmentReport: (signature: EnvironmentReportSignature, report: EnvironmentReport)?
    private var isTerminating = false
    private var activeConfigurationPreviewURL: URL?
    private var activeConfigurationValidationTask: Task<String, Error>?
    private var activeDNSRouteTask: Task<String, Error>?
    private var queuedDNSPlans: [DNSRoutePlan] = []
    private var pendingConnectorFollowUp: ConfigurationActivationPlan.ConnectorFollowUp?
    private var activationPromptGeneration = 0

    init(
        processController: TunnelProcessController,
        detector: CloudflaredExecutableDetector = CloudflaredExecutableDetector(),
        locator: ConfigurationLocator = ConfigurationLocator(),
        store: CloudflaredConfigurationStore = CloudflaredConfigurationStore(),
        originChecker: OriginHealthChecker = OriginHealthChecker(),
        environmentInspector: EnvironmentInspector = EnvironmentInspector(),
        launchAtLoginManager: any LaunchAtLoginManaging = SystemLaunchAtLoginManager(),
        configurationValidator: any ConfigurationValidating = OfficialConfigurationValidator(),
        loginController: CloudflaredLoginController? = nil,
        fileManager: FileManager = .default,
        initialInstallation: CloudflaredInstallation? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        installation = initialInstallation
        self.processController = processController
        self.detector = detector
        self.locator = locator
        self.store = store
        self.originChecker = originChecker
        self.environmentInspector = environmentInspector
        self.launchAtLoginManager = launchAtLoginManager
        self.configurationValidator = configurationValidator
        self.fileManager = fileManager
        self.loginController = loginController ?? CloudflaredLoginController(inspector: environmentInspector)
        self.userDefaults = userDefaults
        launchAtLoginState = launchAtLoginManager.currentState()
        configurationDraft = nil
        startTunnelOnLaunch = userDefaults.bool(forKey: Self.startTunnelOnLaunchKey)
        transportProtocol = TunnelTransportProtocol(
            rawValue: userDefaults.string(forKey: Self.transportProtocolKey) ?? ""
        ) ?? .auto
        if let path = userDefaults.string(forKey: Self.preferredExecutablePathKey), !path.isEmpty {
            preferredExecutableURL = URL(fileURLWithPath: path).standardizedFileURL
        }
        appearance = AppAppearance(rawValue: userDefaults.string(forKey: Self.appearanceKey) ?? "") ?? .system
        applyAppearance()
    }

    var selectedConfigURL: URL? { configDocument?.sourceURL }

    var availableTunnels: [CloudflaredTunnel] {
        tunnels.filter(\.isAvailable)
    }

    var currentOriginService: String? {
        configDocument?.primaryIngressRule?.service
    }

    var originState: OriginReachabilityState {
        originCheck?.result.state ?? .notChecked
    }

    var hasUnsavedConfigurationDraft: Bool {
        guard let configurationDraft else { return false }
        return configurationDraft != configDocument
    }

    var terminationRisks: TerminationRisks {
        TerminationRisks(
            hasUnsavedDraft: hasUnsavedConfigurationDraft,
            isRoutingDNS: isRoutingDNS,
            isApplyingConfiguration: isApplyingConfiguration
        )
    }

    var preferredTunnelName: String? {
        Self.resolvePreferredTunnelName(
            configuredTunnel: configDocument?.tunnel,
            credentialsFile: configDocument?.credentialsFile,
            tunnels: tunnels
        )
    }

    func canStartTunnel(named tunnelName: String) -> Bool {
        tunnelIsEligibleToStart(named: tunnelName)
            && !isRoutingDNS
            && !isApplyingConfiguration
    }

    /// Whether the named tunnel can start after the current save/DNS work finishes.
    /// Unlike `canStartTunnel`, this ignores transient apply/route flags so planners
    /// called mid-save can still queue a start follow-up.
    func tunnelIsEligibleToStart(named tunnelName: String) -> Bool {
        let name = tunnelName.trimmingCharacters(in: .whitespacesAndNewlines)
        return installation != nil
            && selectedConfigURL != nil
            && !name.isEmpty
            && !name.hasPrefix("-")
            && !isKnownDeletedTunnel(name)
            && configurationSupportsTunnelSelection(name)
            && !isManagedConnectorActive
    }

    var isManagedConnectorActive: Bool {
        switch processController.processState {
        case .running, .starting:
            return true
        default:
            return false
        }
    }

    private func tunnelReference(for selection: String) -> String {
        // A UUID keeps DNS and run bound to the selected account entry even if an
        // explicitly configured credentials file contains a different TunnelID.
        availableTunnels.first(where: { $0.matchesSelection(selection) })?.id
            ?? selection.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func selectedTunnelID(_ selection: String) -> UUID? {
        if let match = availableTunnels.first(where: { $0.matchesSelection(selection) }) {
            return UUID(uuidString: match.id)
        }
        return UUID(uuidString: selection) ?? Self.tunnelIDFromCredentialsFile(configDocument?.credentialsFile).flatMap(UUID.init(uuidString:))
    }

    func canRestartTunnel(named selection: String) -> Bool {
        guard let running = processController.managedTunnelName,
              processController.managedAccountContext == selectedAccountContext,
              configurationSupportsTunnelSelection(selection) else { return false }
        if let runningID = processController.managedTunnelID, let selectedID = selectedTunnelID(selection) {
            return runningID == selectedID
        }
        return running.caseInsensitiveCompare(tunnelReference(for: selection)) == .orderedSame
    }

    func configurationSupportsTunnelSelection(_ selection: String) -> Bool {
        guard let configDocument else { return false }
        let cleanSelection = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSelection.isEmpty else { return false }

        let selectedTunnel = tunnels.first {
            $0.isAvailable && $0.matchesSelection(cleanSelection)
        }
        if let credential = Self.tunnelIDFromCredentialsFile(configDocument.credentialsFile),
           let credentialID = UUID(uuidString: credential) {
            let selectedID = selectedTunnel.flatMap { UUID(uuidString: $0.id) }
                ?? UUID(uuidString: cleanSelection)
            let configuredID = configDocument.tunnel.flatMap(UUID.init(uuidString:))
            if let selectedID, selectedID != credentialID { return false }
            if let configuredID, configuredID != credentialID { return false }
        }
        if let configuredTunnel = configDocument.tunnel?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !configuredTunnel.isEmpty {
            if configuredTunnel == cleanSelection ||
                configuredTunnel.caseInsensitiveCompare(cleanSelection) == .orderedSame {
                return true
            }
            if let selectedTunnel {
                return configuredTunnel.caseInsensitiveCompare(selectedTunnel.id) == .orderedSame ||
                    configuredTunnel.caseInsensitiveCompare(selectedTunnel.name) == .orderedSame
            }
            return false
        }

        guard let credentialName = configDocument.credentialsFile?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/")
            .last
            .map(String.init),
              credentialName.lowercased().hasSuffix(".json") else {
            return false
        }
        let credentialTunnelID = String(credentialName.dropLast(5))
        if let selectedTunnel {
            return credentialTunnelID.caseInsensitiveCompare(selectedTunnel.id) == .orderedSame
        }
        return credentialTunnelID.caseInsensitiveCompare(cleanSelection) == .orderedSame
    }

    static func resolvePreferredTunnelName(
        configuredTunnel: String?,
        credentialsFile: String? = nil,
        tunnels: [CloudflaredTunnel]
    ) -> String? {
        let availableTunnels = tunnels.filter(\.isAvailable)
        if let configured = configuredTunnel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty {
            if let match = availableTunnels.first(where: { $0.matchesSelection(configured) }) { return match.name }
            if tunnels.contains(where: { $0.matchesSelection(configured) }) { return nil }
            return configured
        }
        if let credentialTunnelID = tunnelIDFromCredentialsFile(credentialsFile) {
            if let matchingTunnel = availableTunnels.first(where: {
                $0.id.caseInsensitiveCompare(credentialTunnelID) == .orderedSame
            }) {
                return matchingTunnel.name
            }
            return credentialTunnelID
        }
        return nil
    }

    static func tunnelIDFromCredentialsFile(_ rawValue: String?) -> String? {
        guard let credentialName = rawValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/")
            .last
            .map(String.init),
              credentialName.lowercased().hasSuffix(".json") else {
            return nil
        }
        return String(credentialName.dropLast(5))
    }

    var runtimeStatus: RuntimeStatus {
        RuntimeStatus(
            process: processController.processState,
            edge: processController.edgeState,
            origin: originState(for: currentOriginService)
        )
    }

    var environmentReport: EnvironmentReport {
        let resolvedID = preferredTunnelName.flatMap { configurationSupportsTunnelSelection($0) ? selectedTunnelID($0) : nil }
        let signature = EnvironmentReportSignature(
            installation: installation,
            configDocument: configDocument,
            tunnelState: tunnelDiscoveryState,
            resolvedTunnelID: resolvedID,
            launchAtLoginState: launchAtLoginState,
            startTunnelOnLaunch: startTunnelOnLaunch,
            loginState: loginController.state
        )
        if let cachedEnvironmentReport, cachedEnvironmentReport.signature == signature {
            return cachedEnvironmentReport.report
        }
        let report = environmentInspector.inspect(
            installation: installation,
            configDocument: configDocument,
            tunnelState: tunnelDiscoveryState,
            resolvedTunnelID: resolvedID,
            launchAtLoginState: launchAtLoginState,
            startTunnelOnLaunch: startTunnelOnLaunch,
            processEnvironment: ProcessInfo.processInfo.environment
        )
        cachedEnvironmentReport = (signature, report)
        return report
    }

    func bootstrap(reportErrors: Bool = false) async {
        if isRefreshing {
            pendingBootstrap = true
            return
        }
        repeat {
            pendingBootstrap = false
            bootstrapGeneration &+= 1
            let generation = bootstrapGeneration
            isRefreshing = true
            defer { isRefreshing = false }
            await performBootstrap(reportErrors: reportErrors)
            if generation != bootstrapGeneration {
                continue
            }
        } while pendingBootstrap
    }

    private func performBootstrap(reportErrors: Bool) async {
        refreshLaunchAtLoginState()

        do {
            installation = try await detector.detect(preferredURL: preferredExecutableURL)
        } catch is CancellationError {
            return
        } catch let error as CloudflaredError where error == .commandCancelled {
            return
        } catch {
            installation = nil
            tunnels = []
            tunnelDiscoveryState = .failed(error.localizedDescription)
            if reportErrors {
                alertMessage = error.localizedDescription
            }
        }

        discoveredConfigURLs = locator.discover()
        cachedEnvironmentReport = nil
        if configDocument == nil {
            if let path = userDefaults.string(forKey: Self.selectedPathKey) {
                importConfiguration(at: URL(fileURLWithPath: path),
                                    expectedIdentity: userDefaults.string(forKey: Self.selectedIdentityKey))
            } else if let first = discoveredConfigURLs.first {
                importConfiguration(at: first)
            }
        }

        if installation != nil {
            await refreshTunnels(reportErrors: reportErrors)
        }
        guard !Task.isCancelled else { return }
        evaluateStartupAutomationIfNeeded()
    }

    func refreshTunnels(reportErrors: Bool = true) async {
        tunnelRefreshGeneration &+= 1
        let generation = tunnelRefreshGeneration
        let previousDiscoveryState = tunnelDiscoveryState
        isRefreshingTunnels = true
        defer {
            if generation == tunnelRefreshGeneration {
                isRefreshingTunnels = false
            }
        }
        guard let installation else {
            guard generation == tunnelRefreshGeneration else { return }
            tunnels = []
            tunnelDiscoveryState = .failed(CloudflaredError.executableNotFound.localizedDescription)
            if reportErrors {
                alertMessage = CloudflaredError.executableNotFound.localizedDescription
            }
            return
        }
        tunnelDiscoveryState = .loading
        do {
            let document = configDocument
            let account = document?.accountContext
            if let document { try store.verifySourceUnchanged(for: document) }
            let refreshedTunnels = try await CloudflaredClient(installation: installation).listTunnels(accountArguments: document?.accountArguments ?? [])
            guard generation == tunnelRefreshGeneration else { return }
            if let document, let account {
                try store.verifySourceUnchanged(for: document)
                guard document.accountContext == account, selectedAccountContext?.usesSameTunnelCredentials(as: account) == true else {
                    invalidatePendingDNSRoute()
                    throw ConfigurationStoreError.tunnelSelectionChanged
                }
                if account != selectedAccountContext {
                    invalidatePendingDNSRoute()
                    selectedAccountContext = account
                }
            }
            tunnels = refreshedTunnels
            if let plan = pendingDNSPlan, !dnsPlanMatchesCurrentTunnel(plan) {
                invalidatePendingDNSRoute()
                alertMessage = "账户中的 Tunnel 已变化，请确认选择后重新保存 DNS 计划。"
            }
            if userDefaults.string(forKey: Self.selectedTunnelIDKey) == nil,
               let name = preferredTunnelName, configurationSupportsTunnelSelection(name),
               let id = selectedTunnelID(name) {
                userDefaults.set(id.uuidString, forKey: Self.selectedTunnelIDKey)
            }
            tunnelDiscoveryState = .loaded(count: refreshedTunnels.count)
        } catch is CancellationError {
            if generation == tunnelRefreshGeneration {
                tunnelDiscoveryState = previousDiscoveryState
            }
            return
        } catch let error as CloudflaredError where error == .commandCancelled {
            if generation == tunnelRefreshGeneration {
                tunnelDiscoveryState = previousDiscoveryState
            }
            return
        } catch {
            guard generation == tunnelRefreshGeneration else { return }
            tunnels = []
            let message = SensitiveLogRedactor.shared.redact(error.localizedDescription)
            tunnelDiscoveryState = .failed(message)
            if reportErrors {
                alertMessage = message
            }
        }
    }

    private func configurationIdentity(_ document: CloudflaredConfigDocument) -> String {
        [document.tunnel?.lowercased() ?? "",
         document.resolvePath(document.credentialsFile)?.path ?? "",
         document.resolvePath(document.originCertificate)?.path ?? ""].joined(separator: "\n")
    }

    private func rememberConfiguration(_ document: CloudflaredConfigDocument) {
        selectedAccountContext = document.accountContext
        // A named invocation can use the TunnelID inside an explicitly selected JSON file.
        let usesNamedCredential = document.tunnel.flatMap(UUID.init(uuidString:)) == nil
        userDefaults.set(usesNamedCredential ? selectedAccountContext?.credentialFingerprint : nil, forKey: Self.namedCredentialKey)
        if let tunnel = document.tunnel, let id = UUID(uuidString: tunnel) {
            userDefaults.set(id.uuidString, forKey: Self.selectedTunnelIDKey)
        }
        userDefaults.set(document.sourceURL?.path, forKey: Self.selectedPathKey)
        userDefaults.set(configurationIdentity(document), forKey: Self.selectedIdentityKey)
    }

    func importConfiguration(at url: URL, expectedIdentity: String? = nil) {
        guard !isApplyingConfiguration else {
            alertMessage = "正在校验并保存配置，请完成后再更换配置文件。"
            return
        }
        guard !isRoutingDNS else {
            alertMessage = "正在配置 DNS 路由，请完成后再更换配置文件。"
            return
        }
        guard !hasUnsavedConfigurationDraft else {
            alertMessage = "Ingress 配置还有未保存的更改。请先保存或放弃更改，再导入其他文件。"
            return
        }
        do {
            let loaded = try store.load(from: url)
            let previousCredential = userDefaults.string(forKey: Self.namedCredentialKey)
            if let expectedIdentity, configurationIdentity(loaded) != expectedIdentity ||
                (previousCredential != nil && loaded.accountContext.credentialFingerprint != previousCredential) {
                alertMessage = "上次选中的配置已指向其他 Tunnel。请重新导入并确认后启动。"
                return
            }
            tunnelRefreshGeneration &+= 1
            isRefreshingTunnels = false
            tunnelDiscoveryState = .notChecked
            tunnels = []
            configDocument = loaded
            if expectedIdentity == nil { userDefaults.removeObject(forKey: Self.selectedTunnelIDKey) }
            rememberConfiguration(loaded)
            lastBackupURL = nil
            configurationDraft = configDocument
            if !discoveredConfigURLs.contains(url) {
                discoveredConfigURLs.append(url)
            }
            lastValidationMessage = nil
            lastValidationSucceeded = false
            resetPublishDraftFromConfiguration()
            invalidatePendingDNSRoute()
            originCheckGeneration &+= 1
            originCheck = nil
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func chooseConfiguration() {
        guard !isApplyingConfiguration else {
            alertMessage = "正在校验并保存配置，请完成后再更换配置文件。"
            return
        }
        guard !isRoutingDNS else {
            alertMessage = "正在配置 DNS 路由，请完成后再更换配置文件。"
            return
        }
        guard !hasUnsavedConfigurationDraft else {
            alertMessage = "Ingress 配置还有未保存的更改。请先保存或放弃更改，再导入其他文件。"
            return
        }
        let panel = NSOpenPanel()
        panel.title = "导入 cloudflared 配置"
        panel.message = "请选择 config.yml 或 config.yaml；导入过程不会修改文件。"
        panel.allowedContentTypes = [.yaml, .plainText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importConfiguration(at: url)
        if selectedConfigURL == url.standardizedFileURL, installation != nil {
            Task { await refreshTunnels(reportErrors: false) }
        }
    }

    func chooseCloudflaredExecutable() {
        let panel = NSOpenPanel()
        panel.title = "选择 cloudflared"
        panel.message = "请选择可信来源的 cloudflared 可执行文件。Tunnelful 会先运行 --version 验证它。"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        Task {
            do {
                let selected = try await detector.detect(preferredURL: url, allowFallback: false)
                preferredExecutableURL = selected.executableURL
                userDefaults.set(selected.executableURL.path, forKey: Self.preferredExecutablePathKey)
                await bootstrap(reportErrors: true)
            } catch {
                alertMessage = "所选文件不是可用的 cloudflared：\(error.localizedDescription)"
            }
        }
    }

    func startOfficialLogin() {
        guard !isTerminating else { return }
        guard let installation else {
            alertMessage = CloudflaredError.executableNotFound.localizedDescription
            return
        }
        let controller = loginController
        Task { @MainActor [weak self] in
            guard self?.isTerminating == false else { return }
            await controller.start(executableURL: installation.executableURL) { [weak self] in
                guard let self else { return }
                Task { await self.bootstrap(reportErrors: true) }
            }
        }
    }

    func verifyCloudflareAccount() async {
        await refreshTunnels(reportErrors: true)
    }

    func setLaunchAtLoginEnabled(_ enabled: Bool) {
        do {
            try launchAtLoginManager.setEnabled(enabled)
            launchAtLoginState = launchAtLoginManager.currentState()
            if launchAtLoginState == .requiresApproval {
                alertMessage = "macOS 需要你在“系统设置 → 通用 → 登录项”中允许 Tunnelful。"
            }
        } catch let error as LaunchAtLoginError {
            launchAtLoginState = launchAtLoginManager.currentState()
            alertMessage = error.localizedDescription
        } catch {
            launchAtLoginState = launchAtLoginManager.currentState()
            alertMessage = "无法更新开机启动设置：\(error.localizedDescription)"
        }
    }

    func refreshLaunchAtLoginState() {
        launchAtLoginState = launchAtLoginManager.currentState()
    }

    func openLoginItemsSettings() {
        SystemLaunchAtLoginManager.openSystemSettings()
    }

    func checkOrigin(_ service: String) async {
        originCheckGeneration &+= 1
        let generation = originCheckGeneration
        let normalized = Self.normalizedOriginTarget(service)
        let kind = OriginServiceKind.classify(normalized)
        guard case let .http(url) = kind else {
            originCheck = OriginCheckSnapshot(
                target: normalized,
                result: OriginHealthResult(
                    state: kind.isPublishable
                        ? .notChecked
                        : .unreachable("请输入有效的 HTTP 或 HTTPS 源站 URL。"),
                    latency: 0
                )
            )
            return
        }
        originCheck = OriginCheckSnapshot(
            target: normalized,
            result: OriginHealthResult(state: .checking, latency: 0)
        )
        let result = await originChecker.check(url)
        guard generation == originCheckGeneration else { return }
        originCheck = OriginCheckSnapshot(target: normalized, result: result)
    }

    func originState(for service: String?) -> OriginReachabilityState {
        guard let service,
              let originCheck,
              originCheck.target == Self.normalizedOriginTarget(service) else {
            return .notChecked
        }
        return originCheck.result.state
    }

    func originLatency(for service: String?) -> TimeInterval? {
        guard let service,
              let originCheck,
              originCheck.target == Self.normalizedOriginTarget(service),
              originCheck.result.state != .checking else {
            return nil
        }
        return originCheck.result.latency
    }

    func invalidatePublishPlan(resetOrigin: Bool = true) {
        pendingDNSPlan = nil
        lastValidationMessage = nil
        lastDNSRouteMessage = nil
        clearActivationFollowUp()
        if resetOrigin {
            originCheckGeneration &+= 1
            originCheck = nil
        }
    }

    func invalidatePublishPlanIfDraftChanged(
        tunnelName: String,
        hostname: String,
        service: String,
        path: String?,
        resetOrigin: Bool = true
    ) {
        guard !publishDraftMatchesPendingPlanAndSavedConfiguration(
            tunnelName: tunnelName,
            hostname: hostname,
            service: service,
            path: path
        ) else { return }
        invalidatePublishPlan(resetOrigin: resetOrigin)
    }

    func publishDraftMatchesPendingPlanAndSavedConfiguration(
        tunnelName: String,
        hostname: String,
        service: String,
        path: String?
    ) -> Bool {
        guard let pendingDNSPlan, let configDocument, configurationSupportsTunnelSelection(tunnelName) else { return false }
        let cleanTunnel = tunnelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedTunnel = preferredTunnelName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanHostname = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanService = service.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPath = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let planMatchesDraft =
            pendingDNSPlan.tunnelName.caseInsensitiveCompare(tunnelReference(for: cleanTunnel)) == .orderedSame &&
            pendingDNSPlan.hostname.caseInsensitiveCompare(cleanHostname) == .orderedSame
        let tunnelMatchesSavedConfiguration =
            tunnelReference(for: cleanTunnel).caseInsensitiveCompare(tunnelReference(for: savedTunnel)) == .orderedSame
        let routeMatchesSavedConfiguration = configDocument.ingress.contains { rule in
            guard !rule.isCatchAll else { return false }
            let savedHostname = rule.hostname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let savedService = rule.service.trimmingCharacters(in: .whitespacesAndNewlines)
            let savedPath = rule.path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return cleanHostname.caseInsensitiveCompare(savedHostname) == .orderedSame &&
                cleanService == savedService &&
                cleanPath == savedPath
        }
        return planMatchesDraft && tunnelMatchesSavedConfiguration && routeMatchesSavedConfiguration
    }

    private func invalidatePendingDNSRoute() {
        pendingDNSPlan = nil
        lastDNSRouteMessage = nil
        clearActivationFollowUp()
    }

    func claimAlertPresenter(_ id: UUID) -> Bool {
        if alertPresenterID == nil || alertPresenterID == id {
            alertPresenterID = id
            return true
        }
        return false
    }

    func releaseAlertPresenter(_ id: UUID) {
        if alertPresenterID == id {
            alertPresenterID = nil
        }
    }

    func claimActivationPresenter(_ id: UUID) -> Bool {
        if activationPresenterID == nil || activationPresenterID == id {
            activationPresenterID = id
            return true
        }
        return false
    }

    func releaseActivationPresenter(_ id: UUID) {
        if activationPresenterID == id {
            activationPresenterID = nil
        }
    }

    func ensurePublishDraft() {
        guard publishDraft.isBlank else { return }
        resetPublishDraftFromConfiguration()
    }

    func resetPublishDraftFromConfiguration() {
        let rule = configDocument?.primaryIngressRule
        synchronizedPublishDraft = PublishDraft(
            tunnelName: preferredTunnelName ?? "",
            hostname: rule?.hostname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            service: rule?.service.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            path: rule?.path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        )
        publishDraft = synchronizedPublishDraft
    }

    private func clearActivationFollowUp() {
        queuedDNSPlans = []
        pendingConnectorFollowUp = nil
        activationPromptGeneration &+= 1
        activationPrompt = nil
    }

    private func beginActivationFollowUp(_ plan: ConfigurationActivationPlan) {
        queuedDNSPlans = plan.dnsPlans
        pendingConnectorFollowUp = plan.connectorAction
        pendingDNSPlan = queuedDNSPlans.first
        presentNextActivationPrompt(deferred: false)
    }

    private func presentNextActivationPrompt(deferred: Bool) {
        let next: ConfigurationActivationPrompt?
        if let plan = queuedDNSPlans.first {
            pendingDNSPlan = plan
            next = .confirmDNS(plan)
        } else if let action = pendingConnectorFollowUp {
            switch action {
            case let .restart(name):
                next = .confirmRestart(tunnelName: name, revision: UUID())
            case let .start(name):
                next = .confirmStart(tunnelName: name, revision: UUID())
            }
        } else {
            pendingDNSPlan = nil
            next = nil
        }

        activationPromptGeneration &+= 1
        let generation = activationPromptGeneration
        if deferred {
            activationPrompt = nil
            Task { @MainActor in
                guard generation == self.activationPromptGeneration else { return }
                self.activationPrompt = next
            }
            return
        }
        activationPrompt = next
    }

    func publishDNSPreview(tunnelName: String, hostname: String) -> DNSRoutePlan {
        DNSRoutePlan(tunnelName: tunnelReference(for: tunnelName), hostname: hostname, accountArguments: configDocument?.accountArguments ?? [])
    }

    func presentPendingDNSConfirmation() {
        guard !isRoutingDNS, !isApplyingConfiguration else { return }
        guard let plan = pendingDNSPlan ?? queuedDNSPlans.first else { return }
        if queuedDNSPlans.isEmpty {
            queuedDNSPlans = [plan]
        }
        pendingDNSPlan = plan
        activationPromptGeneration &+= 1
        activationPrompt = .confirmDNS(plan)
    }

    func confirmActivationPrompt(_ prompt: ConfigurationActivationPrompt) {
        guard prompt == activationPrompt, !isApplyingConfiguration, !isRoutingDNS else { return }
        activationPrompt = nil
        switch prompt {
        case let .confirmDNS(plan):
            Task { await routeDNS(plan) }
        case let .confirmRestart(name, _):
            pendingConnectorFollowUp = nil
            if canRestartTunnel(named: name) { restartTunnel(named: name) }
        case let .confirmStart(name, _):
            pendingConnectorFollowUp = nil
            startTunnel(named: name)
        }
    }

    func dismissActivationPrompt(_ prompt: ConfigurationActivationPrompt) {
        guard prompt == activationPrompt else { return }
        activationPrompt = nil
        switch prompt {
        case .confirmDNS:
            presentConnectorFollowUpIfNeeded(deferred: true)
        case .confirmRestart, .confirmStart:
            pendingConnectorFollowUp = nil
        }
    }

    private func presentConnectorFollowUpIfNeeded(deferred: Bool) {
        guard let action = pendingConnectorFollowUp else { return }
        let next: ConfigurationActivationPrompt
        switch action {
        case let .restart(name):
            next = .confirmRestart(tunnelName: name, revision: UUID())
        case let .start(name):
            next = .confirmStart(tunnelName: name, revision: UUID())
        }
        activationPromptGeneration &+= 1
        let generation = activationPromptGeneration
        if deferred {
            Task { @MainActor in
                guard generation == self.activationPromptGeneration else { return }
                self.activationPrompt = next
            }
            return
        }
        activationPrompt = next
    }

    private static func normalizedOriginTarget(_ service: String) -> String {
        service.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func discardConfigurationDraft() {
        configurationDraft = configDocument
    }

    @discardableResult
    func beginTermination() -> Bool {
        let hadActiveOperation = activeConfigurationValidationTask != nil || activeDNSRouteTask != nil
        isTerminating = true
        activeConfigurationValidationTask?.cancel()
        activeDNSRouteTask?.cancel()
        if let previewURL = activeConfigurationPreviewURL {
            removeConfigurationPreview(at: previewURL)
        }
        return hadActiveOperation
    }

    func waitForConfigurationShutdown(completion: @escaping () -> Void) {
        let validationTask = activeConfigurationValidationTask
        let dnsRouteTask = activeDNSRouteTask
        guard validationTask != nil || dnsRouteTask != nil else {
            completion()
            return
        }
        Task {
            if let validationTask {
                _ = try? await validationTask.value
            }
            if let dnsRouteTask {
                _ = try? await dnsRouteTask.value
            }
            if let previewURL = activeConfigurationPreviewURL {
                removeConfigurationPreview(at: previewURL)
            }
            completion()
        }
    }

    func applyLocalPublish(
        tunnelName: String,
        hostname: String,
        service: String,
        path: String? = nil
    ) async {
        guard !isTerminating else { return }
        guard !isApplyingConfiguration else { return }
        guard !isRoutingDNS else { return }
        guard !hasUnsavedConfigurationDraft else {
            alertMessage = "Ingress 配置还有未保存的更改。请先处理这些更改，再发布服务。"
            return
        }
        guard let installation, var document = configDocument, let destinationURL = document.sourceURL else {
            alertMessage = "请先导入配置并检测 cloudflared，再发布服务。"
            return
        }
        let previousDocument = document

        let cleanTunnelName = tunnelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHostname = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanService = service.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPath = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPath = normalizedPath?.isEmpty == false ? normalizedPath : nil
        guard !cleanTunnelName.isEmpty, !cleanTunnelName.hasPrefix("-") else {
            alertMessage = "Tunnel 名称不能为空，也不能以连字符开头。"
            return
        }
        guard !cleanHostname.isEmpty,
              cleanHostname.contains("."),
              !cleanHostname.hasPrefix("-"),
              !cleanHostname.contains("://"),
              !cleanHostname.contains(where: \.isWhitespace) else {
            alertMessage = "请输入不含协议或空格的完整域名。"
            return
        }
        guard OriginServiceKind.classify(cleanService).isPublishable else {
            alertMessage = "请输入 HTTP/HTTPS URL、unix: 路径或 http_status 源站。"
            return
        }
        if isKnownDeletedTunnel(cleanTunnelName) {
            alertMessage = "所选 Tunnel 已删除，无法发布或启动。请改选一个可用 Tunnel。"
            return
        }
        guard configurationSupportsTunnelSelection(cleanTunnelName) else {
            alertMessage = "所选 Tunnel 与当前配置的 tunnel / credentials-file 不匹配。请导入这个 Tunnel 的本地配置，避免把专属凭据配给其他 Tunnel。"
            return
        }

        isApplyingConfiguration = true
        defer { isApplyingConfiguration = false }

        let accountContext = document.accountContext
        guard accountContext == selectedAccountContext else {
            alertMessage = ConfigurationStoreError.tunnelSelectionChanged.localizedDescription
            return
        }
        let expectedID = selectedTunnelID(cleanTunnelName)
        document.tunnel = tunnelReference(for: cleanTunnelName)
        document.upsert(hostname: cleanHostname, path: cleanPath, service: cleanService)
        let localErrors = document.validationIssues().filter { $0.severity == .error }
        guard localErrors.isEmpty else {
            alertMessage = localErrors.map(\.message).joined(separator: " ")
            return
        }

        let previewURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).preview")
        defer { removeConfigurationPreview(at: previewURL) }

        do {
            try writeConfigurationPreview(document, to: previewURL)

            let validation = try await validateConfiguration(
                installation: installation,
                previewURL: previewURL
            )
            guard canContinueConfigurationOperation(for: previewURL) else { return }
            guard configurationSupportsTunnelSelection(cleanTunnelName), !isKnownDeletedTunnel(cleanTunnelName),
                  document.tunnel == tunnelReference(for: cleanTunnelName),
                  expectedID == selectedTunnelID(cleanTunnelName), accountContext == document.accountContext else {
                alertMessage = "校验期间 Tunnel 或账户凭据发生变化，请确认选择后重新保存。"
                return
            }
            let saveResult = try store.save(document, to: destinationURL)
            document.sourceURL = destinationURL
            document.markPersistedOnDisk()
            configDocument = document
            rememberConfiguration(document)
            synchronizedPublishDraft = PublishDraft(tunnelName: cleanTunnelName, hostname: cleanHostname, service: cleanService, path: cleanPath ?? "")
            publishDraft = synchronizedPublishDraft
            configurationDraft = document
            lastBackupURL = saveResult.backupURL
            lastValidationMessage = validation.isEmpty ? "官方校验通过。" : validation
            lastValidationSucceeded = true
            beginActivationFollowUp(
                ConfigurationActivationPlanner.plan(
                    previous: previousDocument,
                    current: document,
                    dnsHostnames: [cleanHostname],
                    tunnelName: document.tunnel,
                    connectorIsActive: canRestartTunnel(named: cleanTunnelName),
                    canStartConnector: tunnelIsEligibleToStart(named: cleanTunnelName),
                    expectedTunnelID: expectedID
                )
            )
        } catch is CancellationError {
            return
        } catch let error as CloudflaredError where error == .commandCancelled {
            return
        } catch {
            guard !isTerminating else { return }
            alertMessage = error.localizedDescription
        }
    }

    private func dnsPlanMatchesCurrentTunnel(_ plan: DNSRoutePlan) -> Bool {
        configurationSupportsTunnelSelection(plan.tunnelName) && !isKnownDeletedTunnel(plan.tunnelName)
            && plan.expectedTunnelID == selectedTunnelID(plan.tunnelName)
    }

    func routeDNS(_ plan: DNSRoutePlan) async {
        guard !isTerminating else { return }
        guard !isRoutingDNS, !isApplyingConfiguration else { return }
        let tunnelName = plan.tunnelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostname = plan.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tunnelName.isEmpty, !hostname.isEmpty,
              !tunnelName.hasPrefix("-"), !hostname.hasPrefix("-") else {
            alertMessage = "Tunnel 名称与域名不能为空，也不能以连字符开头。"
            return
        }
        guard pendingDNSPlan == plan else {
            alertMessage = "发布内容已经变化，请重新保存本地配置后再配置 DNS 路由。"
            return
        }
        guard let installation else {
            alertMessage = "请先检测 cloudflared，再配置 DNS 路由。"
            return
        }
        guard let document = configDocument else {
            pendingDNSPlan = nil
            clearActivationFollowUp()
            alertMessage = "请先重新导入并保存本地配置，再配置 DNS 路由。"
            return
        }
        do {
            try store.verifySourceUnchanged(for: document)
            guard selectedAccountContext == document.accountContext, dnsPlanMatchesCurrentTunnel(plan) else {
                invalidatePendingDNSRoute()
                alertMessage = "账户凭据或 Tunnel 已变化，请确认后重新保存并生成 DNS 计划。"
                return
            }
        } catch ConfigurationStoreError.fileChangedSinceLoad {
            pendingDNSPlan = nil
            lastDNSRouteMessage = nil
            clearActivationFollowUp()
            alertMessage = "配置文件已在本地保存后被其他应用修改。DNS 路由未执行；请重新导入并保存后再试。"
            return
        } catch {
            pendingDNSPlan = nil
            lastDNSRouteMessage = nil
            clearActivationFollowUp()
            alertMessage = "无法重新核对本地配置，DNS 路由未执行：\(error.localizedDescription)"
            return
        }

        isRoutingDNS = true
        lastDNSRouteMessage = nil
        let routeTask = Task {
            try await CloudflaredClient(installation: installation).routeDNS(plan)
        }
        activeDNSRouteTask = routeTask
        defer {
            activeDNSRouteTask = nil
            isRoutingDNS = false
        }

        do {
            let output = try await routeTask.value
            guard !isTerminating else { return }
            queuedDNSPlans.removeAll { $0 == plan }
            pendingDNSPlan = queuedDNSPlans.first
            lastDNSRouteMessage = output.isEmpty ? "DNS 路由已配置。" : output
            presentNextActivationPrompt(deferred: true)
        } catch is CancellationError {
            return
        } catch let error as CloudflaredError where error == .commandCancelled {
            return
        } catch let error as CloudflaredError {
            guard !isTerminating else { return }
            alertMessage = error.dnsRouteErrorDescription
        } catch {
            guard !isTerminating else { return }
            alertMessage = error.localizedDescription
        }
    }

    func saveStructuredConfiguration(_ document: CloudflaredConfigDocument) async {
        guard !isTerminating else { return }
        guard !isApplyingConfiguration else { return }
        guard !isRoutingDNS else {
            alertMessage = "正在配置 DNS 路由，请完成后再保存配置。"
            return
        }
        guard let installation, let destinationURL = document.sourceURL, destinationURL == selectedConfigURL else {
            alertMessage = "请先导入配置并检测 cloudflared，再保存。"
            return
        }

        isApplyingConfiguration = true
        defer { isApplyingConfiguration = false }

        let previousDocument = configDocument
        let errors = document.validationIssues().filter { $0.severity == .error }
        guard errors.isEmpty else {
            alertMessage = errors.map(\.message).joined(separator: " ")
            return
        }

        let previewURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).preview")
        defer { removeConfigurationPreview(at: previewURL) }

        do {
            try writeConfigurationPreview(document, to: previewURL)
            let output = try await validateConfiguration(
                installation: installation,
                previewURL: previewURL
            )
            guard canContinueConfigurationOperation(for: previewURL) else { return }
            let result = try store.save(document, to: destinationURL)
            var persisted = document
            persisted.markPersistedOnDisk()
            let refreshPublishDraft = publishDraft == synchronizedPublishDraft
            configDocument = persisted
            if refreshPublishDraft { resetPublishDraftFromConfiguration() }
            configurationDraft = persisted
            lastBackupURL = result.backupURL
            lastValidationMessage = output.isEmpty ? "官方校验通过。" : output
            lastValidationSucceeded = true
            guard persisted.accountContext == selectedAccountContext else {
                invalidatePendingDNSRoute()
                alertMessage = "本地配置已保存。账户凭据已变化，请重新导入配置后再发布或启动。"
                return
            }
            rememberConfiguration(persisted)
            let addedHostnames = ConfigurationActivationPlanner.addedHostnames(
                from: previousDocument,
                to: document
            )
            let tunnelName = Self.resolvePreferredTunnelName(
                configuredTunnel: document.tunnel,
                credentialsFile: document.credentialsFile,
                tunnels: tunnels
            )
            let reference = tunnelName.flatMap { configurationSupportsTunnelSelection($0) ? tunnelReference(for: $0) : nil }
            if !addedHostnames.isEmpty, reference == nil || reference?.hasPrefix("-") == true {
                alertMessage = "本地配置已保存。请到“发布服务”选择 Tunnel，再确认 DNS 路由。"
            }
            beginActivationFollowUp(
                ConfigurationActivationPlanner.plan(
                    previous: previousDocument,
                    current: document,
                    dnsHostnames: addedHostnames,
                    tunnelName: reference,
                    connectorIsActive: tunnelName.map(canRestartTunnel(named:)) ?? false,
                    canStartConnector: tunnelName.map { tunnelIsEligibleToStart(named: $0) } ?? false,
                    expectedTunnelID: reference.flatMap(selectedTunnelID)
                )
            )
        } catch is CancellationError {
            return
        } catch let error as CloudflaredError where error == .commandCancelled {
            return
        } catch {
            guard !isTerminating else { return }
            alertMessage = error.localizedDescription
        }
    }

    private func validateConfiguration(
        installation: CloudflaredInstallation,
        previewURL: URL
    ) async throws -> String {
        let validator = configurationValidator
        let validationTask = Task {
            try await validator.validate(installation: installation, configURL: previewURL)
        }
        activeConfigurationValidationTask = validationTask
        defer { activeConfigurationValidationTask = nil }
        return try await withTaskCancellationHandler {
            try await validationTask.value
        } onCancel: {
            validationTask.cancel()
        }
    }

    private func canContinueConfigurationOperation(for previewURL: URL) -> Bool {
        !isTerminating && !Task.isCancelled && activeConfigurationPreviewURL == previewURL
    }

    private func writeConfigurationPreview(
        _ document: CloudflaredConfigDocument,
        to previewURL: URL
    ) throws {
        let descriptor = previewURL.path.withCString {
            open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        }
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        activeConfigurationPreviewURL = previewURL
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            let bytes = Data(CloudflaredConfigSerializer().serialize(document).utf8)
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            removeConfigurationPreview(at: previewURL)
            throw error
        }
    }

    private func removeConfigurationPreview(at previewURL: URL) {
        guard activeConfigurationPreviewURL == previewURL else { return }
        do {
            try fileManager.removeItem(at: previewURL)
            activeConfigurationPreviewURL = nil
        } catch {
            if !fileManager.fileExists(atPath: previewURL.path) {
                activeConfigurationPreviewURL = nil
            }
        }
    }

    func validateCurrentConfiguration() async {
        guard let installation, let url = selectedConfigURL else {
            alertMessage = "请先导入配置并检测 cloudflared。"
            return
        }
        do {
            let output = try await CloudflaredClient(installation: installation).validate(configURL: url)
            lastValidationMessage = output.isEmpty ? "官方校验通过。" : output
            lastValidationSucceeded = true
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func testMatchingRule(urlText: String) async {
        guard let installation, let configURL = selectedConfigURL, let url = URL(string: urlText) else {
            alertMessage = "请先输入有效 URL 并导入配置。"
            return
        }
        do {
            lastValidationMessage = try await CloudflaredClient(installation: installation)
                .matchingRule(configURL: configURL, url: url)
            lastValidationSucceeded = false
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func startTunnel(named tunnelName: String, automatic: Bool = false) {
        guard !isTerminating else { return }
        guard !isRoutingDNS else {
            alertMessage = "正在配置 DNS 路由，请完成后再启动 Tunnel。"
            return
        }
        guard !isApplyingConfiguration else {
            alertMessage = "正在保存配置，请完成后再启动 Tunnel。"
            return
        }
        guard !isManagedConnectorActive else {
            alertMessage = CloudflaredError.processAlreadyRunning.localizedDescription
            return
        }
        guard let installation else {
            alertMessage = CloudflaredError.executableNotFound.localizedDescription
            return
        }
        let name = tunnelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            alertMessage = "请选择要运行的 Tunnel。"
            return
        }
        guard !name.hasPrefix("-") else {
            alertMessage = "Tunnel 名称不能以连字符开头。"
            return
        }
        guard !isKnownDeletedTunnel(name) else {
            alertMessage = "所选 Tunnel 已删除，无法启动。请改选一个可用 Tunnel。"
            return
        }
        guard selectedConfigURL != nil else {
            alertMessage = "请先导入与该 Tunnel 对应的本地配置，再启动。"
            return
        }
        guard configurationSupportsTunnelSelection(name) else {
            alertMessage = "所选 Tunnel 与当前配置的 tunnel / credentials-file 不匹配。请导入这个 Tunnel 的本地配置，避免把专属凭据配给其他 Tunnel。"
            return
        }
        let client = CloudflaredClient(installation: installation)
        let arguments = client.runArguments(
            tunnel: tunnelReference(for: name),
            configURL: selectedConfigURL,
            credentialsURL: configDocument?.resolvePath(configDocument?.credentialsFile),
            originCertificateURL: configDocument?.resolvePath(configDocument?.originCertificate),
            transportProtocol: transportProtocol
        )
        let executableURL = installation.executableURL
        let reference = tunnelReference(for: name)
        let targetID = selectedTunnelID(name)
        let configuration = configDocument
        Task { @MainActor in
            guard !isTerminating, let configuration else { return }
            guard configuration == configDocument else {
                if automatic { startupAutomationMessage = "配置已切换，已取消本次自动启动。" }
                return
            }
            do {
                try store.verifySourceUnchanged(for: configuration)
                guard configuration.accountContext == selectedAccountContext, configurationSupportsTunnelSelection(name),
                      !isKnownDeletedTunnel(name), targetID == selectedTunnelID(name) else {
                    throw ConfigurationStoreError.tunnelSelectionChanged
                }
                try await processController.start(
                    executableURL: executableURL,
                    arguments: arguments,
                    tunnelName: reference,
                    tunnelID: targetID,
                    registrationLogsVisible: configuration.registrationLogsVisible
                )
                startupAutomationMessage = automatic ? "已按设置启动当前 Tunnel。" : nil
            } catch {
                guard !isTerminating else { return }
                if automatic { startupAutomationMessage = "自动启动 Tunnel 失败：\(error.localizedDescription)" }
                alertMessage = error.localizedDescription
            }
        }
    }

    func stopTunnel() {
        do {
            try processController.stop()
            startupAutomationMessage = nil
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func restartTunnel(named tunnelName: String) {
        guard !isTerminating else { return }
        guard !isRoutingDNS else {
            alertMessage = "正在配置 DNS 路由，请完成后再重新启动 Tunnel。"
            return
        }
        guard !isApplyingConfiguration else {
            alertMessage = "正在保存配置，请完成后再重新启动 Tunnel。"
            return
        }
        guard let installation else {
            alertMessage = CloudflaredError.executableNotFound.localizedDescription
            return
        }
        let name = tunnelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            alertMessage = "请选择要运行的 Tunnel。"
            return
        }
        guard !name.hasPrefix("-") else {
            alertMessage = "Tunnel 名称不能以连字符开头。"
            return
        }
        guard !isKnownDeletedTunnel(name) else {
            alertMessage = "所选 Tunnel 已删除，无法重新启动。请改选一个可用 Tunnel。"
            return
        }
        if isManagedConnectorActive, !canRestartTunnel(named: name) {
            alertMessage = "当前运行的是其他 Tunnel 或配置。如需切换，请先停止正在运行的连接器。"
            return
        }
        guard selectedConfigURL != nil else {
            alertMessage = "请先导入与该 Tunnel 对应的本地配置，再重新启动。"
            return
        }
        guard configurationSupportsTunnelSelection(name) else {
            alertMessage = "所选 Tunnel 与当前配置的 tunnel / credentials-file 不匹配。请导入这个 Tunnel 的本地配置，避免把专属凭据配给其他 Tunnel。"
            return
        }
        let client = CloudflaredClient(installation: installation)
        let arguments = client.runArguments(
            tunnel: tunnelReference(for: name),
            configURL: selectedConfigURL,
            credentialsURL: configDocument?.resolvePath(configDocument?.credentialsFile),
            originCertificateURL: configDocument?.resolvePath(configDocument?.originCertificate),
            transportProtocol: transportProtocol
        )
        let executableURL = installation.executableURL
        let reference = tunnelReference(for: name)
        let targetID = selectedTunnelID(name)
        let configuration = configDocument
        Task { @MainActor in
            guard !isTerminating, let configuration, configuration == configDocument else { return }
            do {
                let expected = configuration.sourceSnapshot?.currentState()
                let account = configuration.accountContext
                if isManagedConnectorActive, account != processController.managedAccountContext || !canRestartTunnel(named: name) {
                    throw ConfigurationStoreError.tunnelSelectionChanged
                }
                try await processController.restart(
                    executableURL: executableURL,
                    arguments: arguments,
                    tunnelName: reference,
                    tunnelID: targetID,
                    registrationLogsVisible: configuration.registrationLogsVisible
                ) { [weak model = self] in
                    guard let model, !model.isTerminating else { throw CloudflaredError.commandCancelled }
                    guard model.configDocument == configuration, configuration.sourceSnapshot?.currentState() == expected,
                          model.selectedAccountContext == account, account == configuration.accountContext,
                          model.configurationSupportsTunnelSelection(name), !model.isKnownDeletedTunnel(name),
                          model.selectedTunnelID(name) == targetID else { throw ConfigurationStoreError.tunnelSelectionChanged }
                    try model.store.verifySourceUnchanged(for: configuration)
                }
                startupAutomationMessage = nil
            } catch {
                guard !isTerminating else { return }
                alertMessage = error.localizedDescription
            }
        }
    }

    func retryTunnelUsingHTTP2() {
        retryTunnel(using: .http2)
    }

    func retryTunnelUsingQUIC() {
        retryTunnel(using: .quic)
    }

    private func retryTunnel(using transport: TunnelTransportProtocol) {
        transportProtocol = transport
        switch processController.processState {
        case .running, .starting:
            guard let name = processController.managedTunnelName else { return }
            restartTunnel(named: name)
        default:
            guard let name = preferredTunnelName else { return }
            startTunnel(named: name)
        }
    }

    func isKnownDeletedTunnel(_ name: String) -> Bool {
        !availableTunnels.contains { $0.matchesSelection(name) } && tunnels.contains { $0.matchesSelection(name) }
    }

    func openMainWindow(section: AppSection? = nil, openWindow: OpenWindowAction) {
        if let section { requestedSection = section }
        ApplicationActivation.openWindow {
            openWindow(id: "main")
        }
    }

    func quitApplication() {
        NSApplication.shared.terminate(nil)
    }

    private func evaluateStartupAutomationIfNeeded() {
        guard !isTerminating else { return }
        guard !hasEvaluatedStartupAutomation else { return }
        hasEvaluatedStartupAutomation = true
        guard startTunnelOnLaunch else {
            startupAutomationMessage = nil
            return
        }
        guard installation != nil else {
            startupAutomationMessage = "已启用自动启动 Tunnel，但尚未检测到 cloudflared。"
            return
        }
        guard let tunnelName = preferredTunnelName else {
            startupAutomationMessage = "已启用自动启动 Tunnel，但尚未找到可运行的 Tunnel 或配置。"
            return
        }
        guard configurationSupportsTunnelSelection(tunnelName) else {
            startupAutomationMessage = "已启用自动启动 Tunnel，但当前配置与可运行 Tunnel 不匹配。"
            return
        }
        if let savedID = userDefaults.string(forKey: Self.selectedTunnelIDKey),
           selectedTunnelID(tunnelName) != UUID(uuidString: savedID) {
            startupAutomationMessage = "无法核实当前 Tunnel 与上次选择的 UUID 一致。请检查账户或重新导入配置。"
            return
        }
        guard processController.processState == .stopped else { return }
        startupAutomationMessage = "正在按设置启动当前 Tunnel。"
        startTunnel(named: tunnelName, automatic: true)
    }

    private func applyAppearance() {
        NSApplication.shared.appearance = appearance.applicationAppearance
    }
}

extension UTType {
    static var yaml: UTType {
        UTType(filenameExtension: "yml") ?? .plainText
    }
}
