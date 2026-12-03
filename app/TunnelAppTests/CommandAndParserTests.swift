import Foundation
import XCTest
@testable import TunnelApp

final class CommandAndParserTests: XCTestCase {
    func testAppIdentityUsesRequestedBundleIdentifier() {
        XCTAssertEqual(AppIdentity.bundleIdentifier, "app.ihopeful.Tunnelful")
        XCTAssertEqual(AppIdentity.launchAgentLabel, "app.ihopeful.Tunnelful.login")
        XCTAssertEqual(AppIdentity.legacyBundleIdentifier, "app.tunnelful.mac")
    }

    func testBundleIdentifierMigrationCopiesOnlyMissingValuesAndKeepsLegacyDomain() throws {
        let suffix = UUID().uuidString
        let legacyDomain = "app.ihopeful.Tunnelful.migration-legacy.\(suffix)"
        let currentDomain = "app.ihopeful.Tunnelful.migration-current.\(suffix)"
        let defaults = UserDefaults.standard
        defer {
            defaults.removePersistentDomain(forName: legacyDomain)
            defaults.removePersistentDomain(forName: currentDomain)
        }

        let checkDate = Date(timeIntervalSince1970: 1_700_000_000)
        defaults.setPersistentDomain(
            [
                "appearance": "dark",
                "startTunnelOnLaunch": true,
                "SULastCheckTime": checkDate
            ],
            forName: legacyDomain
        )
        defaults.setPersistentDomain(
            [
                "appearance": "light",
                "newDomainOnly": "preserve"
            ],
            forName: currentDomain
        )

        XCTAssertTrue(
            AppDomainMigration.migrateLegacyDefaultsIfNeeded(
                userDefaults: defaults,
                legacyDomain: legacyDomain,
                currentDomain: currentDomain,
                environment: [:]
            )
        )

        let migrated = try XCTUnwrap(defaults.persistentDomain(forName: currentDomain))
        XCTAssertEqual(migrated["appearance"] as? String, "light")
        XCTAssertEqual(migrated["startTunnelOnLaunch"] as? Bool, true)
        XCTAssertEqual(migrated["SULastCheckTime"] as? Date, checkDate)
        XCTAssertEqual(migrated["newDomainOnly"] as? String, "preserve")
        XCTAssertEqual(
            defaults.persistentDomain(forName: legacyDomain)?["appearance"] as? String,
            "dark"
        )

        var legacyValues = try XCTUnwrap(defaults.persistentDomain(forName: legacyDomain))
        legacyValues["lateLegacyValue"] = "must-not-copy"
        defaults.setPersistentDomain(legacyValues, forName: legacyDomain)
        XCTAssertFalse(
            AppDomainMigration.migrateLegacyDefaultsIfNeeded(
                userDefaults: defaults,
                legacyDomain: legacyDomain,
                currentDomain: currentDomain,
                environment: [:]
            )
        )
        XCTAssertNil(
            defaults.persistentDomain(forName: currentDomain)?["lateLegacyValue"]
        )
    }

    @MainActor
    func testReleaseSmokeTestSkipsMigrationAndUsesEmptyIsolatedDefaults() throws {
        let suffix = UUID().uuidString
        let legacyDomain = "app.ihopeful.Tunnelful.smoke-legacy.\(suffix)"
        let currentDomain = "app.ihopeful.Tunnelful.smoke-current.\(suffix)"
        let smokeSuite = "app.ihopeful.Tunnelful.smoke-suite.\(suffix)"
        let defaults = UserDefaults.standard
        let environment = [AppIdentity.releaseSmokeTestEnvironmentKey: "1"]
        defer {
            defaults.removePersistentDomain(forName: legacyDomain)
            defaults.removePersistentDomain(forName: currentDomain)
            defaults.removePersistentDomain(forName: smokeSuite)
        }

        defaults.setPersistentDomain(
            ["startTunnelOnLaunch": true],
            forName: legacyDomain
        )
        XCTAssertFalse(
            AppDomainMigration.migrateLegacyDefaultsIfNeeded(
                userDefaults: defaults,
                legacyDomain: legacyDomain,
                currentDomain: currentDomain,
                environment: environment
            )
        )
        XCTAssertNil(defaults.persistentDomain(forName: currentDomain))

        let staleSmokeDefaults = try XCTUnwrap(UserDefaults(suiteName: smokeSuite))
        staleSmokeDefaults.set(true, forKey: "startTunnelOnLaunch")
        let isolatedDefaults = AppDomainMigration.applicationUserDefaults(
            environment: environment,
            smokeTestSuiteName: smokeSuite
        )
        let model = AppModel(
            processController: TunnelProcessController(),
            userDefaults: isolatedDefaults
        )
        XCTAssertFalse(model.startTunnelOnLaunch)
        XCTAssertNotEqual(smokeSuite, AppIdentity.bundleIdentifier)
    }

    @MainActor
    func testAppearanceDefaultsToSystemAndPersistsSelection() {
        let suiteName = "app.ihopeful.Tunnelful.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("无法创建隔离的 UserDefaults。")
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let firstModel = AppModel(
            processController: TunnelProcessController(),
            userDefaults: defaults
        )
        XCTAssertEqual(firstModel.appearance, .system)
        XCTAssertNil(firstModel.appearance.colorScheme)

        firstModel.appearance = .dark
        XCTAssertEqual(NSApplication.shared.appearance?.name, .darkAqua)

        firstModel.appearance = .system
        XCTAssertNil(NSApplication.shared.appearance)

        firstModel.appearance = .dark

        let restoredModel = AppModel(
            processController: TunnelProcessController(),
            userDefaults: defaults
        )
        XCTAssertEqual(restoredModel.appearance, .dark)
        XCTAssertEqual(restoredModel.appearance.colorScheme, .dark)
        XCTAssertEqual(AppAppearance.allCases.map(\.title), ["跟随系统", "浅色", "深色"])
    }

    func testMenuBarSymbolDistinguishesStoppedConnectingAndConnected() {
        XCTAssertEqual(
            MenuBarStatusSymbol.name(process: .stopped, edge: .unknown),
            "circle.dotted"
        )
        XCTAssertEqual(
            MenuBarStatusSymbol.name(process: .starting, edge: .connecting),
            "icloud.and.arrow.up"
        )
        XCTAssertEqual(
            MenuBarStatusSymbol.name(process: .running(pid: 1), edge: .connecting),
            "icloud.and.arrow.up"
        )
        XCTAssertEqual(
            MenuBarStatusSymbol.name(process: .running(pid: 1), edge: .connected),
            "point.3.filled.connected.trianglepath.dotted"
        )
        XCTAssertEqual(
            MenuBarStatusSymbol.name(process: .running(pid: 1), edge: .unreachable),
            "exclamationmark.triangle"
        )
    }

    func testMenuBarAccessibilityStatusIncludesManagedTunnel() {
        XCTAssertEqual(
            MenuBarStatusPresentation.text(
                process: .stopped,
                edge: .unknown,
                tunnelName: nil
            ),
            "Tunnel 已停止"
        )
        XCTAssertEqual(
            MenuBarStatusPresentation.text(
                process: .running(pid: 1),
                edge: .connected,
                tunnelName: "production"
            ),
            "production：已连接 Cloudflare Edge"
        )
        XCTAssertEqual(
            MenuBarStatusPresentation.text(
                process: .running(pid: 1),
                edge: .unreachable,
                tunnelName: "production"
            ),
            "production：无法连接 Cloudflare Edge"
        )
    }

    @MainActor
    func testTransportProtocolDefaultsToAutoAndPersistsSelection() {
        let suiteName = "app.ihopeful.Tunnelful.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("无法创建隔离的 UserDefaults。")
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let firstModel = AppModel(
            processController: TunnelProcessController(),
            userDefaults: defaults
        )
        XCTAssertEqual(firstModel.transportProtocol, .auto)

        firstModel.transportProtocol = .http2

        let restoredModel = AppModel(
            processController: TunnelProcessController(),
            userDefaults: defaults
        )
        XCTAssertEqual(restoredModel.transportProtocol, .http2)

        firstModel.retryTunnelUsingQUIC()
        XCTAssertEqual(firstModel.transportProtocol, .quic)

        let restoredAfterQUIC = AppModel(
            processController: TunnelProcessController(),
            userDefaults: defaults
        )
        XCTAssertEqual(restoredAfterQUIC.transportProtocol, .quic)
    }

    func testRunArgumentsAlwaysIncludeProtocolFlag() {
        let installation = CloudflaredInstallation(
            executableURL: URL(fileURLWithPath: "/usr/local/bin/cloudflared"),
            version: "2026.1.0",
            source: .custom
        )
        let client = CloudflaredClient(installation: installation)
        let config = URL(fileURLWithPath: "/tmp/config.yml")

        XCTAssertEqual(
            client.runArguments(tunnel: "dev", configURL: config, transportProtocol: .auto),
            ["tunnel", "--protocol", "auto", "--config", config.path, "run", "dev"]
        )
        XCTAssertEqual(
            client.runArguments(tunnel: "dev", configURL: config, transportProtocol: .http2),
            ["tunnel", "--protocol", "http2", "--config", config.path, "run", "dev"]
        )
        XCTAssertEqual(
            client.runArguments(tunnel: "dev", configURL: nil, transportProtocol: .quic),
            ["tunnel", "--protocol", "quic", "run", "dev"]
        )
    }

    func testCommandRunnerPassesArgumentsWithoutShellExpansion() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let payload = "literal; touch \(marker.path)"

        let result = try await CloudflaredCommandRunner().run(
            executableURL: URL(fileURLWithPath: "/usr/bin/printf"),
            arguments: ["%s", payload]
        )

        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.standardOutput, payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testCommandRunnerDrainsLargeStandardOutputAndErrorWithoutDeadlock() async throws {
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tunnelful-large-output-\(UUID().uuidString)")
        let script = """
        #!/bin/sh
        i=0
        while [ "$i" -lt 7000 ]; do
          printf 'stdout-line-%05d-abcdefghijklmnopqrstuvwxyz\\n' "$i"
          printf 'stderr-line-%05d-abcdefghijklmnopqrstuvwxyz\\n' "$i" >&2
          i=$((i + 1))
        done
        """
        try Data(script.utf8).write(to: scriptURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: scriptURL.path
        )
        defer { try? FileManager.default.removeItem(at: scriptURL) }

        let result = try await CloudflaredCommandRunner().run(executableURL: scriptURL, arguments: [])

        XCTAssertTrue(result.succeeded)
        XCTAssertGreaterThan(result.standardOutput.utf8.count, 64 * 1024)
        XCTAssertGreaterThan(result.standardError.utf8.count, 64 * 1024)
        XCTAssertTrue(result.standardOutput.contains("stdout-line-06999"))
        XCTAssertTrue(result.standardError.contains("stderr-line-06999"))
    }

    func testCommandRunnerSupportsTaskCancellation() async {
        let runner = CloudflaredCommandRunner(timeout: 10, terminationGracePeriod: 0.1)
        let started = Date()
        let task = Task {
            try await runner.run(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["10"]
            )
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertEqual(error as? CloudflaredError, .commandCancelled)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testCommandRunnerTimesOutAndStopsProcess() async {
        let runner = CloudflaredCommandRunner(timeout: 0.1, terminationGracePeriod: 0.1)
        let started = Date()
        do {
            _ = try await runner.run(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["10"]
            )
            XCTFail("Expected timeout")
        } catch {
            XCTAssertEqual(error as? CloudflaredError, .commandTimedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testDNSRouteTimeoutRequiresRemoteVerificationBeforeRetry() {
        let message = CloudflaredError.commandTimedOut.dnsRouteErrorDescription

        XCTAssertTrue(message.contains("远端结果未知"))
        XCTAssertTrue(message.contains("可能已生效"))
        XCTAssertTrue(message.contains("核对记录"))
        XCTAssertTrue(message.contains("再决定是否重试"))
    }

    func testDetectorContinuesPastInvalidExecutableAndReadsVersionFromStandardError() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tunnelful-detector-\(UUID().uuidString)", isDirectory: true)
        let firstDirectory = root.appendingPathComponent("first", isDirectory: true)
        let secondDirectory = root.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: firstDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let first = firstDirectory.appendingPathComponent("cloudflared")
        let second = secondDirectory.appendingPathComponent("cloudflared")
        for url in [first, second] {
            FileManager.default.createFile(atPath: url.path, contents: Data())
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o700)],
                ofItemAtPath: url.path
            )
        }

        let runner = DetectorStubRunner(validExecutablePath: second.path)
        let detector = CloudflaredExecutableDetector(
            runner: runner,
            environment: ["PATH": "\(firstDirectory.path):\(secondDirectory.path)"],
            standardPaths: []
        )

        let installation = try await detector.detect()

        XCTAssertEqual(installation.executableURL.path, second.path)
        XCTAssertEqual(installation.version, "2026.9.1")
    }

    func testDetectorPropagatesCommandCancellationWithoutTryingFallbacks() async throws {
        let runner = CancellingDetectorRunner()
        let detector = CloudflaredExecutableDetector(
            runner: runner,
            environment: [:],
            standardPaths: ["/usr/bin/printf", "/bin/echo"]
        )

        do {
            _ = try await detector.detect()
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertEqual(error as? CloudflaredError, .commandCancelled)
        }
        let callCount = await runner.callCount()
        XCTAssertEqual(callCount, 1)
    }

    func testConfigurationLocatorIncludesInjectedSystemDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tunnelful-locator-\(UUID().uuidString)", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let system = root.appendingPathComponent("etc-cloudflared", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: system, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let systemConfig = system.appendingPathComponent("config.yml")
        try Data("ingress:\n  - service: http_status:404\n".utf8).write(to: systemConfig)

        let discovered = ConfigurationLocator(
            homeDirectory: home,
            systemDirectories: [system]
        ).discover()

        XCTAssertEqual(discovered, [systemConfig])
    }

    func testEnvironmentInspectorUsesOnlyCredentialMetadata() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tunnelful-environment-\(UUID().uuidString)", isDirectory: true)
        let cloudflaredDirectory = root.appendingPathComponent(".cloudflared", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudflaredDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let certificate = cloudflaredDirectory.appendingPathComponent("cert.pem")
        let credentials = cloudflaredDirectory.appendingPathComponent("tunnel.json")
        try makeOriginCertificate(apiToken: "certificate-super-secret").write(to: certificate)
        try Data("credential-super-secret".utf8).write(to: credentials)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: certificate.path)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: credentials.path)

        let configURL = cloudflaredDirectory.appendingPathComponent("config.yml")
        try Data("placeholder".utf8).write(to: configURL)
        let document = CloudflaredConfigDocument(
            sourceURL: configURL,
            tunnel: "sample",
            credentialsFile: "$HOME/.cloudflared/tunnel.json",
            ingress: [IngressRule(service: "http_status:404")]
        )

        let report = EnvironmentInspector(homeDirectory: root).inspect(
            installation: CloudflaredInstallation(
                executableURL: URL(fileURLWithPath: "/usr/local/bin/cloudflared"),
                version: "2026.9.1",
                source: .officialPackage
            ),
            configDocument: document,
            tunnelState: .loaded(count: 1),
            launchAtLoginState: .disabled,
            startTunnelOnLaunch: false
        )

        XCTAssertTrue(report.hasCertificate)
        XCTAssertTrue(report.hasTunnelCredentials)
        XCTAssertTrue(report.isReadyToRun)
        let allDetails = report.items.map(\.detail).joined(separator: " ")
        XCTAssertFalse(allDetails.contains("certificate-super-secret"))
        XCTAssertFalse(allDetails.contains("credential-super-secret"))
        XCTAssertFalse(allDetails.contains(root.path))
    }

    func testLegacyCertificateAndImplicitUUIDCredentials() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = home.appendingPathComponent(".cloudflared")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let cert = directory.appendingPathComponent("cert.pem")
        try makeOriginCertificate(accountID: nil).write(to: cert)
        let inspector = EnvironmentInspector(homeDirectory: home)
        XCTAssertFalse(inspector.hasUsableCertificate())
        let backup = try XCTUnwrap(inspector.backupInvalidUserCertificateIfNeeded())
        XCTAssertEqual(try Data(contentsOf: backup), try makeOriginCertificate(accountID: nil))
        let id = UUID().uuidString.lowercased()
        let legacyDirectory = home.appendingPathComponent(".cloudflare-warp")
        try FileManager.default.createDirectory(at: legacyDirectory, withIntermediateDirectories: false)
        try Data("sample".utf8).write(to: legacyDirectory.appendingPathComponent(id + ".json"))
        let document = CloudflaredConfigDocument(sourceURL: home.appendingPathComponent("manual.yml"), tunnel: id,
                                                ingress: [IngressRule(service: "http_status:404")])
        let report = inspector.inspect(installation: nil, configDocument: document, tunnelState: .notChecked,
                                       launchAtLoginState: .disabled, startTunnelOnLaunch: false)
        XCTAssertTrue(report.hasTunnelCredentials)
        XCTAssertEqual(document.resolvePath("relative.json"), home.appendingPathComponent("relative.json").standardizedFileURL)
    }

    func testLegacyConfigurationDiscoveryAndNamedImplicitCredentials() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = home.appendingPathComponent(".cloudflare-warp")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let config = directory.appendingPathComponent("config.yml")
        let id = UUID()
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".cloudflared").appendingPathComponent(id.uuidString.lowercased() + ".json"),
            withIntermediateDirectories: true
        )
        try Data("tunnel: named\ningress:\n- service: http_status:404".utf8).write(to: config)
        try Data("sample".utf8).write(to: directory.appendingPathComponent(id.uuidString.lowercased() + ".json"))
        XCTAssertEqual(ConfigurationLocator(homeDirectory: home, systemDirectories: []).discover(), [config])
        let report = EnvironmentInspector(homeDirectory: home).inspect(
            installation: nil, configDocument: try CloudflaredConfigurationStore().load(from: config),
            tunnelState: .loaded(count: 1), resolvedTunnelID: id, launchAtLoginState: .disabled, startTunnelOnLaunch: false)
        XCTAssertTrue(report.hasTunnelCredentials)
    }

    func testOriginCertificateRecognizesPEMBlocksAndTokenFieldSpelling() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = home.appendingPathComponent(".cloudflared")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let cert = directory.appendingPathComponent("cert.pem")
        let inspector = EnvironmentInspector(homeDirectory: home)
        func block(_ name: String, _ payload: String) -> String {
            "-----BEGIN \(name)-----\n\(Data(payload.utf8).base64EncodedString())\n-----END \(name)-----\n"
        }
        let token = block("ARGO TUNNEL TOKEN", #"{"AccountID":"a","ZoneID":"z","APIToKen":"t"}"#)
        try Data((block("CERTIFICATE", "legacy") + token).utf8).write(to: cert)
        XCTAssertTrue(inspector.hasUsableCertificate())
        let canonical = String(decoding: try makeOriginCertificate(), as: UTF8.self)
        for invalid in [canonical + block("OTHER", "unknown"), "inline " + canonical, token + token] {
            try Data(invalid.utf8).write(to: cert)
            XCTAssertFalse(inspector.hasUsableCertificate())
        }
    }

    func testEnvironmentInspectorReportsInheritedProxyVariables() {
        let report = EnvironmentInspector().inspect(
            installation: nil,
            configDocument: nil,
            tunnelState: .notChecked,
            launchAtLoginState: .disabled,
            startTunnelOnLaunch: false,
            processEnvironment: ["HTTPS_PROXY": "http://127.0.0.1:8080"]
        )

        XCTAssertTrue(report.items.contains { $0.id == "proxy" && $0.detail.contains("HTTPS_PROXY") })
    }

    func testEnvironmentInspectorValidatesCertificateAndFollowsSymlinkTarget() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tunnelful-certificate-\(UUID().uuidString)", isDirectory: true)
        let cloudflaredDirectory = root.appendingPathComponent(".cloudflared", isDirectory: true)
        let target = root.appendingPathComponent("origin-cert.pem")
        let certificate = cloudflaredDirectory.appendingPathComponent("cert.pem")
        try FileManager.default.createDirectory(at: cloudflaredDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try makeOriginCertificate().write(to: target)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o400)],
            ofItemAtPath: target.path
        )
        try FileManager.default.createSymbolicLink(at: certificate, withDestinationURL: target)

        let inspector = EnvironmentInspector(homeDirectory: root)
        XCTAssertTrue(inspector.hasUsableCertificate())
        XCTAssertNil(try inspector.backupInvalidUserCertificateIfNeeded())
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: certificate.path),
            target.path
        )

        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: target.path
        )
        try Data("not a Cloudflare origin certificate".utf8).write(to: target)
        XCTAssertFalse(inspector.hasUsableCertificate())
    }

    @MainActor
    func testTunnelControlsRejectOptionLikeTunnelNames() throws {
        let suiteName = "app.ihopeful.Tunnelful.tunnel-name-tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let processController = TunnelProcessController()
        let model = AppModel(
            processController: processController,
            initialInstallation: CloudflaredInstallation(
                executableURL: URL(fileURLWithPath: "/usr/bin/true"),
                version: "test",
                source: .custom
            ),
            userDefaults: defaults
        )

        model.startTunnel(named: "  --hello-world  ")
        XCTAssertEqual(model.alertMessage, "Tunnel 名称不能以连字符开头。")
        XCTAssertEqual(processController.processState, .stopped)

        model.alertMessage = nil
        model.startTunnel(named: "sample")
        XCTAssertEqual(model.alertMessage, "请先导入与该 Tunnel 对应的本地配置，再启动。")
        XCTAssertEqual(processController.processState, .stopped)

        model.alertMessage = nil
        model.restartTunnel(named: "--token")
        XCTAssertEqual(model.alertMessage, "Tunnel 名称不能以连字符开头。")
        XCTAssertEqual(processController.processState, .stopped)
    }

    @MainActor
    func testLoginFailureDoesNotExposeCommandOutput() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tunnelful-login-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let executable = root.appendingPathComponent("cloudflared")
        let secretURL = "https://example.com/authorize?token=secret-login-token"
        let script = "#!/bin/sh\nprintf '%s\\n' '\(secretURL)' >&2\nexit 7\n"
        try Data(script.utf8).write(to: executable, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: executable.path
        )

        let controller = CloudflaredLoginController(
            inspector: EnvironmentInspector(homeDirectory: root)
        )
        await controller.start(executableURL: executable) {}

        for _ in 0..<500 {
            guard controller.isRunning else { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertFalse(controller.isRunning, "Login process did not finish within five seconds")
        guard case let .failed(message) = controller.state else {
            return XCTFail("Expected a compact login failure")
        }
        XCTAssertFalse(message.contains(secretURL))
        XCTAssertFalse(message.contains("secret-login-token"))
        XCTAssertTrue(message.contains("7"))
        XCTAssertTrue(message.contains("example.com") || message.contains("<已隐藏>"))
    }

    @MainActor
    func testLoginSurfacesBrowserURLWhileWaiting() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tunnelful-login-url-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let loginURL = "https://dash.cloudflare.com/argotunnel?callback=https://login.example.com/abc"
        let executable = root.appendingPathComponent("cloudflared")
        let script = "#!/bin/sh\nprintf '%s\\n' '\(loginURL)' >&2\nexec /bin/sleep 30\n"
        try Data(script.utf8).write(to: executable, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: executable.path
        )

        let controller = CloudflaredLoginController(
            inspector: EnvironmentInspector(homeDirectory: root),
            timeout: 5,
            terminationGracePeriod: 0.1
        )
        await controller.start(executableURL: executable) {}

        for _ in 0..<500 {
            if controller.progressMessage != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(controller.state, .running)
        XCTAssertEqual(controller.progressMessage, loginURL)
        XCTAssertTrue(controller.isRunning)

        controller.cancel()
        for _ in 0..<500 where controller.isRunning {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.state, .cancelled)
        XCTAssertNil(controller.progressMessage)
    }

    @MainActor
    func testLoginIsOwnedAndCanBeCancelledBeforeWatchdogAcknowledges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let status = directory.appendingPathComponent("watchdog.status")
        let sleep = URL(fileURLWithPath: "/bin/sleep")
        var launches = 0
        let controller = CloudflaredLoginController(inspector: EnvironmentInspector(homeDirectory: directory),
                                                   terminationGracePeriod: 0.1) { _, _, environment in
            launches += 1
            return SupervisedProcessInvocation(executableURL: sleep, arguments: ["10"], environment: environment, statusURL: status)
        }
        let first = Task { await controller.start(executableURL: sleep) { XCTFail("unexpected login") } }
        for _ in 0..<100 where launches == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(controller.isRunning)
        XCTAssertEqual(controller.state, .running)
        let second = Task { await controller.start(executableURL: sleep) { XCTFail("duplicate login") } }
        await Task.yield()
        let stopped = expectation(description: "login shutdown completed")
        controller.shutdown { stopped.fulfill() }
        try Data("ok\n".utf8).write(to: status, options: .atomic)
        await first.value
        await second.value
        await fulfillment(of: [stopped], timeout: 3)
        XCTAssertEqual(launches, 1)
        XCTAssertEqual(controller.state, .cancelled)
    }

    @MainActor
    func testLoginBacksUpInvalidCertificateBeforeRetrying() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tunnelful-login-recovery-\(UUID().uuidString)", isDirectory: true)
        let cloudflaredDirectory = root.appendingPathComponent(".cloudflared", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudflaredDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let certificate = cloudflaredDirectory.appendingPathComponent("cert.pem")
        let invalidCertificate = Data("stale-invalid-certificate".utf8)
        try invalidCertificate.write(to: certificate)

        let executable = root.appendingPathComponent("cloudflared")
        let validCertificate = try makeOriginCertificate().base64EncodedString()
        let script = "#!/bin/sh\nprintf '%s' '\(validCertificate)' | /usr/bin/base64 -D > '\(certificate.path)'\nexit 0\n"
        try Data(script.utf8).write(to: executable, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: executable.path
        )

        let controller = CloudflaredLoginController(
            inspector: EnvironmentInspector(homeDirectory: root)
        )
        let completion = LoginCompletionRecorder()
        await controller.start(executableURL: executable) {
            completion.callCount += 1
        }

        for _ in 0..<100 where controller.isRunning {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(controller.state, .succeeded)
        XCTAssertEqual(completion.callCount, 1)
        XCTAssertTrue(EnvironmentInspector(homeDirectory: root).hasUsableCertificate())

        let backups = try FileManager.default.contentsOfDirectory(
            at: cloudflaredDirectory,
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix("cert.pem.invalid.") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(backups.first)), invalidCertificate)
    }

    @MainActor
    func testLoginDoesNotMoveValidCertificate() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tunnelful-login-valid-certificate-\(UUID().uuidString)", isDirectory: true)
        let cloudflaredDirectory = root.appendingPathComponent(".cloudflared", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudflaredDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let certificate = cloudflaredDirectory.appendingPathComponent("cert.pem")
        let original = try makeOriginCertificate()
        try original.write(to: certificate)

        let controller = CloudflaredLoginController(
            inspector: EnvironmentInspector(homeDirectory: root)
        )
        await controller.start(executableURL: URL(fileURLWithPath: "/usr/bin/true")) {}

        XCTAssertEqual(
            controller.state,
            .failed("已发现 cert.pem。为避免覆盖账户凭据，请先使用“验证账户”。")
        )
        XCTAssertEqual(try Data(contentsOf: certificate), original)
        let backups = try FileManager.default.contentsOfDirectory(
            at: cloudflaredDirectory,
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix("cert.pem.invalid.") }
        XCTAssertTrue(backups.isEmpty)
    }

    @MainActor
    func testLoginBacksUpBrokenCertificateSymlinkBeforeRetrying() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tunnelful-login-broken-link-\(UUID().uuidString)", isDirectory: true)
        let cloudflaredDirectory = root.appendingPathComponent(".cloudflared", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudflaredDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let certificate = cloudflaredDirectory.appendingPathComponent("cert.pem")
        let missingTarget = root.appendingPathComponent("missing-origin-cert.pem")
        try FileManager.default.createSymbolicLink(at: certificate, withDestinationURL: missingTarget)

        let executable = root.appendingPathComponent("cloudflared")
        let validCertificate = try makeOriginCertificate().base64EncodedString()
        let script = "#!/bin/sh\nprintf '%s' '\(validCertificate)' | /usr/bin/base64 -D > '\(certificate.path)'\nexit 0\n"
        try Data(script.utf8).write(to: executable, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: executable.path
        )

        let controller = CloudflaredLoginController(
            inspector: EnvironmentInspector(homeDirectory: root)
        )
        await controller.start(executableURL: executable) {}

        for _ in 0..<100 where controller.isRunning {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(controller.state, .succeeded)
        XCTAssertTrue(EnvironmentInspector(homeDirectory: root).hasUsableCertificate())

        let backups = try FileManager.default.contentsOfDirectory(
            at: cloudflaredDirectory,
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix("cert.pem.invalid.") }
        let backup = try XCTUnwrap(backups.first)
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: backup.path),
            missingTarget.path
        )
    }

    @MainActor
    func testLoginInvalidExecutableFailsWithoutReportingWatchdogExit() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tunnelful-login-invalid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let executable = root.appendingPathComponent("cloudflared")
        try Data("not a valid executable".utf8).write(to: executable, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: executable.path
        )

        let controller = CloudflaredLoginController(
            inspector: EnvironmentInspector(homeDirectory: root)
        )
        await controller.start(executableURL: executable) {}
        try await Task.sleep(for: .milliseconds(150))

        guard case let .failed(message) = controller.state else {
            return XCTFail("Expected login launch failure, got \(controller.state)")
        }
        XCTAssertTrue(message.contains("无法启动官方登录"))
        XCTAssertFalse(message.contains("退出状态"))
        XCTAssertFalse(controller.isRunning)
    }

    func testTunnelListParserAcceptsCurrentJSONShape() throws {
        let json = """
        [
          {
            "id": "sample-tunnel-id",
            "name": "dev",
            "created_at": "2026-09-03T01:02:03.123456Z",
            "deleted_at": "0001-01-01T00:00:00Z",
            "connections": [{"colo_name":"SJC"}, {"colo_name":"LAX"}],
            "future_field": true
          }
        ]
        """

        let tunnels = try TunnelListParser().parse(json)
        XCTAssertEqual(tunnels.count, 1)
        XCTAssertEqual(tunnels[0].name, "dev")
        XCTAssertEqual(tunnels[0].connectionCount, 2)
        XCTAssertNotNil(tunnels[0].createdAt)
        XCTAssertNil(tunnels[0].deletedAt)
    }

    func testTunnelListParserNormalizesDeletionTimestampVariants() throws {
        let json = """
        [
          {"id":"null", "name":"null", "deleted_at":null},
          {"id":"empty", "name":"empty", "deleted_at":""},
          {"id":"zero", "name":"zero", "deleted_at":"0001-01-01T00:00:00Z"},
          {"id":"fractional", "name":"fractional", "deleted_at":"0001-01-01T00:00:00.000000000Z"},
          {"id":"deleted", "name":"deleted", "deleted_at":"2026-09-04T07:46:09.123456Z"}
        ]
        """

        let tunnels = try TunnelListParser().parse(json)

        XCTAssertEqual(tunnels.count, 5)
        XCTAssertTrue(tunnels.prefix(4).allSatisfy { $0.deletedAt == nil })
        XCTAssertNotNil(tunnels.last?.deletedAt)
    }

    func testTunnelSelectionRecognizesIDAndNameAsTheSameTunnel() {
        let tunnel = CloudflaredTunnel(
            id: "Production-ID",
            name: "production",
            createdAt: nil,
            deletedAt: nil,
            connectionCount: 0
        )

        XCTAssertTrue(tunnel.matchesSelection("production-id"))
        XCTAssertTrue(tunnel.matchesSelection(" Production "))
        XCTAssertFalse(tunnel.matchesSelection("development"))
    }

    @MainActor
    func testConfiguredTunnelWinsOverDevForEveryControlSurface() {
        let tunnels = [
            CloudflaredTunnel(
                id: "dev-id",
                name: "dev",
                createdAt: nil,
                deletedAt: nil,
                connectionCount: 0
            ),
            CloudflaredTunnel(
                id: "production-id",
                name: "production",
                createdAt: nil,
                deletedAt: nil,
                connectionCount: 0
            )
        ]

        XCTAssertEqual(
            AppModel.resolvePreferredTunnelName(
                configuredTunnel: "production-id",
                tunnels: tunnels
            ),
            "production"
        )
        XCTAssertNil(
            AppModel.resolvePreferredTunnelName(
                configuredTunnel: nil,
                tunnels: tunnels
            )
        )
        XCTAssertEqual(
            AppModel.resolvePreferredTunnelName(
                configuredTunnel: nil,
                credentialsFile: "$HOME/.cloudflared/production-id.json",
                tunnels: tunnels
            ),
            "production"
        )
    }

    @MainActor
    func testPreferredTunnelSelectionExcludesDeletedTunnels() throws {
        let deletedAt = try XCTUnwrap(
            ISO8601DateFormatter().date(from: "2026-09-04T07:46:09Z")
        )
        let tunnels = [
            CloudflaredTunnel(
                id: "first-id",
                name: "first",
                createdAt: nil,
                deletedAt: deletedAt,
                connectionCount: 0
            ),
            CloudflaredTunnel(
                id: "dev-id",
                name: "dev",
                createdAt: nil,
                deletedAt: deletedAt,
                connectionCount: 0
            ),
            CloudflaredTunnel(
                id: "production-id",
                name: "production",
                createdAt: nil,
                deletedAt: nil,
                connectionCount: 0
            )
        ]

        XCTAssertNil(
            AppModel.resolvePreferredTunnelName(
                configuredTunnel: "dev-id",
                tunnels: tunnels
            )
        )
        XCTAssertNil(
            AppModel.resolvePreferredTunnelName(
                configuredTunnel: nil,
                tunnels: tunnels
            )
        )
        XCTAssertNil(
            AppModel.resolvePreferredTunnelName(
                configuredTunnel: nil,
                tunnels: Array(tunnels.prefix(2))
            )
        )

        let parsed = try TunnelListParser().parse(
            """
            [{"id":"dev-id","name":"dev","deleted_at":"0001-01-01T00:00:00.000000000Z"}]
            """
        )
        XCTAssertNil(
            AppModel.resolvePreferredTunnelName(configuredTunnel: nil, tunnels: parsed)
        )
        XCTAssertEqual(
            AppModel.resolvePreferredTunnelName(
                configuredTunnel: nil,
                credentialsFile: "~/.cloudflared/dev-id.json",
                tunnels: parsed
            ),
            "dev"
        )
    }

    func testVersionAndInstallSourceDetection() {
        XCTAssertEqual(
            CloudflaredExecutableDetector.parseVersion("cloudflared version 2026.8.3 (built 2026-08-31)"),
            "2026.8.3"
        )
        XCTAssertEqual(
            CloudflaredExecutableDetector.source(for: URL(fileURLWithPath: "/opt/homebrew/bin/cloudflared")),
            .homebrew
        )
    }

    func testSensitiveLogRedaction() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fakeJWT = "eyJabcdefghijkl" + ".abcdefghijkl" + ".abcdefghijkl"
        let input = "Authorization: Bearer secret-value token=abc123 \(fakeJWT) \(home)/.cloudflared/secret.json"
        let result = SensitiveLogRedactor().redact(input)

        XCTAssertFalse(result.contains("secret-value"))
        XCTAssertFalse(result.contains("abc123"))
        XCTAssertFalse(result.contains("eyJabcdefghijkl"))
        XCTAssertFalse(result.contains(home))
        XCTAssertTrue(result.contains("<已隐藏>"))
    }

    func testSensitiveLogRedactionHidesUserInfoInURLs() {
        let input = "Connecting https://user:password@example.com/path Authorization: Bearer keep-looking"
        let result = SensitiveLogRedactor().redact(input)

        XCTAssertFalse(result.contains("user:password"))
        XCTAssertFalse(result.contains("password@example.com"))
        XCTAssertTrue(result.contains("https://<已隐藏>@example.com/path"), result)
    }

    func testSensitiveLogRedactionHandlesStructuredAndQuotedSecrets() {
        let input = #"""
        {"token":"json secret","authorization":"Bearer json-secret","headers":{"cookie":["session=abc","csrf=def"]}}
        level=debug tunnel_token="log fmt secret" api_token=bare-secret keep=yes
        Authorization: Bearer "quoted secret value"
        Cookie: session=header-secret; csrf=header-csrf
        https://example.test/?access_token=query-secret&safe=kept
        cloudflared --token 'command secret'
        """#

        let result = SensitiveLogRedactor().redact(input)

        for secret in [
            "json secret",
            "json-secret",
            "session=abc",
            "csrf=def",
            "log fmt secret",
            "bare-secret",
            "quoted secret value",
            "header-secret",
            "header-csrf",
            "query-secret",
            "command secret"
        ] {
            XCTAssertFalse(result.contains(secret), "Leaked \(secret): \(result)")
        }
        XCTAssertTrue(result.contains("keep=yes"), result)
        XCTAssertTrue(result.contains("safe=kept"), result)
        XCTAssertTrue(result.contains("<已隐藏>"), result)
    }

    func testDNSRouteBuildsAnArgumentPlan() {
        let plan = DNSRoutePlan(tunnelName: "dev", hostname: "preview.example.com")
        XCTAssertEqual(
            plan.arguments,
            ["tunnel", "route", "dns", "--overwrite-dns=false", "dev", "preview.example.com"]
        )
        XCTAssertEqual(
            plan.displayCommand,
            "cloudflared tunnel route dns --overwrite-dns=false dev preview.example.com"
        )
    }

    func testDNSRouteExecutesTheExactArgumentArray() async throws {
        let runner = DNSRouteRecordingRunner()
        let installation = CloudflaredInstallation(
            executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            version: "test",
            source: .custom
        )
        let plan = DNSRoutePlan(tunnelName: "demo", hostname: "preview.example.com")
        let client = CloudflaredClient(installation: installation, runner: runner)

        let output = try await client.routeDNS(plan)
        let recordedArguments = await runner.recordedArguments()

        XCTAssertEqual(output, "DNS route configured")
        XCTAssertEqual(
            recordedArguments,
            [["tunnel", "route", "dns", "--overwrite-dns=false", "demo", "preview.example.com"]]
        )
    }

    func testCloudflaredRunnerRemovesHiddenControlEnvironment() async throws {
        let runner = CloudflaredCommandRunner(baseEnvironment: [
            "HOME": "/tmp/example-home",
            "HTTPS_PROXY": "http://127.0.0.1:8080",
            "TUNNEL_FORCE_PROVISIONING_DNS": "true",
            "TUNNEL_ORIGIN_CERT": "/tmp/other-account.pem",
            "TUNNEL_TOKEN": "secret-token",
            "CF_API_TOKEN": "secret-api-token",
            "CLOUDFLARED_EXPERIMENT": "enabled",
            "DYLD_INSERT_LIBRARIES": "/tmp/example.dylib",
            "LD_PRELOAD": "/tmp/example.so"
        ])

        let result = try await runner.run(executableURL: URL(fileURLWithPath: "/usr/bin/env"), arguments: [])
        let output = try result.requireSuccess().standardOutput

        XCTAssertTrue(output.contains("HOME=/tmp/example-home"))
        XCTAssertTrue(output.contains("HTTPS_PROXY=http://127.0.0.1:8080"))
        XCTAssertFalse(output.contains("TUNNEL_"))
        XCTAssertFalse(output.contains("CF_API_TOKEN"))
        XCTAssertFalse(output.contains("CLOUDFLARED_"))
        XCTAssertFalse(output.contains("DYLD_INSERT_LIBRARIES"))
        XCTAssertFalse(output.contains("LD_PRELOAD"))
    }

    func testProcessLifetimeSupervisorParsesWatchdogArguments() {
        let launch = ProcessLifetimeSupervisor.parseArguments(
            ["--parent-pid", "42", "--", "/usr/local/bin/cloudflared", "tunnel", "--no-autoupdate", "run", "dev"],
            fallbackParentPID: 7
        )

        XCTAssertEqual(launch?.parentPID, 42)
        XCTAssertEqual(launch?.executablePath, "/usr/local/bin/cloudflared")
        XCTAssertEqual(launch?.arguments, ["tunnel", "--no-autoupdate", "run", "dev"])
        XCTAssertNil(ProcessLifetimeSupervisor.parseArguments(["--parent-pid"], fallbackParentPID: 1))
        XCTAssertNil(ProcessLifetimeSupervisor.parseArguments(["--"], fallbackParentPID: 1))

        let parsedWithStatus = ProcessLifetimeSupervisor.parseArguments(
            [
                "--parent-pid", "9",
                "--status-file", "/tmp/watchdog.status",
                "--",
                "/usr/local/bin/cloudflared",
                "tunnel", "run", "dev"
            ],
            fallbackParentPID: 1
        )
        XCTAssertEqual(parsedWithStatus?.parentPID, 9)
        XCTAssertEqual(parsedWithStatus?.statusFilePath, "/tmp/watchdog.status")
        XCTAssertEqual(parsedWithStatus?.executablePath, "/usr/local/bin/cloudflared")

        let wrapped = ProcessLifetimeSupervisor.wrapIfNeeded(
            executableURL: URL(fileURLWithPath: "/usr/local/bin/cloudflared"),
            arguments: ["tunnel", "run", "dev"],
            environment: ["HOME": "/tmp/example-home"]
        )
        if ProcessLifetimeSupervisor.canSuperviseCurrentApp {
            XCTAssertEqual(wrapped.executableURL, Bundle.main.executableURL)
            XCTAssertTrue(wrapped.arguments.contains(ProcessLifetimeSupervisor.marker))
            XCTAssertNotNil(wrapped.statusURL)
            if let statusURL = wrapped.statusURL {
                try? FileManager.default.removeItem(at: statusURL)
            }
        } else {
            XCTAssertEqual(wrapped.executableURL.path, "/usr/local/bin/cloudflared")
            XCTAssertEqual(wrapped.arguments, ["tunnel", "run", "dev"])
            XCTAssertNil(wrapped.statusURL)
        }
    }

    func testProcessLineAccumulatorSplitsCompleteLines() {
        var accumulator = ProcessLineAccumulator()
        XCTAssertEqual(accumulator.append(Data("hello\nwor".utf8)), ["hello"])
        XCTAssertEqual(accumulator.append(Data("ld\n".utf8)), ["world"])
        XCTAssertEqual(accumulator.finish(), [])
    }

    func testOriginServiceKindAcceptsUnixAndHTTPStatus() {
        XCTAssertEqual(OriginServiceKind.classify("unix:/tmp/example.sock"), .unix)
        XCTAssertEqual(OriginServiceKind.classify("http_status:404"), .httpStatus)
        XCTAssertEqual(OriginServiceKind.classify("not-a-url").isPublishable, false)
        if case let .http(url) = OriginServiceKind.classify("http://127.0.0.1:3000") {
            XCTAssertEqual(url.host, "127.0.0.1")
        } else {
            XCTFail("Expected an HTTP origin")
        }
    }

}

@MainActor
private final class LoginCompletionRecorder {
    var callCount = 0
}

private func makeOriginCertificate(
    zoneID: String = "zone-id",
    accountID: String? = "account-id",
    apiToken: String = "api-token"
) throws -> Data {
    var fields = ["zoneID": zoneID, "apiToken": apiToken]
    fields["accountID"] = accountID
    let payload = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
    let encoded = payload.base64EncodedString(options: .lineLength64Characters)
    return Data(
        "-----BEGIN ARGO TUNNEL TOKEN-----\n\(encoded)\n-----END ARGO TUNNEL TOKEN-----\n".utf8
    )
}

private struct DetectorStubRunner: CommandRunning {
    let validExecutablePath: String

    func run(executableURL: URL, arguments: [String]) async throws -> CommandResult {
        if executableURL.path == validExecutablePath {
            return CommandResult(
                executableURL: executableURL,
                arguments: arguments,
                terminationStatus: 0,
                standardOutput: "",
                standardError: "cloudflared version 2026.9.1"
            )
        }
        return CommandResult(
            executableURL: executableURL,
            arguments: arguments,
            terminationStatus: 0,
            standardOutput: "not cloudflared",
            standardError: ""
        )
    }
}

private actor CancellingDetectorRunner: CommandRunning {
    private var calls = 0

    func run(executableURL: URL, arguments: [String]) async throws -> CommandResult {
        calls += 1
        throw CloudflaredError.commandCancelled
    }

    func callCount() -> Int { calls }
}

private actor DNSRouteRecordingRunner: CommandRunning {
    private var arguments: [[String]] = []

    func run(executableURL: URL, arguments: [String]) async throws -> CommandResult {
        self.arguments.append(arguments)
        return CommandResult(
            executableURL: executableURL,
            arguments: arguments,
            terminationStatus: 0,
            standardOutput: "DNS route configured",
            standardError: ""
        )
    }

    func recordedArguments() -> [[String]] { arguments }
}
