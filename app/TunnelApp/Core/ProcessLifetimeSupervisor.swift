import Darwin
import Foundation

struct SupervisedProcessLaunch: Equatable, Sendable {
    var parentPID: pid_t
    var executablePath: String
    var arguments: [String]
    var statusFilePath: String?
}

struct SupervisedProcessInvocation: Equatable, Sendable {
    var executableURL: URL
    var arguments: [String]
    var environment: [String: String]
    var statusURL: URL?
}

enum WatchdogChildStatus: Equatable, Sendable {
    case started
    case failed(String)
}

enum ProcessLifetimeSupervisor {
    static let marker = "--tunnelful-supervise-child"
    static let childCouldNotStartExitCode: Int32 = 75
    private static let parentFlag = "--parent-pid"
    private static let statusFileFlag = "--status-file"
    private static let terminationGracePeriod: TimeInterval = 5

    static var canSuperviseCurrentApp: Bool {
        Bundle.main.bundleIdentifier == AppIdentity.bundleIdentifier
            && Bundle.main.executableURL != nil
    }

    static func takeOverIfRequested() {
        let arguments = CommandLine.arguments
        guard let markerIndex = arguments.firstIndex(of: marker) else { return }
        let payload = Array(arguments[(markerIndex + 1)...])
        guard let launch = parseArguments(payload, fallbackParentPID: getppid()) else {
            FileHandle.standardError.write(Data("Tunnelful 看门狗参数无效。\n".utf8))
            exit(2)
        }
        exit(supervise(launch))
    }

    static func wrapIfNeeded(
        executableURL: URL,
        arguments: [String],
        environment: [String: String]
    ) -> SupervisedProcessInvocation {
        guard canSuperviseCurrentApp, let supervisor = Bundle.main.executableURL else {
            return SupervisedProcessInvocation(
                executableURL: executableURL,
                arguments: arguments,
                environment: environment,
                statusURL: nil
            )
        }
        let statusURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tunnelful-watchdog-\(UUID().uuidString).status")
        let wrapped = [
            marker,
            parentFlag, String(getpid()),
            statusFileFlag, statusURL.path,
            "--",
            executableURL.path
        ] + arguments
        return SupervisedProcessInvocation(
            executableURL: supervisor,
            arguments: wrapped,
            environment: environment,
            statusURL: statusURL
        )
    }

    static func parseArguments(
        _ arguments: [String],
        fallbackParentPID: pid_t
    ) -> SupervisedProcessLaunch? {
        var parentPID = fallbackParentPID
        var statusFilePath: String?
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let item = arguments[index]
            if item == parentFlag {
                let valueIndex = arguments.index(after: index)
                guard valueIndex < arguments.endIndex, let parsed = pid_t(arguments[valueIndex]) else {
                    return nil
                }
                parentPID = parsed
                index = arguments.index(after: valueIndex)
                continue
            }
            if item == statusFileFlag {
                let valueIndex = arguments.index(after: index)
                guard valueIndex < arguments.endIndex, !arguments[valueIndex].isEmpty else {
                    return nil
                }
                statusFilePath = arguments[valueIndex]
                index = arguments.index(after: valueIndex)
                continue
            }
            if item == "--" {
                index = arguments.index(after: index)
                break
            }
            break
        }
        guard parentPID > 0, index < arguments.endIndex else { return nil }
        let executablePath = arguments[index]
        guard !executablePath.isEmpty else { return nil }
        let childArguments = Array(arguments[arguments.index(after: index)...])
        return SupervisedProcessLaunch(
            parentPID: parentPID,
            executablePath: executablePath,
            arguments: childArguments,
            statusFilePath: statusFilePath
        )
    }

    /// Ends the watchdog and the process group it leads.
    ///
    /// The bundled watchdog and its connector share a dedicated process group.
    /// Direct launches outside the application only signal the owned process.
    static func killSupervisedProcessTree(_ pid: pid_t) {
        if canSuperviseCurrentApp {
            _ = kill(-pid, SIGKILL)
        }
        _ = kill(pid, SIGKILL)
    }

    static func waitForChildStatus(
        at url: URL,
        timeout: TimeInterval = 2
    ) async -> WatchdogChildStatus {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: readChildStatus(at: url, timeout: timeout))
            }
        }
    }

    private static func readChildStatus(
        at url: URL,
        timeout: TimeInterval
    ) -> WatchdogChildStatus {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if line == "ok" {
                    return .started
                }
                if line.hasPrefix("fail") {
                    let message = line.dropFirst(4).trimmingCharacters(in: CharacterSet(charactersIn: ": "))
                    return .failed(message.isEmpty ? "看门狗无法启动子进程。" : String(message))
                }
            }
            usleep(10_000)
        }
        return .failed("看门狗在时限内没有报告子进程是否启动。")
    }

    private static func supervise(_ launch: SupervisedProcessLaunch) -> Int32 {
        // Foundation.Process creates a separate process group on macOS. Spawn the
        // connector in our group so the GUI can terminate both with one signal.
        guard setsid() >= 0 || getpgrp() == getpid() || setpgid(0, 0) == 0 else {
            _ = writeStatus("fail:无法创建独立进程组。", to: launch.statusFilePath)
            return childCouldNotStartExitCode
        }
        let events = kqueue()
        guard events >= 0 else {
            _ = writeStatus("fail:无法创建进程监控队列。", to: launch.statusFilePath)
            return childCouldNotStartExitCode
        }
        defer { close(events) }
        _ = fcntl(events, F_SETFD, FD_CLOEXEC)

        func observe(_ ident: UInt, _ filter: Int32, flags: UInt32 = 0) -> Bool {
            var change = kevent64_s()
            change.ident = UInt64(ident)
            change.filter = Int16(filter)
            change.flags = UInt16(EV_ADD)
            change.fflags = flags
            return kevent64(events, &change, 1, nil, 0, 0, nil) == 0
        }

        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        guard observe(UInt(SIGTERM), EVFILT_SIGNAL), observe(UInt(SIGINT), EVFILT_SIGNAL) else {
            _ = writeStatus("fail:无法监听进程终止信号。", to: launch.statusFilePath)
            return childCouldNotStartExitCode
        }
        guard observe(UInt(launch.parentPID), EVFILT_PROC, flags: NOTE_EXIT) else {
            _ = writeStatus("fail:无法监控启动此任务的应用，已取消启动。", to: launch.statusFilePath)
            return childCouldNotStartExitCode
        }
        var childPID: pid_t = 0
        let arguments = ([launch.executablePath] + launch.arguments).map { strdup($0) } + [nil]
        let environment = CloudflaredProcessEnvironment.sanitized().map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            arguments.forEach { free($0) }
            environment.forEach { free($0) }
        }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            _ = writeStatus("fail:无法初始化子进程属性。", to: launch.statusFilePath)
            return childCouldNotStartExitCode
        }
        defer { posix_spawnattr_destroy(&attributes) }
        var defaults = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGTERM)
        sigaddset(&defaults, SIGINT)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF))
        let result = posix_spawn(&childPID, launch.executablePath, nil, &attributes, arguments, environment)
        guard result == 0 else {
            _ = writeStatus("fail:\(String(cString: strerror(result)))", to: launch.statusFilePath)
            return childCouldNotStartExitCode
        }

        var status: Int32 = 0
        func reap(_ options: Int32) -> pid_t {
            var result: pid_t
            repeat { result = waitpid(childPID, &status, options) } while result < 0 && errno == EINTR
            return result
        }
        let watchesChild = observe(UInt(childPID), EVFILT_PROC, flags: NOTE_EXIT)
        let reportedStart = writeStatus("ok", to: launch.statusFilePath)
        if !reportedStart { kill(childPID, SIGKILL) }
        var stopDeadline: UInt64?
        func requestStop() {
            guard stopDeadline == nil else { return }
            stopDeadline = DispatchTime.now().uptimeNanoseconds + UInt64(terminationGracePeriod * 1_000_000_000)
            kill(0, SIGTERM)
        }
        while reap(WNOHANG) == 0 {
            guard watchesChild else {
                // A short-lived child may already be exiting during registration.
                kill(childPID, SIGKILL)
                _ = reap(0)
                break
            }
            var event = kevent64_s()
            let count: Int32
            if let stopDeadline {
                let now = DispatchTime.now().uptimeNanoseconds
                let remaining = stopDeadline > now ? stopDeadline - now : 0
                var timeout = timespec(tv_sec: Int(remaining / 1_000_000_000), tv_nsec: Int(remaining % 1_000_000_000))
                count = remaining == 0 ? 0 : kevent64(events, nil, 0, &event, 1, 0, &timeout)
            } else {
                count = kevent64(events, nil, 0, &event, 1, 0, nil)
            }
            if count < 0 && errno == EINTR { continue }
            if count <= 0 {
                kill(childPID, SIGKILL)
                _ = reap(0)
                break
            }
            if event.filter == EVFILT_SIGNAL || event.ident == UInt(launch.parentPID) {
                requestStop()
            }
        }
        // A wrapper can exit before its helpers close the inherited log pipes.
        // Remain the group leader until the owned group has drained.
        var members = [pid_t](repeating: 0, count: 2)
        func hasOtherMembers() -> Bool {
            members.withUnsafeMutableBytes { buffer in
                proc_listpgrppids(getpid(), buffer.baseAddress, Int32(buffer.count)) > 1
            }
        }
        if hasOtherMembers() {
            requestStop()
            while hasOtherMembers() {
                if let stopDeadline, DispatchTime.now().uptimeNanoseconds >= stopDeadline {
                    kill(0, SIGKILL)
                    break
                }
                usleep(20_000)
            }
        }
        guard reportedStart else { return childCouldNotStartExitCode }
        let signalNumber = status & 0x7f
        return signalNumber == 0 ? (status >> 8) & 0xff : signalNumber
    }

    @discardableResult
    private static func writeStatus(_ text: String, to path: String?) -> Bool {
        guard let path else { return true }
        do {
            try Data("\(text)\n".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            FileHandle.standardError.write(
                Data("Tunnelful 看门狗无法写入状态文件：\(error.localizedDescription)\n".utf8)
            )
            return false
        }
    }
}
