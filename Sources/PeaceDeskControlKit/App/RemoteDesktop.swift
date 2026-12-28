import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskMedia
import PeaceDeskShare
import Foundation
import Observation
import Synchronization

/// 一个远程窗口背后的全部：会话、画面、键鼠、声音、剪贴板和文件。
@MainActor final class RemoteDesktop {
    /// 本机的设备。测试时换成替身。
    @MainActor struct Devices {
        var screen = RemoteScreenView.System.live
        var makePicture: @MainActor (_ onPresented: @escaping @Sendable (ReceivedPicture, UInt64) -> Void) throws -> PictureView = { try PictureView(onPresented: $0) }
        /// 窗口现在在哪块屏上。
        var localScreen: @MainActor (NSWindow?) -> LocalScreen = { LocalScreen($0?.screen ?? .main) }
        /// 窗口换了屏，过这么久没再换才算停下。
        var screenSettling = Duration.seconds(2)
        var makePlayer: () throws -> AudioStreamPlayer = { try AudioStreamPlayer() }
        var pasteboard = NSPasteboard.Name.general
        var clipboardFiles = ClipboardFolder.inCaches(for: .general)
        var deliveredCopies = DeliveredCopies.live
        var drag = DragOut.System.live
        var downloads = URL.downloadsDirectory
        var reveal: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    }

    let model: RemoteSessionModel
    let session: RemoteSession
    /// 显示画面、收键鼠，铺满远程窗口。
    let screen: RemoteScreenView
    let picture: PictureView
    /// 那台 Mac 的其他屏，各开一个窗口。
    let extraScreens: ExtraScreens

    private let meter = PictureMeter()
    private let firstPicture = FirstPicture()
    /// 关掉屏幕以后的第一张：它来了，屏幕就是又亮了。
    private let pictureAfterScreenOff = FirstPicture()
    private let sound: RemoteSound
    private let clipboard: RemoteClipboard
    private let pasteboard: NSPasteboard.Name
    let files: RemoteFiles
    private let dragOut: DragOut
    private let sideChannels: SideChannels
    /// 不归这里管的动作，交给应用。
    private let onAction: (SessionAction) -> Void
    private var following: Task<Void, Never>?
    private var followers: [ModelFollower] = []
    /// 窗口现在在哪块屏上，和它停稳时在的那块。
    private let findLocalScreen: @MainActor (NSWindow?) -> LocalScreen
    private var localScreen: LocalScreen
    private let screenSettling: Duration
    private var settling: Task<Void, Never>?
    private var screenObservers: [any NSObjectProtocol] = []
    /// 这台 Mac 的剪贴板怎么共用，人还没选过。
    private var needsClipboardChoice: Bool
    /// 窗口关了，什么都不能再打开。
    private var isClosed = false
    /// 放大着看的是哪块屏。
    private var magnifiedDisplay: UInt32?

    /// 没有能用的显卡，或者造不出解码器时抛错。
    init(host: SavedHost, path: RemoteSession.Path, patience: RemoteSession.Patience = .init(), devices: Devices = .init(),
         onAction: @escaping (SessionAction) -> Void, onPhase: @escaping (ConnectionPhase) -> Void) throws {
        let localScreen = devices.localScreen(nil)
        var request = host.request.fitted(to: localScreen, displays: [], showing: nil)
        request.isWatching = true
        let model = RemoteSessionModel(id: host.id, hostName: host.name, request: request), sideChannels = SideChannels(path: path)
        (model.sendsClipboard, model.receivesClipboard) = (host.clipboard?.sends ?? false, host.clipboard?.receives ?? false)
        model.isNameGiven = host.givenName != nil
        let noticeScreenOn: @Sendable (ReceivedPicture) -> Void = { [pictureAfterScreenOff] picture in
            if pictureAfterScreenOff.isIt(picture) { Task { @MainActor in if !pictureAfterScreenOff.isAwaited { model.isScreenOff = false } } }
        }
        let picture = try devices.makePicture { [meter, firstPicture] picture, time in
            meter.presented(picture, at: time)
            noticeScreenOn(picture)
            guard firstPicture.isIt(picture) else { return }
            // 轮到主线程时，这次会话可能已经结束，又从头等起了。
            Task { @MainActor in if !firstPicture.isAwaited { model.hasPicture = true } }
        }
        let screen = RemoteScreenView(picture: picture, pictureRect: { picture.convert(picture.pictureRect, to: picture.superview) }, system: devices.screen)
        let sound = RemoteSound(player: try devices.makePlayer()) { error in
            Task { @MainActor in model.notice = String(localized: "这台 Mac 的声音设备打不开，听不到那边的声音：\(error.localizedDescription)") }
        }
        (self.model, self.picture, self.screen, self.sound, self.sideChannels, self.onAction) = (model, picture, screen, sound, sideChannels, onAction)
        (findLocalScreen, screenSettling, needsClipboardChoice) = (devices.localScreen, devices.screenSettling, host.clipboard == nil)
        self.localScreen = localScreen
        pasteboard = devices.pasteboard
        session = RemoteSession(model: model, path: path, patience: patience, onPicture: { picture.show($0) }, onSound: { sound.receive($0, at: $1) },
                                onCursor: { screen.cursor = $0 })
        extraScreens = ExtraScreens(session: session, main: screen, system: devices.screen, sessionPatience: patience, realtime: path.realtime) { try await sideChannels.open($0) }
        // 人可能在另外开的窗口里接着用，主窗口盖着，一张都不画。
        extraScreens.onPicture = noticeScreenOn
        files = RemoteFiles(model: model.files, downloads: devices.downloads, inbox: devices.clipboardFiles.forDraggedPictures, reveal: devices.reveal) {
            try await Self.openFiles(model, through: sideChannels)
        }
        clipboard = RemoteClipboard(model: model, pasteboard: devices.pasteboard, folder: devices.clipboardFiles, delivered: devices.deliveredCopies, files: files.client,
                                    open: { try await sideChannels.open($0) },
                                    send: { [input = session.input] in input.send($0) })
        dragOut = DragOut(folder: devices.clipboardFiles, system: devices.drag, list: { [client = files.client] in try await client.list($0) },
                          fetch: { [client = files.client] in try await client.fetch($0, into: $1, progress: $2) },
                          taken: { [weak session, weak screen] in
                              session?.send(.takeDrag($0))
                              // 接下来是在这台 Mac 上拖，按键也该归它：⌘Tab 切到别的应用，Esc 取消。放下以后接着控制。
                              screen?.everyPicture.forEach { $0.pauseControlling() }
                          }, released: { [weak screen] in screen?.everyPicture.forEach { $0.takeControlWhenReady() } }, show: { model.copiedFiles = $0 }, notify: { model.notice = $0 })
        connectScreen()
        session.completeStatistics = { [meter, sound, files] statistics, seconds in
            let (shown, latency) = meter.take(encode: Double(statistics.host.encodeMicroseconds) / 1_000)
            statistics.shownFrames = Int((Double(shown) / seconds).rounded())
            statistics.latency = latency
            statistics.soundBuffer = sound.bufferedMilliseconds
            files.adjustSpeed(roundTrip: statistics.roundTrip, loss: statistics.loss)
        }
        model.perform = { [weak self] in self?.perform($0) }
        screenObservers = [NSWindow.didChangeScreenNotification, NSWindow.didDeminiaturizeNotification, NSApplication.didChangeScreenParametersNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                let window = notification.object as? NSWindow
                MainActor.assumeIsolated { if let self, window == nil || window === self.screen.window { self.localScreenChanged() } }
            }
        }
        followers = [ModelFollower { [weak self] in self?.handOverControl() }, ModelFollower { [weak self] in self?.followDisplays() }, ModelFollower { [weak self] in self?.forgetMagnification() }, ModelFollower { [weak self] in self?.makeRoomForPicture() },
                     ModelFollower { [weak self] in self?.noticeScreenOff() }, ModelFollower { [weak self] in self?.askAboutClipboard() }, ModelFollower { [weak self] in if self?.model.isMini == false { self?.localScreenChanged() } }]
        following = Task { [weak self, model] in
            for await phase in Observations({ model.phase }) {
                guard let self else { return }
                phaseChanged(phase)
                onPhase(phase)
            }
        }
    }

    /// 主动断开，并停下这个窗口的一切。
    func close() async {
        isClosed = true
        // 要在停下控制之前：不然人刚在那边复制的文件会开始取，紧接着又停掉，这台 Mac 剪贴板里的就白白没了。
        clipboard.stopFiles()
        screen.isControlling = false
        extraScreens.close()
        followers = []
        settling?.cancel()
        screenObservers.forEach(NotificationCenter.default.removeObserver)
        files.close()
        clipboard.share(ClipboardDirections())
        sound.setPlaying(false)
        await session.disconnect()
        sideChannels.close()
        following?.cancel()
    }

    private func connectScreen() {
        let input = session.input
        screen.onInput = { [model, clipboard, dragOut, pictureAfterScreenOff] in
            if case .gesture = $0, !model.abilities.contains(.trackpadGestures) { return }
            // 屏幕关着时，点一下、按一个键才点亮。滚动不用先点就能送过去，人多半是在滚别的应用，鼠标正好在画面上。
            if case .scroll = $0, model.isScreenOff { return }
            clipboard.paste.noteSent($0)
            if $0.isPress { pictureAfterScreenOff.countFromNow() }
            input.send(dragOut.sending($0))
        }
        screen.onLeftDrag = { [dragOut, unowned screen] in dragOut.dragged($0, in: screen) }
        session.onDrag = { [dragOut, model] in if model.abilities.contains(.dragsFiles) { dragOut.offered($0) } }
        screen.holdsBack = { [clipboard] in clipboard.paste.holdsBack($0, $1) }
        screen.onPointerMove = { [unowned screen] x, y in input.movePointer(to: PointerPosition(sequence: screen.pointerSequence, x: x, y: y, display: screen.pointerDisplay)) }
        screen.onControllingChange = { [model, clipboard] in
            model.isControlling = $0
            clipboard.isInUse = $0
        }
        extraScreens.equip = { [clipboard, dragOut] view in
            view.holdsBack = { clipboard.paste.holdsBack($0, $1) }
            view.onLeftDrag = { [unowned view] in dragOut.dragged($0, in: view) }
            view.onControllingChange = { [note = view.onControllingChange] in
                note($0)
                clipboard.isInUse = $0
            }
        }
        extraScreens.copyPicture = { [pasteboard] in PictureCopier.copy($0, to: pasteboard, say: $1) }
        extraScreens.onWatchedChange = { [weak self] in self?.makeRoomForPicture() }
        screen.onHint = { [model] in model.inputHint = $0 }
        screen.onLeave = { [model] in model.leftHoldingCommand = $0 }
        screen.canControl = { [weak self] in self?.canControl ?? false }
        picture.onPictureSizeChange = { [model] in model.pictureSize = $0 }
        // 窗口关掉之后，正在解的最后一张画面还可能送到。
        picture.onPictureRectChange = { [weak screen] _ in if let screen { screen.window?.invalidateCursorRects(for: screen) } }
        screen.magnifier = PictureMagnifier(picture: picture, stage: screen)
    }

    private func perform(_ action: SessionAction) {
        switch action {
        case .show(let request):
            // 窗口挪到另一块屏上，大小和帧率要一起换。帧率等停稳了再改，那边又得重建一次。
            if request.followsWindow { measureLocalScreen() }
            // 要跟着屏幕改的先一起改好，只发一条。写回去会再走到这里。
            let fitted = fitted(request)
            guard fitted == request else { return model.request = fitted }
            session.send(.show(request))
            updateServices()
        case .openScreen(let id): extraScreens.open(id)
        case .addScreen(let shape): extraScreens.add(shape)
        case .openAppWindow(let window): extraScreens.open(window, on: findLocalScreen(screen.window))
        case .shareClipboard:
            needsClipboardChoice = false
            updateServices()
        case .reconnect: session.reconnect()
        case .switchInputSource: session.send(.switchInputSource)
        case .lockScreen: session.send(.lockScreen)
        case .coverScreen(let covers): session.send(.setScreenCover(isOn: covers))
        case .rememberScreenCover: break
        case .rebuildPicture: session.send(.rebuildPicture)
        case .copyPicture: PictureCopier.copy(currentPicture, to: pasteboard) { [model] in model.notice = $0 }
        case .startControlling: screen.isControlling = true
        case .stopControlling: screen.isControlling = false
        case .revokeTerminal: session.send(.revokeTerminal)
        case .setLockDelay(let seconds): session.send(.setLockDelay(seconds: seconds))
        case .power(let command): session.send(.power(command))
        case .fetchCopiedFiles: clipboard.fetchCopiedFiles()
        case .openTerminal, .authorizeTerminal, .openAccessibilitySettings, .openScreenSharing, .copyUnlockCommand, .letTerminalWriteClipboard, .startHostApp, .toggleFullScreen, .toggleMini, .disconnect, .showPorts,
             .showNextMac: break
        }
        onAction(action)
    }

    // MARK: 跟着连接走

    private func phaseChanged(_ phase: ConnectionPhase) {
        switch phase {
        case .connecting:
            forgetPicture()
            // 重新连一次，就当是又想控制了。
            screen.wantsControl = true
            // 开会话之前就算好，那边不用先照旧的大小建一遍虚拟屏。
            measureLocalScreen()
        case .connected: break
        case .reconnecting:
            screen.pauseControlling()
            // 系统要过很久才会发现这些连接也断了。先关掉，恢复后马上换新的接着传。
            sideChannels.closeAll()
        case .ended:
            forgetPicture()
            clipboard.stopFiles()
        }
        updateServices()
    }

    /// 从头等第一张画面。断线重连不算：旧的还在屏幕上。
    private func forgetPicture() {
        screen.pauseControlling()
        firstPicture.wait()
        picture.clear()
        screen.cursor = nil
        (model.hasPicture, model.isScreenOff, model.asksAboutClipboard) = (false, false, false)
    }

    /// 那台 Mac 此刻的画面。换了新的连接，眼前的还是断开前的，要等新的一张来。原来那条自己恢复的不用等：那边没动静，就不会再送一张。
    private var currentPicture: ReceivedPicture? {
        guard model.showsCurrentPicture, let connectedAt = session.connectedAt else { return nil }
        return picture.latestPicture.flatMap { $0.completedAt >= connectedAt ? $0 : nil }
    }

    /// 它关了屏就不再送画面，眼前的停在关之前。要等新的一张来，才算又亮了。
    ///
    /// 关之前送出来的几张还在路上，两秒内到的不算。人按了键就不用再等：那一下会把屏幕点亮。
    private func noticeScreenOff() {
        guard model.powerCommand == .sleepDisplay, model.powerProgress == .started else { return }
        pictureAfterScreenOff.wait(from: LinkClock.now() + 2_000_000)
        model.isScreenOff = true
    }

    /// 连着，画面也在眼前，才谈得上控制。小窗只看。
    private var canControl: Bool { model.phase == .connected && model.hasPicture && !model.isMini }

    /// 画面一出来就能打字，不用先点一下。
    private func handOverControl() { if canControl { screen.takeControlWhenReady() } else { screen.pauseControlling() } }

    /// 要等看得见那台 Mac 才问，不然不知道在问什么。
    private func askAboutClipboard() {
        if model.hasPicture, needsClipboardChoice, model.features.contains(.clipboard) { model.asksAboutClipboard = true }
    }

    /// 换了一块屏看，或者断了线：放大着的不是原来那一处了。
    private func forgetMagnification() {
        let display = model.phase == .connected ? model.showing : nil
        guard display != magnifiedDisplay else { return }
        magnifiedDisplay = display
        screen.magnifier?.forget()
    }

    // MARK: 跟着屏幕走

    private func fitted(_ request: StreamRequest) -> StreamRequest { request.fitted(to: localScreen, displays: model.displays, showing: model.showing) }

    private func followDisplays() { model.request = fitted(model.request) }

    /// 拖着窗口经过几块屏时会连着来。虚拟屏每改一次大小，那边都要重建一次，所以等它停下再算。
    private func localScreenChanged() {
        settling?.cancel()
        settling = Task { [weak self, screenSettling] in
            try? await Task.sleep(for: screenSettling)
            if !Task.isCancelled { self?.measureLocalScreen() }
        }
    }

    private func measureLocalScreen() {
        // 小窗常常单独放在另一块屏上，最小化的窗口不在任何一块屏上，都照原来的。
        guard !model.isMini, screen.window?.isMiniaturized != true else { return }
        localScreen = findLocalScreen(screen.window)
        model.request = fitted(model.request)
    }

    /// 声音、剪贴板和文件该是什么样，由连接和设置决定。
    private func updateServices() {
        // 关窗口时连接状态也在变，迟到的通知不能把刚关掉的又打开：打开了就再也没人关。
        guard !isClosed else { return }
        let isConnected = model.phase == .connected, request = model.request
        // 断线时不关声音设备：蓝牙耳机一开一关要停顿好一会儿，恢复后开头的声音就听不到了。
        var isOpen = isConnected
        if case .reconnecting = model.phase { isOpen = true }
        sound.setPlaying(isOpen && request.playsSound)
        clipboard.share(isConnected ? ClipboardDirections(sendsLocalChanges: model.sendsClipboard, appliesRemoteChanges: model.receivesClipboard) : ClipboardDirections())
        makeRoomForPicture()
    }

    /// 没断线也可能换了路：重新连一次时，那台 Mac 可能改从另一种网络连得到。
    private func makeRoomForPicture() {
        // 主窗口缩进了程序坞，人可能还在另外开的窗口里打字。
        let isWatching = model.request.isWatching || extraScreens.isWatched
        files.makeRoomForPicture(model.phase == .connected && isWatching, isLocal: model.route?.kind == .localNetwork)
    }

    /// 断线恢复以后接着传的，连接用的证书可能已经过期，人又不在。停在那里等他按指纹，不能算失败：几个小时后他回来，要自己找到原文件再传一遍。
    private static func openFiles(_ model: RemoteSessionModel, through sideChannels: SideChannels) async throws -> SecureChannel {
        var needsOwner = false
        while true {
            try await waitUntilConnected(model, andConfirmed: needsOwner)
            do { return try await sideChannels.open(.files) } catch let error as LinkError where error == .ownerNeeded && model.files.transfers.contains(where: { $0.state == .waitingToResume }) {
                needsOwner = true
            }
        }
    }

    /// - Parameter andConfirmed: 还要等人按过指纹。
    private static func waitUntilConnected(_ model: RemoteSessionModel, andConfirmed needsOwner: Bool) async throws {
        for await (phase, waitsForOwner) in Observations({ (model.phase, model.waitsForOwner) }) {
            switch phase {
            case .connected where !needsOwner || !waitsForOwner: return
            case .connecting, .connected, .reconnecting: continue
            case .ended: throw SessionEnded()
            }
        }
        throw CancellationError()
    }
}

/// 断开了，不会再自己连上。再传一次会不会接着传，由传的一方说：有的要从头来。
struct SessionEnded: LocalizedError {
    var errorDescription: String? { String(localized: "已经和那台 Mac 断开") }
}

extension InputEvent {
    /// 按下了键或者鼠标。松开、移动和滚动不算。
    fileprivate var isPress: Bool {
        switch self {
        case .key(_, isDown: true, _, _), .button(_, isDown: true, _, _, _), .capsLockKey(isDown: true): true
        case .key, .button, .capsLockKey, .scroll, .gesture, .releaseAll, .pointerRested: false
        }
    }
}

/// 第一张画面到了屏幕上没有。上屏的消息来自系统的线程。
private final class FirstPicture: Sendable {
    /// 从什么时候起等，nil 表示已经等到了。
    private let since = Mutex<UInt64?>(LinkClock.now())

    var isAwaited: Bool { since.withLock { $0 != nil } }

    /// 已经在等就接着等：重新算起的话，刚到的那张会被当成旧的，而那边的画面不动就不会再来一张。
    func wait() { since.withLock { $0 = $0 ?? LinkClock.now() } }

    /// 不管等到过没有，都从这一刻起重新等。
    func wait(from start: UInt64) { since.withLock { $0 = start } }

    /// 还在等的话，从现在起来的就算。
    func countFromNow() { since.withLock { $0 = $0.map { min($0, LinkClock.now()) } } }

    /// 等的就是这一张，只答应一次。上一次会话剩下的不算。
    func isIt(_ picture: ReceivedPicture) -> Bool {
        since.withLock {
            guard let start = $0, picture.completedAt >= start else { return false }
            $0 = nil
            return true
        }
    }
}

/// 会话之外开着的通道：剪贴板和文件。
private final class SideChannels: Sendable {
    private struct Weak { weak var channel: SecureChannel? }
    private struct State { var opened: [Weak] = [], isClosed = false }

    private let path: RemoteSession.Path
    private let state = Mutex(State())

    init(path: RemoteSession.Path) { self.path = path }

    func open(_ purpose: ChannelOpening.Purpose) async throws -> SecureChannel {
        let channel = try await path.open(purpose)
        let isTooLate = state.withLock { state in
            state.opened.removeAll { $0.channel?.isClosed != false }
            state.opened.append(Weak(channel: channel))
            return state.isClosed
        }
        // 窗口关掉时正在打开的那条，打开了也没人管。
        guard !isTooLate else {
            channel.close()
            throw CancellationError()
        }
        return channel
    }

    func closeAll() {
        for entry in state.withLock({ exchange(&$0.opened, with: []) }) { entry.channel?.close() }
    }

    /// 全部关掉，以后也不能再开。
    func close() {
        state.withLock { $0.isClosed = true }
        closeAll()
    }
}
