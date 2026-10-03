import SwiftUI

enum AppSection: String, CaseIterable, Identifiable {
    case overview = "概览"
    case tunnels = "Tunnel"
    case publish = "发布服务"
    case configuration = "Ingress 配置"
    case environment = "环境检查"
    case logs = "日志"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .tunnels: return "point.3.connected.trianglepath.dotted"
        case .publish: return "arrow.up.forward.app"
        case .configuration: return "slider.horizontal.3"
        case .environment: return "checklist.checked"
        case .logs: return "text.alignleft"
        }
    }

    var subtitle: String {
        switch self {
        case .overview: return "本地进程、Cloudflare Edge 与源站"
        case .tunnels: return "官方 CLI 返回的命名 Tunnel"
        case .publish: return "保存 Ingress 后确认 DNS，必要时重启 Tunnel"
        case .configuration: return "编辑 hostname、path 与 service；新域名保存后确认 DNS"
        case .environment: return "Tunnel 凭据只查元数据，证书仅本机校验"
        case .logs: return "已脱敏的进程输出"
        }
    }
}

private enum SidebarGroup: String, CaseIterable, Identifiable {
    case status = "状态"
    case configuration = "配置"
    case diagnostics = "诊断"

    var id: Self { self }

    var sections: [AppSection] {
        switch self {
        case .status: return [.overview, .tunnels]
        case .configuration: return [.publish, .configuration]
        case .diagnostics: return [.environment, .logs]
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var selection: AppSection? = .overview

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(SidebarGroup.allCases) { group in
                    Section(group.rawValue) {
                        ForEach(group.sections) { section in
                            Label(section.rawValue, systemImage: section.symbol)
                                .tag(section)
                                .help(section.subtitle)
                                .accessibilityLabel(section.rawValue)
                                .accessibilityHint(section.subtitle)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 188, ideal: 216, max: 260)
        } detail: {
            NavigationStack {
                detailView
                    .navigationTitle((selection ?? .overview).rawValue)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .configureMainWindowAppearance()
        .preferredColorScheme(model.appearance.colorScheme)
        .onChange(of: model.requestedSection) { _, section in
            consumeRequestedSection(section)
        }
        .onAppear {
            TunnelfulWindowActions.openMainWindow = {
                model.openMainWindow(openWindow: openWindow)
            }
            if AppLaunchContext.suppressMainWindow {
                AppLaunchContext.hidePresentedAppWindows()
                return
            }
            ApplicationActivation.showSystemMenu()
            consumeRequestedSection(model.requestedSection)
        }
        .onReceive(NotificationCenter.default.publisher(for: .tunnelfulOpenMainWindow)) { _ in
            model.openMainWindow(openWindow: openWindow)
        }
        .presentModelAlerts(from: model)
    }

    @ViewBuilder
    private var detailView: some View {
        switch selection ?? .overview {
        case .overview: OverviewView()
        case .tunnels: TunnelsView()
        case .publish: PublishView()
        case .configuration: ConfigurationEditorView()
        case .environment: EnvironmentView()
        case .logs: LogsView()
        }
    }

    private func consumeRequestedSection(_ section: AppSection?) {
        guard let section else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            selection = section
        }
        model.requestedSection = nil
    }
}
