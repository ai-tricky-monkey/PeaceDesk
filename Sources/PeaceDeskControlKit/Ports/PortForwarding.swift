import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Synchronization

/// 交给 ssh 的一条 `-L`。
struct PortForward: Equatable, Sendable {
    let argument: String

    /// 地址和端口都会成为命令行参数，存下来的也要再查一遍。
    init(_ mapping: PortMapping, localPort: UInt16) throws {
        // 「localhost」由那台 Mac 自己解释，IPv4 和 IPv6 都会试：开发用的服务常常只听其中一个。
        let target = mapping.address ?? "localhost"
        guard mapping.port > 0, localPort >= 1_024, let address = HostAddress(target), address.host == target, address.port == nil, !address.isLinkLocal else {
            throw LinkError.malformed(String(localized: "要映射的「\(String(target.prefix(80)))」的 \(mapping.port) 端口"))
        }
        argument = "127.0.0.1:\(localPort):\(target.contains(":") ? "[\(target)]" : target):\(mapping.port)"
    }
}

/// 把一台 Mac 的端口映射过来：一条 ssh 带着全部打开着的，断了自己重连，直到全部关掉。
///
/// 端口都是 ssh 在听，这里不监听任何东西。状态写进 `PortsModel`。
@MainActor final class PortForwarding {
    // MARK: 给 ssh 的参数

    /// 登录成功、端口都听上了，那边才说得出这一句。
    nonisolated static let readySign = "peacedesk-ready"

    nonisolated static let options = [
        // 有一个端口听不上就整个退出，换一个再来。否则那一条看着是好的，打开的却是别的应用。
        "ExitOnForwardFailure=yes",
        ForwardingLog.verbosity
    ]

    /// 不用 `ssh -N`：那样的连接在那台 Mac 上看不出是谁的，取消配对以后隧道还一直通着。
    ///
    /// 改成运行一个什么都不做的命令，名字里带着这台 Mac 的编号，`RemoteLogin.endSessions` 按它找到这条连接。连接断了它就读到头，自己结束。
    /// 整行要经过那边的登录 shell，写法的限制和 `RemoteShell.remoteCommand` 一样。
    nonisolated static func remoteCommand(group: String) -> String { "exec /bin/sh -c 'echo \(readySign); read -r line' \(group)-ports" }

    // MARK: 状态

    private struct Knock {
        /// 还没有下文时一直连着。
        var socket: LocalSocket?
        let since = ContinuousClock.now
    }

    private struct NoFreePort: LocalizedError {
        var errorDescription: String? { String(localized: "这台 Mac 上找不到空着的端口") }
    }

    private let model: PortsModel
    private let sshPath: String
    private let second: Duration
    private let isTaken: (UInt16) -> Bool
    private let agent: () throws -> SSHAgent
    private let makeShell: ([PortForward]) throws -> RemoteShell

    /// 这条 ssh 带着的。
    private var mappings: [PortMapping] = []
    /// 停下的 ssh 退出之前还占着的本机端口。这时候去看，会以为是别的应用在用。
    private var releasing: Set<UInt16> = []
    private var starting: Task<Void, Never>?
    private var connection: TerminalConnection?
    /// 在浏览器里用着映射的时候，这个应用常常一个窗口都没开着。不声明的话系统会给它降速，断了要等很久才重连。
    private var activity: LowLatencyActivity?
    private var log: ForwardingLogReader?
    /// 看着空着、ssh 却听不上的本机端口。
    private var unusable: Set<UInt16> = []
    private var knocks: [PortMapping.ID: Knock] = [:]
    private var watching: Task<Void, Never>?

    /// - Parameters:
    ///   - second: 倒计时里的一秒，测试里调快。
    ///   - isTaken: 本机端口有没有被别的应用用着。
    ///   - makeShell: 每次连接前都问一次，地址可能已经变了。
    init(model: PortsModel, sshPath: String, second: Duration = .seconds(1), isTaken: @escaping (UInt16) -> Bool = LocalPort.isTaken,
         agent: @escaping () throws -> SSHAgent, makeShell: @escaping ([PortForward]) throws -> RemoteShell) {
        self.model = model
        self.sshPath = sshPath
        self.second = second
        self.isTaken = isTaken
        self.agent = agent
        self.makeShell = makeShell
    }

    // MARK: 开始和结束

    /// 连着、等着重连，或者停在一句话上等人来看，都算。
    var isRunning: Bool { !mappings.isEmpty }

    /// 映射这几条，也只映射这几条，一条都没有就停下。和现在的一样就什么都不做，不一样就重启 ssh。
    func run(_ wanted: [PortMapping]) {
        guard wanted != mappings else { return }
        // 换过的本机端口接着用，打开着的网址不变。
        let kept = model.localPorts.filter { port in wanted.contains { $0.id == port.key } }
        stop()
        guard !wanted.isEmpty else { return }
        (mappings, model.localPorts, model.link) = (wanted, kept, .connecting)
        activity = LowLatencyActivity(reason: String(localized: "正在映射另一台 Mac 的端口"))
        starting = Task { [weak self, releasing] in
            await LocalPort.waitUntilFree(releasing)
            guard !Task.isCancelled, let self else { return }
            (starting, self.releasing) = (nil, [])
            start()
        }
    }

    /// 不等了，现在就连。已经连着时什么都不做。
    func retry() {
        if let connection { connection.connect() } else if isRunning, starting == nil { start() }
    }

    func stop() {
        starting?.cancel()
        connection?.stop()
        releasing.formUnion(model.localPorts.values)
        (starting, connection, activity, log, unusable, knocks, mappings) = (nil, nil, nil, nil, [], [:], [])
        (model.link, model.localPorts, model.answers) = (nil, [:], [:])
    }

    private func start() {
        do {
            let spotter = SignSpotter { [weak self] in Task { @MainActor in self?.becameReady() } }
            let connection = TerminalConnection(agent: try agent(), sshPath: sshPath, second: second, makeShell: { [weak self] in
                guard let self else { throw LinkError.closed }
                return try shell()
            }, show: { spotter.receive($0) }, explain: { [weak self] exitCode, log in
                if let port = ForwardingLog.refusedPort(in: log) { self?.unusable.insert(port) }
                return Self.outcome(exitCode: exitCode, log: log)
            })
            connection.onStatus = { [weak self] in self?.statusChanged(to: $0) }
            self.connection = connection
            connection.connect()
        } catch {
            model.link = .stopped(reason: error.localizedDescription)
        }
    }

    /// 每次连接前都重新挑本机端口：等着重连的时候，别的应用可能把它占了。
    private func shell() throws -> RemoteShell {
        model.localPorts = LocalPort.assign(mappings, keeping: model.localPorts) { unusable.contains($0) || isTaken($0) }
        return try makeShell(mappings.map {
            guard let localPort = model.localPorts[$0.id] else { throw NoFreePort() }
            return try PortForward($0, localPort: localPort)
        })
    }

    private func statusChanged(to status: TerminalConnection.Status) {
        // 有输出还不算连上，可能只是那台 Mac 的一段欢迎词。等它说出 `readySign`。
        guard status != .connected else { return }
        (log, knocks) = (nil, [:])
        if !model.answers.isEmpty { model.answers = [:] }
        model.link = status
    }

    private func becameReady() {
        // 迟到的，已经是上一条连接的事了。
        guard let connection, connection.status == .connected, model.link == .connecting else { return }
        model.link = .connected
        log = ForwardingLogReader(connection.files.log) { [weak self] answers in Task { @MainActor in self?.received(answers) } }
        look()
    }

    /// ssh 为什么结束。
    nonisolated static func outcome(exitCode: Int32?, log: String) -> TerminalConnection.Outcome {
        if let port = ForwardingLog.refusedPort(in: log) { return .init(reason: String(localized: "这台 Mac 的 \(port) 端口被占着"), retries: true) }
        // 指纹框点了取消，ssh 只会说登录被拒绝。
        if log.contains("signing failed") { return .init(reason: String(localized: "没有确认是你本人"), retries: false) }
        // 那边的命令自己不会结束。有它的退出码，也是那台 Mac 断开的，和断线一样要重连。
        var outcome = TerminalConnection.outcome(exitCode: 255, log: ForwardingLog.withoutForwarding(log))
        // ssh 的原话在这里没有用。
        outcome.detail = nil
        return outcome
    }

    // MARK: 那边有没有服务

    /// 面板正开着给人看。看不见的时候不去试通不通。
    var isWatched = false {
        didSet {
            guard isWatched != oldValue else { return }
            watching?.cancel()
            // 忘掉以前试过的，这次打开就每个都重新看一遍。
            knocks = [:]
            guard isWatched else { return }
            watching = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    look()
                    try? await Task.sleep(for: second)
                }
            }
        }
    }

    /// 本机端口有 ssh 在听，不等于那边有服务。连一下，看那台 Mac 怎么说。
    private func look() {
        guard isWatched, model.link == .connected else { return }
        for (id, port) in model.localPorts {
            if let knock = knocks[id] {
                let waited = knock.since.duration(to: .now)
                if knock.socket != nil {
                    if waited >= second * 4, model.answers[id] != .silent { model.answers[id] = .silent }
                    // 那台 Mac 最多等 75 秒就会说连不上。过了还没有下文，是日志里那一句漏掉了。
                    if waited < second * 90 { continue }
                } else if model.answers[id] == .listening || waited < second * 3 {
                    // 通着的不反复去碰：有的数据库会把连上又走的当成攻击，封掉来源。以后断了，用它的人碰到时日志里会有。
                    continue
                }
            }
            knocks[id] = Knock(socket: LocalSocket(port: port))
        }
    }

    private func received(_ answers: [UInt16: PortAnswer]) {
        guard model.link == .connected else { return }
        for (id, port) in model.localPorts {
            guard let answer = answers[port] else { continue }
            knocks[id]?.socket = nil
            if model.answers[id] != answer { model.answers[id] = answer }
        }
    }
}

/// 在输出里等 `PortForwarding.readySign`。输出是一段一段来的，可能正好从中间断开。
private final class SignSpotter: Sendable {
    private let recent = Mutex<[UInt8]>([])
    private let spotted: @Sendable () -> Void

    init(spotted: @escaping @Sendable () -> Void) { self.spotted = spotted }

    func receive(_ bytes: ArraySlice<UInt8>) {
        let isSpotted = recent.withLock { recent in
            recent += bytes
            let isSpotted = String(decoding: recent, as: UTF8.self).contains(PortForwarding.readySign)
            recent = isSpotted ? [] : recent.suffix(PortForwarding.readySign.utf8.count)
            return isSpotted
        }
        if isSpotted { spotted() }
    }
}

/// 跟着读 ssh 正在写的日志，放掉就不读了。
private final class ForwardingLogReader: Sendable {
    /// 每来一个连接就多几行，端口天天有人用，日志会一直长。读过这么多就清空，ssh 是接在末尾写的，不受影响。
    private static let largestSize = 1 << 20

    private let file: Int32
    private let source: DispatchSourceFileSystemObject
    private let progress = Mutex((log: ForwardingLog(), size: 0))
    private let report: @Sendable ([UInt16: PortAnswer]) -> Void

    /// - Parameter report: 每读到新的结果就调一次，次序和日志里的一样。
    init?(_ url: URL, report: @escaping @Sendable ([UInt16: PortAnswer]) -> Void) {
        let file = open(url.path, O_RDWR | O_CLOEXEC), queue = DispatchQueue(label: "peacedesk.forwarding-log")
        guard file >= 0 else { return nil }
        self.file = file
        self.report = report
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: file, eventMask: [.write, .extend], queue: queue)
        source.setCancelHandler { close(file) }
        source.setEventHandler { [weak self] in self?.readNew() }
        source.resume()
        // 开始跟之前已经写进去的。
        queue.async { [weak self] in self?.readNew() }
    }

    deinit { source.cancel() }

    private func readNew() {
        let answers = progress.withLock { progress in
            var answers: [UInt16: PortAnswer] = [:], buffer = [UInt8](repeating: 0, count: 65_536)
            while case let count = read(file, &buffer, buffer.count), count > 0 {
                answers.merge(progress.log.read(buffer[..<count])) { $1 }
                progress.size += count
            }
            if progress.size > Self.largestSize, ftruncate(file, 0) == 0, lseek(file, 0, SEEK_SET) == 0 { progress.size = 0 }
            return answers
        }
        if !answers.isEmpty { report(answers) }
    }
}
