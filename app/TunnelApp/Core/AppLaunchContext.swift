import AppKit
import Darwin
import Foundation

enum AppLaunchContext {
    static let launchedAtLoginArgument = "--launched-at-login"
    /// Apple Event keyword `'lgit'`.
    static let launchedAsLogInItemKeyword: AEKeyword = 0x6C676974
    /// Apple Event keyword `'prdt'`.
    static let propDataKeyword: AEKeyword = 0x70726474
    /// Apple Event ID `'oapp'`.
    static let openApplicationEventID: AEEventID = 0x6F617070
    /// Apple Event attribute `'spid'`.
    static let senderPIDKeyword: AEKeyword = 0x73706964
    static let mainWindowIdentifier = "main"

    private static var suppressMainWindowStorage = false
    private static var isHidingPresentedWindows = false

    @MainActor
    static var suppressMainWindow: Bool { suppressMainWindowStorage }

    @MainActor
    static func evaluateCurrentLaunch(
        arguments: [String] = CommandLine.arguments,
        appleEvent: NSAppleEventDescriptor? = NSAppleEventManager.shared().currentAppleEvent,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        loginItemIsEnabled: Bool = false,
        includeUndecoratedHeuristic: Bool = false
    ) {
        if isLaunchedAtLogin(
            arguments: arguments,
            appleEvent: appleEvent,
            environment: environment,
            loginItemIsEnabled: loginItemIsEnabled,
            includeUndecoratedHeuristic: includeUndecoratedHeuristic
        ) {
            suppressMainWindowStorage = true
        }
    }

    @MainActor
    static func allowMainWindowPresentation() {
        suppressMainWindowStorage = false
    }

    static func isLaunchedAtLogin(
        arguments: [String],
        appleEvent: NSAppleEventDescriptor?,
        environment: [String: String] = [:],
        loginItemIsEnabled: Bool = false,
        includeUndecoratedHeuristic: Bool = false
    ) -> Bool {
        if arguments.contains(launchedAtLoginArgument) {
            return true
        }
        if appleEventIndicatesLoginItemLaunch(appleEvent) {
            return true
        }
        guard includeUndecoratedHeuristic else { return false }
        return isUndecoratedLoginItemLaunch(
            arguments: arguments,
            appleEvent: appleEvent,
            environment: environment,
            loginItemIsEnabled: loginItemIsEnabled
        )
    }

    static func appleEventIndicatesLoginItemLaunch(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventID == openApplicationEventID else {
            return false
        }
        if event.paramDescriptor(forKeyword: launchedAsLogInItemKeyword) != nil {
            return true
        }
        if event.paramDescriptor(forKeyword: propDataKeyword)?.enumCodeValue == launchedAsLogInItemKeyword {
            return true
        }
        if let pid = event.attributeDescriptor(forKeyword: senderPIDKeyword)?.int32Value,
           pid > 0,
           let name = processName(for: pid),
           isLoginLauncherProcessName(name) {
            return true
        }
        return false
    }

    static func isLoginLauncherProcessName(_ name: String) -> Bool {
        switch name {
        case "loginwindow", "backgroundtaskmanagementd":
            return true
        default:
            return false
        }
    }

    static func isDeveloperOrTestLaunch(
        arguments: [String],
        environment: [String: String]
    ) -> Bool {
        if environment[AppIdentity.releaseSmokeTestEnvironmentKey] == "1" {
            return true
        }
        if environment["XCTestConfigurationFilePath"] != nil {
            return true
        }
        if environment["XCTestSessionIdentifier"] != nil {
            return true
        }
        if environment["OS_ACTIVITY_DT_MODE"] != nil {
            return true
        }
        return arguments.contains("-NSDocumentRevisionsDebugMode")
    }

    @MainActor
    static func hidePresentedAppWindows() {
        guard suppressMainWindow, !isHidingPresentedWindows else { return }
        isHidingPresentedWindows = true
        defer { isHidingPresentedWindows = false }
        let application = NSApplication.shared
        for window in application.windows where isMainWindow(window) {
            window.animationBehavior = .none
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.orderOut(nil)
        }
        if application.activationPolicy() != .accessory {
            application.setActivationPolicy(.accessory)
        }
    }

    @MainActor
    static func existingMainWindow(in windows: [NSWindow]) -> NSWindow? {
        windows.first(where: { NativeWindowAppearance.isMainWindow($0) })
            ?? windows.first(where: { $0.identifier?.rawValue == mainWindowIdentifier })
            ?? windows.first(where: isMainWindow)
    }

    @MainActor
    static func isMainWindow(_ window: NSWindow) -> Bool {
        if NativeWindowAppearance.isMainWindow(window) {
            return true
        }
        if window.identifier?.rawValue == mainWindowIdentifier {
            return true
        }
        if window is NSPanel { return false }
        let className = NSStringFromClass(type(of: window))
        if className.localizedCaseInsensitiveContains("sparkle") {
            return false
        }
        guard window.canBecomeKey || window.isMiniaturized else { return false }
        guard window.styleMask.contains(.titled), window.styleMask.contains(.closable) else {
            return false
        }
        let title = window.title
        return title.isEmpty || title == AppIdentity.displayName
    }

    private static func isUndecoratedLoginItemLaunch(
        arguments: [String],
        appleEvent: NSAppleEventDescriptor?,
        environment: [String: String],
        loginItemIsEnabled: Bool
    ) -> Bool {
        guard loginItemIsEnabled, appleEvent == nil else { return false }
        guard !isDeveloperOrTestLaunch(arguments: arguments, environment: environment) else {
            return false
        }
        return true
    }

    private static func processName(for pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 1_024)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }
}
