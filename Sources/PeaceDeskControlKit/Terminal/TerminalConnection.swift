import PeaceDeskCore
import PeaceDeskLink
import Foundation
import SwiftTerm
import Synchronization

/// 一个标签页背后的 ssh：启动它，断线后自己重连，直到用户关掉标签页。
@MainActor
final class TerminalConnection {
    enum Status: Equatable {
        case connecting
        /// 有输出了，可能还停在密码提示。
        case connected
        case waiting(reason: String, seconds: Int)
        /// 正常结束，或者要人处理，不会自己重连。
        case stopped(reason: String)
    }

    struct Outcome: Equatable {
        let reason: String
        /// ssh 自己的原话。
        var detail: String?
        var retries: Bool
        /// 那个地址上是另一台机器。
        var isAnotherMachine = false
        var text: String { detail.map { String(localized: "\(reason)（\($0)）") } ?? reason }
    }

    private struct Attempt {
        let process: LocalProcess
        let relay: OutputRelay
        let pid: pid_t
        let addresses: Int
        let startedAt = ContinuousClock.now
    }

    var onStatus: (Status) -> Void = { _ in }
    private(set) var status = Status.connecting { didSet { onStatus(status) } }

    private let agent: SSHAgent
    private let sshPath: String
    private let second: Duration
    private let makeShell: () throws -> RemoteShell
    private let show: @Sendable (ArraySlice<UInt8>) -> Void
    private let explain: (_ exitCode: Int32?, _ log: String) -> Outcome
    /// ssh 边跑边写日志，每次重连都从头写起。
    let files: SSHFiles
    private var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
    private var attempt: Attempt?
    private var retry: Task<Void, Never>?
    private var failures = 0
    /// 有几次根本没连上对方，每次都换下一个地址：眼前的 Wi-Fi 和家里可能是同一个网段，光看地址分不出人在哪里。
    private var misses = 0
    /// 接连几个地址上都是另一台机器。
    private var strangers = 0

    /// - Parameters:
    ///   - second: 重连倒计时里的一秒，测试里调快。
    ///   - makeShell: 每次连接前都问一次，地址和授权状态可能已经变了。
    ///   - show: 收到的输出，在 SwiftTerm 的读取线程上依次调用。
    ///   - explain: ssh 结束后，由它的退出码和日志说出原因。不开终端时说法不一样。
    init(agent: SSHAgent, sshPath: String, second: Duration = .seconds(1), makeShell: @escaping () throws -> RemoteShell, show: @escaping @Sendable (ArraySlice<UInt8>) -> Void,
         explain: @escaping (_ exitCode: Int32?, _ log: String) -> Outcome = { TerminalConnection.outcome(exitCode: $0, log: $1) }) {
        self.agent = agent
        self.sshPath = sshPath
        self.second = second
        self.makeShell = makeShell
        self.show = show
        self.explain = explain
        files = SSHFiles(in: agent.folder)
    }

    /// 开始连接。正在等着重连时立即重连，已经连着时什么都不做。
    /// - Parameter isAutomatic: 断线后自己连回去的，不是人点的。
    func connect(isAutomatic: Bool = false) {
        guard attempt == nil else { return }
        retry?.cancel()
        status = .connecting
        do {
            let shell = try makeShell()
            try files.writeKnownHosts(of: shell)
            let relay = OutputRelay(size: size, show: show) { [weak self] in self?.receivedFirstOutput($0) } ended: { [weak self] in self?.ended($0, exitCode: $1) }
            let process = LocalProcess(delegate: relay, dispatchQueue: .main, directDelivery: true)
            let pid = try agent.startClient {
                let arguments = shell.arguments(agent: agent, files: files, misses: misses, isAutomatic: isAutomatic)
                switch process.startProcessChecked(executable: sshPath, args: arguments, environment: RemoteShell.environment) {
                case .success: return process.shellPid
                case .failure(.forkFailed(let code)), .failure(.writeChannelFailed(let code)): throw LinkError.socket(String(localized: "启动 ssh"), code)
                case .failure(let error): throw error
                }
            }
            attempt = Attempt(process: process, relay: relay, pid: pid, addresses: shell.addresses.count)
        } catch {
            finish(Outcome(reason: error.localizedDescription, retries: true))
        }
    }

    func send(_ bytes: ArraySlice<UInt8>) { attempt?.process.send(data: bytes) }

    func resize(columns: Int, rows: Int) {
        size = winsize(ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: columns), ws_xpixel: 0, ws_ypixel: 0)
        attempt?.process.updateWindowSize(&size)
    }

    /// 关掉标签页。被控端上的会话还在，下次用同一个会话名能接上。
    func stop() {
        onStatus = { _ in }
        retry?.cancel()
        // 放掉 `LocalProcess` 就会结束 ssh，不理会的半秒后强制结束。
        if let attempt { agent.endClient(attempt.pid) }
        attempt = nil
        files.remove()
    }

    // MARK: 结束和重连

    private func receivedFirstOutput(_ relay: OutputRelay) {
        if attempt?.relay === relay { status = .connected }
    }

    private func ended(_ relay: OutputRelay, exitCode: Int32?) {
        guard let attempt, attempt.relay === relay else { return }
        self.attempt = nil
        let wasWaitingForUser = agent.endClient(attempt.pid), log = files.readLog()
        files.remove()
        if attempt.startedAt.duration(to: .now) > .seconds(30) { failures = 0 }
        var outcome = wasWaitingForUser ? Outcome(reason: String(localized: "没有等到你确认身份"), retries: false) : explain(exitCode, log)
        if outcome.isAnotherMachine {
            // 家里的地址在眼前的 Wi-Fi 里可能是别人的机器。换下一个，每个都不是才停下来问人。
            strangers += 1
            outcome.retries = strangers < attempt.addresses
        }
        if !outcome.isAnotherMachine || !outcome.retries { strangers = 0 }
        if status != .connected, outcome.retries || outcome.isAnotherMachine { misses += 1 }
        finish(outcome)
    }

    private func finish(_ outcome: Outcome) {
        guard outcome.retries else { return status = .stopped(reason: outcome.text) }
        let delays = [1, 2, 4, 8, 15, 30], delay = delays[min(failures, delays.count - 1)]
        failures += 1
        retry = Task { [weak self, second] in
            for seconds in (1...delay).reversed() {
                self?.status = .waiting(reason: outcome.text, seconds: seconds)
                try? await Task.sleep(for: second)
                if Task.isCancelled { return }
            }
            self?.connect(isAutomatic: true)
        }
    }

    /// 退出码 255 是 ssh 自己出错，其他的来自远端的 shell，说明它已经结束了。
    nonisolated static func outcome(exitCode: Int32?, log: String) -> Outcome {
        if let exitCode, exitCode != 255 { return Outcome(reason: exitCode == 0 ? String(localized: "终端已结束") : String(localized: "终端已结束（退出码 \(exitCode)）"), retries: false) }
        // 只看最后一行：前面可能有输错密码之类已经过去的事。里面可能有对方发来的文字。
        let detail = RemoteTerminalView.cleaned(log.split(whereSeparator: \.isNewline).last ?? "", limit: 160)
        guard !detail.isEmpty else { return Outcome(reason: String(localized: "连接已断开"), retries: true) }
        // 后两种再试也一样，还会反复弹指纹框。
        let known: [(sign: String, reason: String, retries: Bool)] = [
            ("Connection refused", String(localized: "那台 Mac 没有打开「远程登录」"), true),
            ("not responding", String(localized: "那台 Mac 没有回音"), true),
            ("timed out", String(localized: "那台 Mac 没有回音"), true),
            ("No route to host", String(localized: "网络不通，或者没有允许 PeaceDesk 访问本地网络"), true),
            ("Permission denied", String(localized: "登录被拒绝"), false),
            ("Host key verification failed", String(localized: "找到的多半不是那台 Mac，没有登录"), false)
        ]
        let match = known.first { detail.contains($0.sign) }
        return Outcome(reason: match?.reason ?? String(localized: "连接已断开"), detail: detail, retries: match?.retries ?? true, isAnotherMachine: match?.sign == "Host key verification failed")
    }
}

/// 只给一次 ssh 看的两个文件：核对指纹用的，和它自己的日志。
struct SSHFiles {
    let knownHosts: URL
    let log: URL

    func writeKnownHosts(of shell: RemoteShell) throws { try PrivateFile.write(Data(shell.knownHosts.utf8), to: knownHosts) }

    func readLog() -> String {
        guard let file = try? FileHandle(forReadingFrom: log), let end = try? file.seekToEnd() else { return "" }
        try? file.seek(toOffset: end - min(end, 4_096))
        return String(decoding: (try? file.readToEnd()) ?? Data(), as: UTF8.self)
    }

    func remove() {
        for file in [knownHosts, log] { try? FileManager.default.removeItem(at: file) }
    }
}

extension SSHFiles {
    init(in folder: URL) {
        let name = folder.appendingPathComponent(UUID().uuidString)
        self.init(knownHosts: name.appendingPathExtension("hosts"), log: name.appendingPathExtension("log"))
    }
}

/// 一次 ssh 的输出和结束。输出直接从读取线程交给屏幕，不经过主线程，对方刷屏时窗口仍然能用。
private final class OutputRelay: LocalProcessDelegate, Sendable {
    private let size: winsize
    private let show: @Sendable (ArraySlice<UInt8>) -> Void
    private let started: @MainActor @Sendable (OutputRelay) -> Void
    private let ended: @MainActor @Sendable (OutputRelay, Int32?) -> Void
    private let hasOutput = Atomic(false)

    init(size: winsize, show: @escaping @Sendable (ArraySlice<UInt8>) -> Void, started: @escaping @MainActor @Sendable (OutputRelay) -> Void,
         ended: @escaping @MainActor @Sendable (OutputRelay, Int32?) -> Void) {
        self.size = size
        self.show = show
        self.started = started
        self.ended = ended
    }

    func getWindowSize() -> winsize { size }

    func dataReceived(slice: ArraySlice<UInt8>) {
        if !hasOutput.exchange(true, ordering: .relaxed) {
            // 上一次断开时留下的画面和终端模式到这时才清掉。
            show(Array(TerminalScrollback.freshScreen.utf8)[...])
            DispatchQueue.main.async { self.started(self) }
        }
        show(slice)
    }

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        MainActor.assumeIsolated { ended(self, exitCode) }
    }
}
