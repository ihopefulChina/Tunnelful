import Darwin
import Foundation

enum EnvironmentCheckState: Equatable, Sendable {
    case ready
    case attention
    case actionRequired
    case information
}

struct EnvironmentCheckItem: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let detail: String
    let state: EnvironmentCheckState
}

struct EnvironmentReport: Equatable, Sendable {
    let items: [EnvironmentCheckItem]
    let hasCertificate: Bool
    let hasTunnelCredentials: Bool
    let needsCustomCertificate: Bool

    var blockingIssueCount: Int {
        items.filter { $0.state == .actionRequired }.count
    }

    var attentionIssueCount: Int {
        items.filter { $0.state == .attention }.count
    }

    var isReadyToRun: Bool {
        blockingIssueCount == 0 && hasTunnelCredentials
    }
}

struct EnvironmentInspector: @unchecked Sendable {
    private let fileManager: FileManager
    private let homeDirectory: URL

    init(
        fileManager: FileManager = .default,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.fileManager = fileManager
        self.homeDirectory = homeDirectory
    }

    func inspect(
        installation: CloudflaredInstallation?,
        configDocument: CloudflaredConfigDocument?,
        tunnelState: TunnelDiscoveryState,
        resolvedTunnelID: UUID? = nil,
        launchAtLoginState: LaunchAtLoginState,
        startTunnelOnLaunch: Bool,
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> EnvironmentReport {
        let explicitCertificate = configDocument?.resolvePath(configDocument?.originCertificate, home: homeDirectory)
        let candidates = explicitCertificate.map { [$0] } ?? certificateCandidates
        let customLocation = explicitCertificate.map { $0.standardizedFileURL != certificateCandidates[0].standardizedFileURL } ?? false
        let certificate = firstValidCertificate(in: candidates)
        let hasInvalidCertificate = certificate == nil && candidates.contains(where: itemExists(at:))
        let credentialsURL = resolvedCredentialsURL(for: configDocument, resolvedTunnelID: resolvedTunnelID)
        let credentials = credentialsURL.flatMap { fileSnapshot(at: $0.resolvingSymlinksInPath()) }
        let hasCredentials = credentials?.isUsable == true

        var items: [EnvironmentCheckItem] = [
            EnvironmentCheckItem(
                id: "system",
                title: "这台 Mac",
                detail: "macOS \(ProcessInfo.processInfo.operatingSystemVersionString) · \(architectureDescription)",
                state: .ready
            )
        ]

        if let installation {
            items.append(EnvironmentCheckItem(
                id: "cloudflared",
                title: "cloudflared",
                detail: "已安装 \(installation.version) · \(installation.source.rawValue)",
                state: .ready
            ))
        } else {
            items.append(EnvironmentCheckItem(
                id: "cloudflared",
                title: "cloudflared",
                detail: "尚未找到可用的 cloudflared，可通过 Homebrew 安装或手动选择。",
                state: .actionRequired
            ))
        }

        let brewURLs = [
            URL(fileURLWithPath: "/opt/homebrew/bin/brew"),
            URL(fileURLWithPath: "/usr/local/bin/brew")
        ]
        let hasHomebrew = brewURLs.contains { fileManager.isExecutableFile(atPath: $0.path) }
        items.append(EnvironmentCheckItem(
            id: "homebrew",
            title: "Homebrew",
            detail: hasHomebrew ? "已就绪，可用来安装和更新 cloudflared。" : "未检测到；也可以使用 Cloudflare 官方安装包。",
            state: hasHomebrew ? .ready : .information
        ))

        if let configDocument, let sourceURL = configDocument.sourceURL {
            let readable = fileManager.isReadableFile(atPath: sourceURL.path)
            items.append(EnvironmentCheckItem(
                id: "configuration",
                title: "配置文件",
                detail: readable ? "已导入并可读取。" : "文件已选择，但当前不可读取。",
                state: readable ? .ready : .actionRequired
            ))
        } else {
            items.append(EnvironmentCheckItem(
                id: "configuration",
                title: "配置文件",
                detail: "尚未导入 config.yml 或 config.yaml。",
                state: .actionRequired
            ))
        }

        if credentialsURL != nil {
            if let credentials, credentials.isUsable {
                items.append(EnvironmentCheckItem(
                    id: "tunnel-credentials",
                    title: "Tunnel 凭据",
                    detail: credentials.permissionsArePrivate
                        ? "凭据文件存在且权限受限，可以运行对应 Tunnel。"
                        : "凭据文件存在，但其他本地用户也可能读取；建议检查文件权限。",
                    state: credentials.permissionsArePrivate ? .ready : .attention
                ))
            } else {
                items.append(EnvironmentCheckItem(
                    id: "tunnel-credentials",
                    title: "Tunnel 凭据",
                    detail: "配置引用的凭据文件不存在、为空或不可读取。",
                    state: .actionRequired
                ))
            }
        } else {
            items.append(EnvironmentCheckItem(
                id: "tunnel-credentials",
                title: "Tunnel 凭据",
                detail: "未在默认目录找到对应的 Tunnel 凭据。请检查 Tunnel UUID 或设置 credentials-file。",
                state: .actionRequired
            ))
        }

        if let certificate {
            items.append(EnvironmentCheckItem(
                id: "account-certificate",
                title: "Cloudflare 账户凭据",
                detail: certificate.permissionsArePrivate
                    ? "已发现 cert.pem；仅在创建 Tunnel、查看账户列表或配置 DNS 时使用。"
                    : "已发现 cert.pem，但文件权限可能过宽；请先检查后再执行账户操作。",
                state: certificate.permissionsArePrivate ? .ready : .attention
            ))
        } else if customLocation {
            items.append(EnvironmentCheckItem(
                id: "account-certificate", title: "Cloudflare 账户凭据",
                detail: "配置指定的 origincert 缺失或无效。请检查此账户的证书路径后重新检查。", state: .attention
            ))
        } else if hasInvalidCertificate {
            items.append(EnvironmentCheckItem(
                id: "account-certificate",
                title: "Cloudflare 账户凭据",
                detail: "已发现无效或不可读取的 cert.pem。重新登录时会先备份它，再由官方 cloudflared 创建新凭据。",
                state: .attention
            ))
        } else {
            items.append(EnvironmentCheckItem(
                id: "account-certificate",
                title: "Cloudflare 账户凭据",
                detail: hasCredentials
                    ? "未发现 cert.pem；仍可运行已有 Tunnel，但创建 Tunnel、查看账户列表和配置 DNS 需要登录。"
                    : "尚未登录；通过官方 cloudflared 登录后才能执行账户与 DNS 操作。",
                state: hasCredentials ? .information : .attention
            ))
        }

        items.append(accountVerificationItem(for: tunnelState))

        let launchDetail: String
        let launchState: EnvironmentCheckState
        switch launchAtLoginState {
        case .enabled:
            launchDetail = startTunnelOnLaunch
                ? "登录 Mac 后打开应用，并在条件完整时启动当前 Tunnel。"
                : "登录 Mac 后只打开应用，不会自动启动 Tunnel。"
            launchState = .ready
        case .requiresApproval:
            launchDetail = "已请求开机启动，请在系统设置的“登录项”中允许。"
            launchState = .attention
        case .disabled:
            launchDetail = startTunnelOnLaunch
                ? "打开应用时会自动启动 Tunnel，但应用不会随 Mac 登录自动打开。"
                : "未启用；可在设置中分别开启应用与 Tunnel 的自动启动。"
            launchState = .information
        case .unavailable:
            launchDetail = launchAtLoginState.guidance
                ?? "当前运行位置无法注册登录项。请将 Tunnelful 移到“应用程序”文件夹后重试。"
            launchState = .attention
        }
        items.append(EnvironmentCheckItem(
            id: "startup",
            title: "自动启动",
            detail: launchDetail,
            state: launchState
        ))

        let proxyKeys = CloudflaredProcessEnvironment.proxyKeys.filter { processEnvironment[$0] != nil }
        if !proxyKeys.isEmpty {
            items.append(EnvironmentCheckItem(
                id: "proxy",
                title: "代理环境变量",
                detail: "检测到 \(proxyKeys.sorted().joined(separator: "、"))。cloudflared 会继承这些变量；账户与 DNS 请求可能经过该代理。",
                state: .information
            ))
        }

        return EnvironmentReport(
            items: items,
            hasCertificate: certificate != nil,
            hasTunnelCredentials: hasCredentials,
            needsCustomCertificate: certificate == nil && customLocation
        )
    }

    func hasUsableCertificate() -> Bool {
        firstValidCertificate(in: certificateCandidates) != nil
    }

    /// Moves an invalid user certificate out of cloudflared's login path so the
    /// official CLI can create a replacement. Callers must obtain user consent
    /// before invoking this recovery operation.
    func backupInvalidUserCertificateIfNeeded() throws -> URL? {
        let certificateURL = certificateCandidates[0]
        let symbolicLinkDestination = try? fileManager.destinationOfSymbolicLink(
            atPath: certificateURL.path
        )
        let attributes = try? fileManager.attributesOfItem(atPath: certificateURL.path)
        let fileType = attributes?[.type] as? FileAttributeType
        guard symbolicLinkDestination != nil || fileType != nil else {
            return nil
        }
        guard certificateSnapshot(at: certificateURL) == nil else { return nil }
        guard symbolicLinkDestination != nil || fileType == .typeRegular else {
            throw CocoaError(.fileWriteInvalidFileName)
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let stamp = formatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let parent = certificateURL.deletingLastPathComponent()
        var backupURL = parent.appendingPathComponent("cert.pem.invalid.\(stamp).bak")
        if itemExists(at: backupURL) {
            backupURL = parent.appendingPathComponent(
                "cert.pem.invalid.\(stamp).\(UUID().uuidString.prefix(8)).bak"
            )
        }

        try fileManager.moveItem(at: certificateURL, to: backupURL)
        return backupURL
    }

    private var certificateCandidates: [URL] { Self.certificateCandidates(home: homeDirectory) }

    static func certificateCandidates(home homeDirectory: URL) -> [URL] {
        [
            homeDirectory.appendingPathComponent(".cloudflared/cert.pem"),
            homeDirectory.appendingPathComponent(".cloudflare-warp/cert.pem"),
            homeDirectory.appendingPathComponent("cloudflare-warp/cert.pem"),
            URL(fileURLWithPath: "/etc/cloudflared/cert.pem"),
            URL(fileURLWithPath: "/usr/local/etc/cloudflared/cert.pem")
        ]
    }

    private func accountVerificationItem(for state: TunnelDiscoveryState) -> EnvironmentCheckItem {
        switch state {
        case .notChecked:
            return EnvironmentCheckItem(
                id: "account-verification",
                title: "账户连接",
                detail: "尚未向 Cloudflare 请求 Tunnel 列表。",
                state: .information
            )
        case .loading:
            return EnvironmentCheckItem(
                id: "account-verification",
                title: "账户连接",
                detail: "正在通过官方 cloudflared 验证账户连接…",
                state: .information
            )
        case let .loaded(count):
            return EnvironmentCheckItem(
                id: "account-verification",
                title: "账户连接",
                detail: count == 0 ? "账户连接有效，当前没有 Tunnel。" : "账户连接有效，已发现 \(count) 个 Tunnel。",
                state: .ready
            )
        case let .failed(message):
            return EnvironmentCheckItem(
                id: "account-verification",
                title: "账户连接",
                detail: message,
                state: .attention
            )
        }
    }

    private func resolvedCredentialsURL(for document: CloudflaredConfigDocument?, resolvedTunnelID: UUID?) -> URL? {
        guard let document else { return nil }
        if let explicit = document.resolvePath(document.credentialsFile, home: homeDirectory) { return explicit }
        guard let tunnel = document.tunnel.flatMap(UUID.init(uuidString:)) ?? resolvedTunnelID else { return nil }
        var directories: [URL] = []
        if let certificate = document.resolvePath(document.originCertificate, home: homeDirectory),
           Self.existingFile(at: certificate, using: fileManager) {
            directories.append(certificate.deletingLastPathComponent())
        }
        directories += certificateCandidates.map { $0.deletingLastPathComponent() }
        return directories.map { $0.appendingPathComponent(tunnel.uuidString.lowercased() + ".json") }
            .first { Self.existingFile(at: $0, using: fileManager) }
    }

    private func firstValidCertificate(in urls: [URL]) -> FileSnapshot? {
        for url in urls {
            let resolvedURL = url.resolvingSymlinksInPath()
            guard let attributes = try? fileManager.attributesOfItem(atPath: resolvedURL.path),
                  attributes[.type] as? FileAttributeType == .typeRegular else {
                continue
            }
            // cloudflared selects the first existing certificate candidate, so
            // an invalid earlier file must not be masked by a valid later one.
            return certificateSnapshot(at: url)
        }
        return nil
    }

    private func certificateSnapshot(at url: URL) -> FileSnapshot? {
        let resolvedURL = url.resolvingSymlinksInPath()
        guard let snapshot = fileSnapshot(at: resolvedURL),
              snapshot.isUsable,
              snapshot.byteCount <= 1_048_576,
              let data = try? Data(contentsOf: resolvedURL, options: .mappedIfSafe),
              Self.isValidOriginCertificate(data) else {
            return nil
        }
        return snapshot
    }

    private static func isValidOriginCertificate(_ data: Data) -> Bool {
        guard let contents = String(data: data, encoding: .utf8) else { return false }
        var blockType: String?
        var encoded = ""
        var readingHeaders = false
        var foundToken = false

        for line in contents.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var marker = line
            while marker.last == " " || marker.last == "\t" { marker.removeLast() }
            if marker.hasPrefix("-----BEGIN "), marker.hasSuffix("-----"), marker.count > 16 {
                blockType = String(marker.dropFirst(11).dropLast(5))
                encoded = ""
                readingHeaders = true
                continue
            }
            guard let type = blockType else { continue }
            if marker == "-----END \(type)-----" {
                blockType = nil
                guard let payload = Data(base64Encoded: encoded) else { continue }
                switch type {
                case "CERTIFICATE", "PRIVATE KEY":
                    continue
                case "ARGO TUNNEL TOKEN":
                    guard !foundToken, hasAccountToken(payload) else { return false }
                    foundToken = true
                default:
                    return false
                }
            } else if readingHeaders && line.contains(":") {
                continue
            } else {
                readingHeaders = false
                encoded.append(contentsOf: line.filter { $0 != " " && $0 != "\t" })
            }
        }
        return foundToken
    }

    private static func hasAccountToken(_ payload: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return false }
        var fields: [String: String] = [:]
        for (key, value) in object {
            let name = key.lowercased()
            guard ["accountid", "zoneid", "apitoken", "endpoint"].contains(name), !(value is NSNull) else { continue }
            guard let text = value as? String else { return false }
            fields[name] = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ["accountid", "zoneid", "apitoken"].allSatisfy { fields[$0]?.isEmpty == false }
    }

    static func existingFile(at url: URL, using fileManager: FileManager = .default) -> Bool {
        var directory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &directory) && !directory.boolValue
    }

    private func itemExists(at url: URL) -> Bool {
        (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil
            || (try? fileManager.attributesOfItem(atPath: url.path)) != nil
    }

    private func fileSnapshot(at url: URL) -> FileSnapshot? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let fileType = attributes[.type] as? FileAttributeType,
              fileType == .typeRegular else {
            return nil
        }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        return FileSnapshot(
            isReadable: fileManager.isReadableFile(atPath: url.path),
            byteCount: size,
            permissions: permissions
        )
    }

    private var architectureDescription: String {
#if arch(arm64)
        return "Apple Silicon（arm64）"
#elseif arch(x86_64)
        if isRunningUnderRosetta {
            return "Apple Silicon（Rosetta）"
        }
        return "Intel（x86_64）"
#else
        return "未知架构"
#endif
    }

    private var isRunningUnderRosetta: Bool {
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 && translated == 1
    }
}

private struct FileSnapshot: Equatable {
    let isReadable: Bool
    let byteCount: UInt64
    let permissions: UInt16

    var isUsable: Bool {
        isReadable && byteCount > 0
    }

    var permissionsArePrivate: Bool {
        permissions & 0o077 == 0
    }
}
