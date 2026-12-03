import Foundation

struct CloudflaredInstallation: Equatable, Sendable {
    enum Source: String, Sendable {
        case homebrew = "Homebrew"
        case officialPackage = "官方安装包"
        case custom = "自定义"
    }

    let executableURL: URL
    let version: String
    let source: Source
}

struct CloudflaredTunnel: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let createdAt: Date?
    let deletedAt: Date?
    let connectionCount: Int

    var isAvailable: Bool { deletedAt == nil }

    func matchesSelection(_ value: String) -> Bool {
        let cleanValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.caseInsensitiveCompare(cleanValue) == .orderedSame ||
            name.caseInsensitiveCompare(cleanValue) == .orderedSame
    }
}

struct CommandResult: Equatable, Sendable {
    let executableURL: URL
    let arguments: [String]
    let terminationStatus: Int32
    let standardOutput: String
    let standardError: String

    var succeeded: Bool { terminationStatus == 0 }
}

enum CloudflaredError: LocalizedError, Equatable {
    case executableNotFound
    case invalidExecutable(URL)
    case processCouldNotStart(String)
    case commandCancelled
    case commandTimedOut
    case commandFailed(status: Int32, message: String)
    case invalidTunnelList(String)
    case processAlreadyRunning
    case noProcessRunning

    var errorDescription: String? {
        switch self {
        case .executableNotFound:
            return "未找到 cloudflared。请通过 Homebrew 安装，或在“设置”中选择可执行文件。"
        case let .invalidExecutable(url):
            return "所选文件不可执行：\(url.path)"
        case let .processCouldNotStart(message):
            return "cloudflared 无法启动：\(message)"
        case .commandCancelled:
            return "操作已取消。"
        case .commandTimedOut:
            return "cloudflared 响应超时，请检查网络与账户状态后重试。"
        case let .commandFailed(status, message):
            return "cloudflared 已退出，状态码为 \(status)：\(message)"
        case let .invalidTunnelList(message):
            return "隧道列表响应无效：\(message)"
        case .processAlreadyRunning:
            return "已有一个托管隧道正在运行。请先将其停止，再启动其他隧道。"
        case .noProcessRunning:
            return "当前没有托管隧道进程在运行。"
        }
    }

    var dnsRouteErrorDescription: String {
        switch self {
        case .commandTimedOut:
            return "DNS 路由请求已超时，远端结果未知且可能已生效。请先到 Cloudflare DNS 核对记录，再决定是否重试。"
        default:
            return errorDescription ?? "DNS 路由配置失败。"
        }
    }
}

enum OriginServiceKind: Equatable, Sendable {
    case http(URL)
    case unix
    case httpStatus
    case unsupported

    var isPublishable: Bool {
        switch self {
        case .http, .unix, .httpStatus: return true
        case .unsupported: return false
        }
    }

    var supportsOriginProbe: Bool {
        if case .http = self { return true }
        return false
    }

    static func classify(_ raw: String) -> OriginServiceKind {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("unix:") {
            return value.count > 5 ? .unix : .unsupported
        }
        if value.hasPrefix("http_status:") {
            let code = value.dropFirst("http_status:".count)
            return Int(code) != nil ? .httpStatus : .unsupported
        }
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return .unsupported
        }
        return .http(url)
    }
}

struct TerminationRisks: Equatable, Sendable {
    var hasUnsavedDraft: Bool
    var isRoutingDNS: Bool
    var isApplyingConfiguration: Bool

    var needsConfirmation: Bool {
        hasUnsavedDraft || isRoutingDNS || isApplyingConfiguration
    }
}

enum ManagedProcessState: Equatable, Sendable {
    case stopped
    case starting
    case running(pid: Int32)
    case failed(exitCode: Int32)

    var label: String {
        switch self {
        case .stopped: return "已停止"
        case .starting: return "启动中"
        case .running: return "运行中"
        case .failed: return "失败"
        }
    }
}

enum EdgeConnectionState: String, Equatable, Sendable {
    case unknown = "未知"
    case connecting = "连接中"
    case connected = "已连接"
    case degraded = "重连中"
    case unreachable = "无法连接"
}

enum MenuBarStatusSymbol {
    static func name(process: ManagedProcessState, edge: EdgeConnectionState) -> String {
        switch (process, edge) {
        case (.running, .connected):
            return "point.3.filled.connected.trianglepath.dotted"
        case (.running, .unreachable), (.running, .degraded), (.failed, _):
            return "exclamationmark.triangle"
        case (.starting, _), (.running, .connecting):
            return "icloud.and.arrow.up"
        case (.running, _):
            return "point.3.connected.trianglepath.dotted"
        default:
            return "circle.dotted"
        }
    }
}

enum TunnelTransportProtocol: String, CaseIterable, Identifiable, Sendable {
    case auto
    case http2
    case quic

    var id: Self { self }

    var title: String {
        switch self {
        case .auto: return "自动（先 QUIC）"
        case .http2: return "HTTP/2（TCP 7844）"
        case .quic: return "QUIC（UDP 7844）"
        }
    }

    var description: String {
        switch self {
        case .auto:
            return "先尝试 QUIC。若 UDP 被拦截，cloudflared 会自行回退到 HTTP/2，但可能要等一两分钟。"
        case .http2:
            return "跳过 QUIC，直接走 TCP。适合公司网、防火墙或运营商拦截 UDP 7844 的环境。若命令行能连而这里不能，多半是 TCP 7844 被拦，请改回自动或 QUIC。"
        case .quic:
            return "只用 QUIC。适合拦截 TCP 7844、但 UDP 7844 仍可用的网络；UDP 被拦截时不会回退到 HTTP/2。"
        }
    }
}

enum OriginReachabilityState: Equatable, Sendable {
    case notChecked
    case checking
    case reachable(statusCode: Int?)
    case unreachable(String)

    var label: String {
        switch self {
        case .notChecked: return "未检查"
        case .checking: return "检查中"
        case let .reachable(statusCode):
            return statusCode.map { "可访问（HTTP \($0)）" } ?? "可访问"
        case .unreachable: return "无法访问"
        }
    }

    var failureMessage: String? {
        guard case let .unreachable(message) = self else { return nil }
        return message
    }
}

struct OriginCheckSnapshot: Equatable, Sendable {
    let target: String
    let result: OriginHealthResult
}

struct RuntimeStatus: Equatable, Sendable {
    var process: ManagedProcessState = .stopped
    var edge: EdgeConnectionState = .unknown
    var origin: OriginReachabilityState = .notChecked
}

enum TunnelDiscoveryState: Equatable, Sendable {
    case notChecked
    case loading
    case loaded(count: Int)
    case failed(String)
}

enum LaunchAtLoginBlocker: Equatable, Sendable {
    case translocated
    case diskImage
    case notInApplications

    var guidance: String {
        switch self {
        case .translocated:
            return "macOS 正在从临时副本运行 Tunnelful。请完全退出应用，然后从“应用程序”文件夹重新打开。"
        case .diskImage:
            return "当前从安装盘运行。请把 Tunnelful 拖入“应用程序”后退出，再从“应用程序”打开。"
        case .notInApplications:
            return "当前运行位置无法注册登录项。请将 Tunnelful 移到“应用程序”文件夹后重试。"
        }
    }
}

enum LaunchAtLoginState: Equatable, Sendable {
    case disabled
    case enabled
    case requiresApproval
    case unavailable(LaunchAtLoginBlocker)

    var isRequested: Bool {
        self == .enabled || self == .requiresApproval
    }

    var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }

    var guidance: String? {
        if case let .unavailable(blocker) = self {
            return blocker.guidance
        }
        return nil
    }
}

struct LogEntry: Identifiable, Equatable, Sendable {
    enum Stream: String, Sendable {
        case standardOutput = "输出"
        case standardError = "错误"
        case app = "应用"
    }

    let id = UUID()
    let timestamp: Date
    let stream: Stream
    let message: String
}

struct ConfigurationActivationPlan: Equatable, Sendable {
    var dnsPlans: [DNSRoutePlan]
    var connectorAction: ConnectorFollowUp?

    enum ConnectorFollowUp: Equatable, Sendable {
        case restart(tunnelName: String)
        case start(tunnelName: String)
    }
}

enum ConfigurationActivationPrompt: Equatable, Sendable {
    case confirmDNS(DNSRoutePlan)
    case confirmRestart(tunnelName: String, revision: UUID)
    case confirmStart(tunnelName: String, revision: UUID)

    var title: String {
        switch self {
        case .confirmDNS:
            return "配置 Cloudflare DNS 路由？"
        case .confirmRestart:
            return "重新启动 Tunnel？"
        case .confirmStart:
            return "启动 Tunnel？"
        }
    }

    var confirmTitle: String {
        switch self {
        case .confirmDNS:
            return "确认配置 DNS 路由"
        case .confirmRestart:
            return "重新启动 Tunnel"
        case .confirmStart:
            return "启动 Tunnel"
        }
    }

    var cancelTitle: String {
        switch self {
        case .confirmDNS:
            return "稍后再说"
        case .confirmRestart:
            return "稍后自行重启"
        case .confirmStart:
            return "稍后自行启动"
        }
    }

    var message: String {
        switch self {
        case let .confirmDNS(plan):
            return "将执行 \(plan.displayCommand)。这会在你的 Cloudflare 账户中创建 DNS CNAME 记录，不会覆盖同名的已有记录。"
        case let .confirmRestart(tunnelName, _):
            return "本地 Ingress 已更新。重新启动 Tunnel “\(tunnelName)” 后，连接器才会使用保存后的路由规则。"
        case let .confirmStart(tunnelName, _):
            return "本地配置已保存。启动 Tunnel “\(tunnelName)” 后，公网才会转发到源站。"
        }
    }
}

/// Tracks configuration and credential selection without reading tunnel secrets.
struct TunnelAccountContext: Equatable, Sendable {
    private struct CredentialFile: Equatable, Sendable {
        let url: URL
        let device: UInt64?
        let inode: UInt64?
        let size: UInt64?
        let modified: Date?

        init(_ url: URL) {
            self.url = url.resolvingSymlinksInPath()
            let attributes = try? FileManager.default.attributesOfItem(atPath: self.url.path)
            device = (attributes?[.systemNumber] as? NSNumber)?.uint64Value
            inode = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
            size = (attributes?[.size] as? NSNumber)?.uint64Value
            modified = attributes?[.modificationDate] as? Date
        }
    }

    private let configurationURL: URL?
    private let certificate: CredentialFile?
    private let credentials: CredentialFile?

    func usesSameTunnelCredentials(as other: Self) -> Bool {
        credentials == other.credentials
    }

    var credentialFingerprint: String? {
        guard let credentials, let inode = credentials.inode, let device = credentials.device,
              let size = credentials.size, let modified = credentials.modified else { return nil }
        return "\(credentials.url.path)\n\(device):\(inode):\(size):\(modified.timeIntervalSinceReferenceDate.bitPattern)"
    }

    init(arguments: [String]) {
        func url(_ option: String) -> URL? {
            guard let index = arguments.firstIndex(of: option), arguments.indices.contains(index + 1) else { return nil }
            return URL(fileURLWithPath: arguments[index + 1])
        }
        configurationURL = url("--config")?.resolvingSymlinksInPath()
        let certificateURL = url("--origincert") ?? EnvironmentInspector
            .certificateCandidates(home: FileManager.default.homeDirectoryForCurrentUser)
            .first { EnvironmentInspector.existingFile(at: $0) }
        certificate = certificateURL.map(CredentialFile.init)
        credentials = url("--credentials-file").map(CredentialFile.init)
    }
}

struct DNSRoutePlan: Equatable, Sendable {
    let tunnelName: String
    let hostname: String

    var accountArguments: [String] = []
    var expectedTunnelID: UUID?
    var revision: UUID?

    var arguments: [String] {
        ["tunnel"] + accountArguments + ["route", "dns", "--overwrite-dns=false", tunnelName, hostname]
    }

    var displayCommand: String {
        (["cloudflared"] + arguments).map(Self.shellQuotedForDisplay).joined(separator: " ")
    }

    private static func shellQuotedForDisplay(_ value: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._/:="))
        if value.unicodeScalars.allSatisfy({ safe.contains($0) }) { return value }
        return "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}
