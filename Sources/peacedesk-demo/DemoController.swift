#if DEBUG
import AppKit
@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskLink
import PeaceDeskMedia
import PeaceDeskShare
import Network
import Synchronization

/// 主控端那一头：和正式的 PeaceDesk 用的是同一套界面和连接，只是那台 Mac 是假的，跑在同一台电脑的另一个进程里。
///
/// 只走 127.0.0.1，不在局域网里找，也不要指纹。东西都放在一个临时文件夹里，退出就删。
@MainActor final class DemoController: NSObject, NSApplicationDelegate {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "io.peacedesk.demo-\(getpid())", directoryHint: .isDirectory)
    private var runtime: ControllerRuntime?
    private var devices: ControllerWindowController?
    private var host: DemoHostProcess?, peer: DeviceID?
    private lazy var front = DemoFrontWindow { [weak self] in self?.host?.send($0) }
    private var isDisplayPlugged = false, isRecordingDenied = false, usesHardwareEncoder = false
    private var watching: Task<Void, Never>?
    private var stopping: (any DispatchSourceSignal)?
    /// 自检多半在人离开以后跑，那时系统会把等待拉长好几倍。
    private let activity = DemoCheck.isWanted ? LowLatencyActivity(reason: String(localized: "自检")) : nil
    private let quit = OrderlyQuit()

    static func run() -> Never {
        let application = NSApplication.shared, delegate = DemoController()
        application.setActivationPolicy(.regular)
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
        exit(EXIT_SUCCESS)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 从终端里叫它停，也把临时文件夹收拾干净。
        signal(SIGTERM, SIG_IGN)
        let stopping = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        stopping.setEventHandler { MainRunLoop.perform { NSApp.terminate(nil) } }
        stopping.activate()
        self.stopping = stopping
        Task {
            do { try await start() } catch {
                MainRunLoop.perform {
                    NSAlert(error: error).runModal()
                    NSApp.terminate(nil)
                }
            }
        }
    }

    private func start() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let identity = try DeviceIdentity.temporary(), name = String(localized: "这台 Mac")
        let host = try DemoHostProcess(folder: folder)
        self.host = host
        host.onFront = { [weak self] in self?.front.picture.show($0) }
        let introduction = try await host.meet(PairedPeer(id: identity.id, name: name, certificate: identity.certificate))
        peer = introduction.peer.id

        let book = try HostBook(url: nil)
        try book.add(introduction.peer, address: "127.0.0.1:\(introduction.port ?? 0)")
        // 两台其实是同一台电脑，那个端口在这边已经被网页自己占着，往后挪一个。
        if let port = introduction.webPort { try book.update(introduction.peer.id) { $0.portMappings = [PortMapping(port: port, localPort: port + 1)] } }
        var system = ControllerRuntime.System.live(folder: folder) { [weak self] in self?.showDevices() }
        (system.computerName, system.unlockIdentity) = (name, { identity })
        if DemoCheck.isWanted {
            // 不到最前面来打扰人，也不弹指纹框。
            system.show = { $0.showWindow(nil) }
            system.passwords = SavedPasswords(folder: folder, system: DemoCheck.owner)
        }
        // 自己输密码解锁满三次才会问要不要记住，这里头一次就问。
        try system.passwords?.save(.init(unlocksByHand: 2), of: introduction.peer.id)
        var pieces = RemoteDesktop.Devices()
        pieces.downloads = folder.appending(path: String(localized: "下载"))
        pieces.clipboardFiles = ClipboardFolder(root: folder.appending(path: String(localized: "剪贴板")), pasteboard: .general)
        try FileManager.default.createDirectory(at: pieces.downloads, withIntermediateDirectories: true)
        // 停住的进程，系统照样替它接电话。
        let isAway = host.isAway
        let inspector = HostInspector(systemPorts: [], knock: { isAway.withLock { $0 } ? .silent : await HostInspector.knock(on: $0) }, isOffline: { false }, isOnPrivateNetwork: { false })
        // 登录那台 Mac 的是替身，用软件钥匙，不弹指纹。
        let terminals = RemoteTerminals(folder: folder, sshPath: Bundle.main.executablePath ?? "", makeKey: { _ in .temporary() })
        let runtime = ControllerRuntime(book: book, system: system, terminals: terminals, devices: pieces, inspector: inspector)
        self.runtime = runtime
        devices = ControllerWindowController(model: runtime.model)
        let menu = ControllerMenu.make(model: runtime.model) { [weak self] in self?.showDevices() }
        menu.insertItem(demoMenu(), at: max(0, menu.items.count - 2))
        ControllerMenu.install(menu)
        runtime.model.perform(.connect(introduction.peer.id))
        if runtime.model.sessions.isEmpty { showDevices() }
        if ProcessInfo.processInfo.environment["PEACEDESK_DEMO_LOG"] != nil { writeLog(of: introduction.peer.id) }
        if DemoCheck.isWanted, let session = runtime.model.sessions[introduction.peer.id] {
            let begun = ContinuousClock.now, failures = await DemoCheck(runtime: runtime, session: session, host: host, front: front, folder: folder).run()
            let seconds = (ContinuousClock.now - begun).components.seconds
            print(failures == 0 ? String(localized: "都对，用了 \(String(describing: seconds)) 秒") : String(localized: "\(failures) 样不对，用了 \(String(describing: seconds)) 秒"))
            MainRunLoop.perform { NSApp.terminate(nil) }
        }
    }

    /// 每秒写一行，检查用。
    private func writeLog(of id: DeviceID) {
        watching = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let session = self?.runtime?.model.sessions[id] else { continue }
                let statistics = session.statistics
                print("\(session.phase) 画面\(session.hasPicture ? "有" : "无") 显示 \(statistics.shownFrames) 帧/秒 编码 \(statistics.host.width)×\(statistics.host.height) \(statistics.host.encodedFrames) 帧 \(statistics.host.encodeMicroseconds) 微秒 " +
                      "\(statistics.host.bitsPerSecond / 1_000) kbps 延迟 \(statistics.latency.map { String(format: "%.1f", $0.total) } ?? "-") 毫秒 控制\(session.isControlling ? "中" : "否") 问题 \(session.problems.map(\.rawValue)) \(session.screen)")
            }
        }
    }

    private func showDevices() {
        NSApp.activate()
        devices?.showWindow(nil)
        devices?.window?.makeKeyAndOrderFront(nil)
    }

    // MARK: 「演示」菜单

    private func demoMenu() -> NSMenuItem {
        let menu = NSMenu(title: String(localized: "演示")), item = NSMenuItem()
        menu.items = [
            choice(String(localized: "看看那台 Mac 的屏幕")) { $0.front.showWindow(nil) }, .separator(),
            choice(String(localized: "断网 10 秒")) { $0.host?.goAway(for: .seconds(10)) }, choice(String(localized: "断网 1 分钟")) { $0.host?.goAway(for: .seconds(60)) }, .separator(),
            choice(String(localized: "那台 Mac 锁了屏")) { $0.host?.send(.lockScreen) }, choice(String(localized: "那台 Mac 熄了屏")) { $0.host?.send(.sleepDisplay) },
            choice(String(localized: "有人在那边点了「停止共享」")) { $0.host?.send(.stopSharing) },
            choice(String(localized: "那台 Mac 没给录屏授权（菜单）", defaultValue: "那台 Mac 没给录屏授权"), isOn: { $0.isRecordingDenied }) {
                $0.isRecordingDenied.toggle()
                $0.host?.send($0.isRecordingDenied ? .denyRecording : .allowRecording)
            },
            choice(String(localized: "那台 Mac 接着第二块屏"), isOn: { $0.isDisplayPlugged }) {
                $0.isDisplayPlugged.toggle()
                $0.host?.send($0.isDisplayPlugged ? .plugDisplay : .unplugDisplay)
            }, .separator(),
            choice(String(localized: "有人在那边点了「断开」")) { $0.host?.send(.disconnect) }, .separator(),
            choice(String(localized: "用显卡压缩画面（更顺，会重新连一次）"), isOn: { $0.usesHardwareEncoder }) { $0.switchEncoder() }
        ]
        item.submenu = menu
        return item
    }

    private func switchEncoder() {
        usesHardwareEncoder.toggle()
        host?.send(usesHardwareEncoder ? .useHardwareEncoder : .useSoftwareEncoder)
        Task { [weak self] in
            for _ in 0..<100 {
                try? await Task.sleep(for: .milliseconds(50))
                guard let runtime = self?.runtime, let id = self?.peer else { return }
                if case .ended = runtime.model.sessions[id]?.phase { return runtime.model.perform(.connect(id)) }
            }
        }
    }

    private func choice(_ title: String, isOn: @escaping (DemoController) -> Bool = { _ in false }, run: @escaping (DemoController) -> Void) -> NSMenuItem {
        DemoMenuItem(title, isOn: { [weak self] in self.map(isOn) ?? false }) { [weak self] in if let self { run(self) } }
    }

    // MARK: 应用

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showDevices() }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        watching?.cancel()
        host?.comeBack()
        return quit.begin(reply: { [self] in
            host?.quit()
            // 只删自己刚建的那一个临时文件夹。
            try? FileManager.default.removeItem(at: folder)
            // 窗口摆在哪是按那台 Mac 的编号记的，它下次又是新的编号。
            if let peer { for key in UserDefaults.standard.dictionaryRepresentation().keys where key.contains("-\(peer)") { UserDefaults.standard.removeObject(forKey: key) } }
            NSApp.reply(toApplicationShouldTerminate: true)
        }, cleanUp: { [self] in await runtime?.shutDown() })
    }
}

private final class DemoMenuItem: NSMenuItem, NSMenuItemValidation {
    private let run: () -> Void, isOn: () -> Bool

    init(_ title: String, isOn: @escaping () -> Bool, run: @escaping () -> Void) {
        (self.run, self.isOn) = (run, isOn)
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { run() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        state = isOn() ? .on : .off
        return true
    }
}

/// 演示 Mac 的那个进程。
@MainActor final class DemoHostProcess {
    /// 停住了，或者正装作不在。
    let isAway = Away()
    /// 站在它前面看到的变了。
    var onFront: (DemoFront) -> Void = { _ in }
    /// 它最后一次说的，最多晚一秒，和那是什么时候。没变它就不说。
    private(set) var state = DemoState(), changedAt = ContinuousClock.now
    /// 它在 127.0.0.1 的哪个端口上等。
    private(set) var port: UInt16?
    private let process = Process(), input = Pipe(), output = Pipe()
    private var returning: Task<Void, Never>?
    private let lines: AsyncStream<String>

    /// 能跨线程看的一个开关。
    final class Away: Sendable {
        private let value = Mutex(false)
        func withLock<Result: Sendable>(_ body: (inout Bool) -> Result) -> Result { value.withLock { body(&$0) } }
    }

    init(folder: URL) throws {
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--host", folder.path, "-AppleLanguages", "(\(Bundle.main.preferredLocalizations[0]))"]
        (process.standardInput, process.standardOutput) = (input, output)
        let reading = output.fileHandleForReading
        lines = AsyncStream { continuation in
            Task.detached {
                do { for try await line in reading.bytes.lines { continuation.yield(line) } } catch {}
                continuation.finish()
            }
        }
        try process.run()
    }

    /// 互相说自己是谁，相当于配对。
    func meet(_ controller: PairedPeer) async throws -> DemoIntroduction {
        write(try JSONEncoder().encode(DemoIntroduction(peer: controller)))
        let first: String? = await withCheckedContinuation { answer in
            Task { [weak self, lines] in
                var waiting: CheckedContinuation<String?, Never>? = answer
                for await line in lines {
                    if let answer = waiting {
                        answer.resume(returning: line)
                        waiting = nil
                    } else if let report = try? JSONDecoder().decode(DemoReport.self, from: Data(line.utf8)) {
                        self?.heard(report)
                    }
                }
                waiting?.resume(returning: nil)
            }
        }
        guard let first else { throw CocoaError(.fileReadCorruptFile) }
        let introduction = try JSONDecoder().decode(DemoIntroduction.self, from: Data(first.utf8))
        port = introduction.port
        return introduction
    }

    private func heard(_ report: DemoReport) {
        switch report {
        // 睡 25 秒，自己醒。
        case .fellAsleep: goAway(for: .seconds(25))
        case .front(let front): onFront(front)
        case .state(let state): (self.state, changedAt) = (state, .now)
        }
    }

    func send(_ command: DemoCommand) { write(Data(command.rawValue.utf8)) }

    private func write(_ line: Data) { try? input.fileHandleForWriting.write(contentsOf: line + Data("\n".utf8)) }

    /// 让那个进程停住：连接还在，但一个字节也不来，和断了网、睡着了一样。
    func goAway(for time: Duration) {
        guard process.isRunning else { return }
        returning?.cancel()
        isAway.withLock { $0 = true }
        kill(process.processIdentifier, SIGSTOP)
        returning = Task { [weak self] in
            try? await Task.sleep(for: time)
            if !Task.isCancelled { self?.comeBack() }
        }
    }

    func comeBack() {
        returning?.cancel()
        isAway.withLock { $0 = false }
        if process.isRunning { kill(process.processIdentifier, SIGCONT) }
    }

    /// 关掉它的输入，它就自己退出。
    func quit() {
        comeBack()
        try? input.fileHandleForWriting.close()
        for _ in 0..<40 where process.isRunning { usleep(25_000) }
        if process.isRunning { process.terminate() }
    }
}
#endif
