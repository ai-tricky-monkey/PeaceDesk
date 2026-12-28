#if DEBUG
import AppKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
import PeaceDeskLink
import PeaceDeskMedia
import PeaceDeskShare
import PeaceDeskTestKit
import Synchronization

/// 两个进程之间说的话，一行一条 JSON。
enum DemoCommand: String, Codable {
    case lockScreen, sleepDisplay, stopSharing, denyRecording, allowRecording, plugDisplay, unplugDisplay, disconnect
    /// 那个小窗口开了、关了，有人在里面比划着要收回屏幕。
    case watchFront, leaveFront, takeBackScreen
    /// 换过以后要重新连一次才算数。
    case useHardwareEncoder, useSoftwareEncoder
}

struct DemoIntroduction: Codable {
    var peer: PairedPeer
    /// 只有演示 Mac 说：它在 127.0.0.1 的哪个端口上等。
    var port: UInt16?
    /// 它上面的网页在哪个端口。
    var webPort: UInt16?
}

/// 演示 Mac 说的。
enum DemoReport: Codable {
    /// 睡着要由那一头让这个进程停住。
    case fellAsleep
    /// 站在它前面看到的变了。
    case front(DemoFront)
    case state(DemoState)
}

/// 演示 Mac 里头现在什么样，给自检看的。
struct DemoState: Codable, Equatable {
    /// 会话还拿着几路采集。
    var captures = 0
    /// 每块屏画过几张，上面的「点了 N 次」点过几次。
    var pictures: [UInt32: Int] = [:], clicks: [UInt32: Int] = [:]
}

/// 演示 Mac 那一头：真的被控端服务，配上假的屏幕、键鼠和电源。单独一个进程，断网、睡着就让它停住。
final class DemoHost: Sendable {
    static let name = String(localized: "演示 Mac")
    /// 重启、关机以后过多久再开。
    private static let bootTime = [PowerCommand.restart: Duration.seconds(15), .shutDown: .seconds(30)]

    private struct Held { weak var capture: DemoCapture? }

    private let machine: FakeHostMachine, desktop: DemoDesktop, monitor: DemoMonitor
    /// 主会话拿着一路采集，多开的每块屏各拿一路，用完就放手。这里不替它们留着。
    private let held = Mutex<[Held]>([]), told = Mutex(DemoState())
    private let folder: URL, identity: DeviceIdentity, peers: PeerStore
    private let server = Mutex<HostServer?>(nil), port = Mutex<UInt16>(0)
    /// 平时用软件编码，不碰系统的编码器驱动；人自己要流畅的才换。
    private let usesHardwareEncoder = Mutex(false)
    private static let saying = Mutex(())
    private let activity = DemoCheck.isWanted ? LowLatencyActivity(reason: String(localized: "自检")) : nil

    /// 不返回。
    @MainActor static func run(folder: URL) -> Never {
        Task {
            do {
                let host = try DemoHost(folder: folder)
                try await host.serve()
            } catch {
                FileHandle.standardError.write(Data(String(localized: "演示 Mac 没能开始：\(String(describing: error))\n").utf8))
                exit(EXIT_FAILURE)
            }
        }
        dispatchMain()
    }

    @MainActor private init(folder: URL) throws {
        self.folder = folder
        (identity, peers) = (try DeviceIdentity.temporary(), try PeerStore(url: nil))
        let home = folder.appending(path: String(localized: "演示 Mac")), received = home.appending(path: String(localized: "下载/PeaceDesk"))
        let files = try DemoFiles.make(in: home)
        try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)
        machine = FakeHostMachine(width: 64, height: 64)
        let clipboard = NSPasteboard.Name("io.peacedesk.demo.clipboard.\(getpid())"), drag = NSPasteboard.Name("io.peacedesk.demo.drag.\(getpid())")
        desktop = DemoDesktop(machine: machine, clipboard: clipboard, drag: drag, files: files, received: received, keyboard: DemoDesktop.readKeyboard())
        monitor = DemoMonitor(desktop: desktop) { Self.say(DemoReport.front($0)) }
        let picked = PickedFiles(), clipboardFiles = ClipboardFolder(root: folder.appending(path: String(localized: "演示 Mac 的剪贴板")), pasteboard: clipboard)
        let fileServer = FileServer(roots: [home], dropFolder: received, picked: picked, clipboard: clipboardFiles, folderUnderPointer: { [desktop] in await desktop.folder(under: $0) }, reveal: { _ in })
        machine.arrange { [cover = monitor.makeCoverKeeper()] in
            $0.displays = [Self.builtIn]
            $0.password = DemoDesktop.password
            $0.screenCover = cover
            $0.powerAnswers = [.sleepDisplay: .started, .sleep: .committed, .restart: .started, .shutDown: .started]
            $0.serveClipboard = { channel, directions in
                await ClipboardSync(channel: channel, pasteboard: clipboard, directions: directions, onLocalCopy: { picked.copied($0, besides: clipboardFiles) }, onEvent: { _ in }).run()
            }
            $0.serveFiles = { await fileServer.serve($0) }
            $0.watchDrags = { DragWatch(pasteboard: drag, picked: picked, onDrag: $0) }
        }
    }

    static let builtIn = FakeHostMachine.display(1, name: String(localized: "内建显示器"), width: 2_560, height: 1_600, isMain: true)
    static let external = FakeHostMachine.display(DemoDesktop.externalDisplay, name: String(localized: "外接显示器"), width: 1_920, height: 1_080)

    private func serve() async throws {
        // 第一行是主控端是谁，之后每行一个命令。它退出了，这边也退出。
        let lines = AsyncStream<String> { continuation in
            Thread.detachNewThread {
                while let line = readLine() { continuation.yield(line) }
                exit(EXIT_SUCCESS)
            }
        }
        var commands = lines.makeAsyncIterator()
        guard let first = await commands.next(), let controller = try? JSONDecoder().decode(DemoIntroduction.self, from: Data(first.utf8)) else { throw CocoaError(.fileReadCorruptFile) }
        try peers.add(controller.peer)
        guard let port = await start() else { throw CocoaError(.featureUnsupported) }
        let page = await DemoWebPage.open()
        defer { withExtendedLifetime(page) {} }
        if let page { try DemoSSH.writeListeningPort(page.port, in: folder) }
        Self.say(DemoIntroduction(peer: PairedPeer(id: identity.id, name: Self.name, certificate: identity.certificate), port: port, webPort: page?.port))

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: 1)
        timer.setEventHandler { [self] in
            desktop.lookAtFolders()
            tellState()
        }
        timer.activate()
        defer { timer.cancel() }
        while let line = await commands.next() { if let command = DemoCommand(rawValue: line) { await carryOut(command) } }
    }

    private static func say(_ message: some Encodable) {
        guard let data = try? JSONEncoder().encode(message) else { return }
        // 一条写完再写下一条，长的才不会断在中间。
        saying.withLock { _ in FileHandle.standardOutput.write(data + Data("\n".utf8)) }
    }

    private func tellState() {
        let captures = captures.count
        let state = desktop.queue.sync { [desktop] in
            DemoState(captures: captures, pictures: desktop.pictures, clicks: Dictionary(uniqueKeysWithValues: desktop.screens.map { ($0.id, desktop.marks(on: $0).clicks) }))
        }
        let isNew = told.withLock { told in
            defer { told = state }
            return told != state
        }
        if isNew { Self.say(DemoReport.state(state)) }
    }

    private var captures: [DemoCapture] {
        held.withLock { held in
            held.removeAll { $0.capture == nil }
            return held.compactMap(\.capture)
        }
    }

    /// 返回端口。第一次由系统给，重启以后还在原来的那个上等。
    private func start() async -> UInt16? {
        var services = machine.services(name: Self.name), options = HostServer.Options()
        (options.port, options.isLoopbackOnly) = (port.withLock { $0 }, true)
        services.makeScreenCapture = { [self] onFrame, onState in
            let new = DemoCapture(desktop: desktop, machine: machine, onFrame: onFrame, onState: onState)
            held.withLock { $0.append(Held(capture: new)) }
            return new
        }
        let software = services.makeVideoEncoder
        services.makeVideoEncoder = { [self] in
            usesHardwareEncoder.withLock(\.self) ? try VideoEncoder(settings: $0, bitsPerSecond: $1) : try software($0, $1)
        }
        (services.cursor, services.injector) = (DemoCursor(desktop: desktop), DemoInput(desktop: desktop))
        let power = services.power
        services.power = { [self] command in
            let steps = power?(command) ?? AsyncStream { $0.finish() }
            Task { await follow(command) }
            return steps
        }
        if let unlock = services.unlock {
            // 替人打的密码也是远程的人解的锁。遮着屏的时候靠它分清是谁解的。
            services.unlock = { [desktop] password, onTyped in
                await unlock(password) {
                    desktop.confirmedAt.store(LinkClock.now(), ordering: .relaxed)
                    onTyped()
                }
            }
        }
        let server = HostServer(identity: identity, peers: peers, services: services, marker: SessionMarker(url: folder.appending(path: "session-marker")),
                                log: HostLog(url: folder.appending(path: String(localized: "演示 Mac.log"))), options: options, onStatus: { _ in })
        self.server.withLock { $0 = server }
        await server.recoverFromUnfinishedSession()
        guard let used = await server.startAccepting() else { return nil }
        port.withLock { $0 = used }
        return used
    }

    private func follow(_ command: PowerCommand) async {
        switch command {
        case .sleepDisplay: break
        // 说过「睡了」，等那一头听到再停住。
        case .sleep:
            try? await Task.sleep(for: .seconds(1))
            Self.say(DemoReport.fellAsleep)
        case .restart, .shutDown:
            try? await Task.sleep(for: .seconds(2))
            machine.reportPower(.committed)
            try? await Task.sleep(for: .seconds(1))
            await server.withLock { $0 }?.shutDown()
            machine.arrange { [cover = monitor.makeCoverKeeper()] in ($0.isDisplayAsleep, $0.screenCover) = (true, cover) }
            try? await Task.sleep(for: Self.bootTime[command] ?? .seconds(15))
            // 真的 Mac 开机以后停在登录界面，要输密码。
            machine.arrange { $0.isDisplayAsleep = false }
            machine.setScreen(.locked)
            _ = await start()
        }
    }

    private func carryOut(_ command: DemoCommand) async {
        switch command {
        case .lockScreen: machine.setScreen(.locked)
        case .sleepDisplay: machine.arrange { $0.isDisplayAsleep = true }
        case .stopSharing: for capture in captures { capture.stopByPerson() }
        case .denyRecording, .allowRecording:
            machine.arrange { $0.missingPermissions = command == .denyRecording ? [.screenRecordingDenied] : [] }
            for capture in captures { capture.permissionChanged() }
        case .plugDisplay, .unplugDisplay:
            // 主控端另外加的几块还在。
            machine.setDisplays([Self.builtIn] + (command == .plugDisplay ? [Self.external] : []) + machine.now.displays.filter(\.isVirtual))
        case .watchFront, .leaveFront: monitor.watch(command == .watchFront)
        case .takeBackScreen: monitor.personTakesBack()
        case .useHardwareEncoder, .useSoftwareEncoder:
            usesHardwareEncoder.withLock { $0 = command == .useHardwareEncoder }
            await server.withLock { $0 }?.disconnectController()
        case .disconnect:
            // 有人在演示 Mac 前面点了「断开」。
            await server.withLock { $0 }?.disconnectController()
        }
    }
}

/// 演示 Mac 里放的几个文件。
enum DemoFiles {
    /// 返回摆在桌面上的那几个。
    static func make(in home: URL) throws -> [URL] {
        let desk = home.appending(path: String(localized: "桌面")), papers = home.appending(path: String(localized: "文稿")), trip = desk.appending(path: String(localized: "旅行"), directoryHint: .isDirectory)
        for folder in [desk, papers, trip] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let photo = desk.appending(path: String(localized: "晚霞.png"))
        try picture(1_600, 1_000, [0.05, 0.62, 0.95]).write(to: photo)
        try picture(1_200, 800, [0.55, 0.45, 0.2]).write(to: trip.appending(path: String(localized: "海边.png")))
        try picture(1_200, 800, [0.3, 0.42, 0.6]).write(to: trip.appending(path: String(localized: "山路.png")))
        try Data(String(localized: "这是演示 Mac 上的一份文稿，随便取回来看。\n").utf8).write(to: papers.appending(path: String(localized: "说明.txt")))
        try Data(String(localized: "# 会议记录\n\n- 演示用的，内容是编的。\n").utf8).write(to: papers.appending(path: String(localized: "会议记录.md")))
        // 大一点，看得到进度。
        try Data(count: 60_000_000).write(to: papers.appending(path: String(localized: "大文件（60 MB）.bin")))
        return [photo, trip]
    }

    private static func picture(_ width: Int, _ height: Int, _ hues: [CGFloat]) throws -> Data {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw CocoaError(.fileWriteUnknown) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSGradient(colors: hues.map { NSColor(hue: $0, saturation: 0.6, brightness: 0.9, alpha: 1) })?.draw(in: CGRect(x: 0, y: 0, width: width, height: height), angle: 75)
        NSColor(white: 1, alpha: 0.85).setFill()
        NSBezierPath(ovalIn: CGRect(x: width / 2 - 90, y: height / 3, width: 180, height: 180)).fill()
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage(), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        return png
    }
}

// MARK: 替身

/// 采一块屏。它变了才出一张，和真的采集一样。
final class DemoCapture: ScreenCapturing, @unchecked Sendable {
    private let desktop: DemoDesktop, machine: FakeHostMachine, painter: DemoPainter
    private let onFrame: @Sendable (VideoFrame) -> Void, onState: @Sendable (CaptureState) -> Void
    // 下面几样只在桌面的队列上用。
    private var timer: DispatchSourceTimer?
    private var target: CaptureTarget?
    /// 上一张是第几版，没有就一定要画一张。
    private var shown: Int?
    private var isStoppedByPerson = false

    init(desktop: DemoDesktop, machine: FakeHostMachine, onFrame: @escaping @Sendable (VideoFrame) -> Void, onState: @escaping @Sendable (CaptureState) -> Void) {
        (self.desktop, self.machine, self.onFrame, self.onState) = (desktop, machine, onFrame, onState)
        painter = DemoPainter(desktop: desktop)
    }

    func capture(_ target: CaptureTarget) {
        desktop.queue.async { [self] in
            self.target = target
            shown = nil
            if state != .running { onState(state) }
            timer?.cancel()
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: desktop.queue)
            timer.schedule(deadline: .now(), repeating: 1 / Double(min(60, max(1, target.framesPerSecond))), leeway: .nanoseconds(0))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.activate()
            self.timer = timer
        }
    }

    func rebuild() {
        desktop.queue.async { [self] in
            (shown, isStoppedByPerson) = (nil, false)
            onState(state)
        }
    }

    func stop() {
        desktop.queue.sync {
            timer?.cancel()
            (timer, target) = (nil, nil)
        }
    }

    func stopByPerson() {
        desktop.queue.async { [self] in
            isStoppedByPerson = true
            onState(state)
        }
    }

    func permissionChanged() {
        desktop.queue.async { [self] in
            shown = nil
            onState(state)
        }
    }

    private var state: CaptureState {
        if machine.now.missingPermissions.contains(.screenRecordingDenied) { return .failed(.screenRecordingDenied) }
        return isStoppedByPerson ? .stoppedByPerson : .running
    }

    private func tick() {
        desktop.look()
        // 要看的那块拔掉了，会话马上会换一块。
        guard let target, state == .running, !machine.now.isDisplayAsleep, let screen = desktop.screen(target.display) else { return }
        let version = desktop.version(of: screen.id)
        guard version != shown || desktop.isMoving(on: screen) else { return }
        let shrink = min(1, Double(target.maxWidth ?? .max) / screen.pixels.width)
        let pixels = CGSize(width: Int(screen.pixels.width * shrink) & ~1, height: Int(screen.pixels.height * shrink) & ~1)
        guard let frame = painter.frame(of: screen, pixels: pixels) else { return }
        shown = version
        desktop.pictures[screen.id, default: 0] += 1
        onFrame(frame)
    }
}

private struct DemoCursor: CursorWatching {
    let desktop: DemoDesktop
    func start(onChange: @escaping @Sendable (CursorState) -> Void) { desktop.watchCursor(onChange) }
    func stop() { desktop.watchCursor(nil) }
}

private struct DemoInput: InputInjecting {
    let desktop: DemoDesktop
    func aim(at display: UInt32) { desktop.aim(at: display) }
    func movePointer(to position: PointerPosition, heldButtons: [UInt8]) { desktop.move(to: position) }
    func inject(_ event: InputEvent) { desktop.take(event) }
    func cancelDrag(releasingAt start: PointerPosition) { desktop.cancelDrag() }
}
#endif
