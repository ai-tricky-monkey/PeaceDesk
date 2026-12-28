import AppKit
import PeaceDeskCore
import PeaceDeskLink

/// 那台 Mac 的其他屏，各开在自己的窗口里。跟着主窗口的会话走：断了一起停，连回来一起恢复，主窗口关了一起关。
@MainActor final class ExtraScreens {
    struct Patience {
        /// 在几个窗口之间来回点的时候，帧率不用跟着来回变。
        var untilFrontSettles = Duration.seconds(1)
        /// 换分辨率、重排屏幕时，一块屏会从名单里消失一两秒。
        var untilGone = Duration.seconds(3)
    }

    private struct Opened {
        let screen: ExtraScreen
        let window: ExtraWindowController
        /// 人另外加的第几块，见 `AddedScreen`。
        let slot: Int?
    }

    /// 把窗口带到前面。
    var show: (NSWindowController) -> Void = { _ in }
    /// 接上主窗口也有的那些：剪贴板、拖出文件。
    var equip: (RemoteScreenView) -> Void = { _ in }
    /// 把一张画面拷进剪贴板，再说一句拷好了没有。
    var copyPicture: (ReceivedPicture?, @escaping @MainActor (String) -> Void) -> Void = { _, _ in }
    /// 哪块屏来了一张新画面。在解码的线程上叫，不能在里面等。
    var onPicture: @Sendable (ReceivedPicture) -> Void = { _ in }
    /// 哪几个窗口有人在看，可能变了：开了、关了、缩进程序坞、又放出来。
    var onWatchedChange: () -> Void = {}
    /// 测试时缩短。
    var patience = Patience()

    private let session: RemoteSession
    /// 主窗口里的画面。
    private let main: RemoteScreenView
    private let system: RemoteScreenView.System
    private let sessionPatience: RemoteSession.Patience
    private let realtime: @Sendable (SocketAddress) -> SocketAddress?
    private let openChannel: @Sendable (ChannelOpening.Purpose) async throws -> SecureChannel
    private var opened: [UInt32: Opened] = [:]
    /// 最近在前面的是哪块屏的窗口，0 是主窗口。
    private var front: UInt32 = 0
    /// 上一次把键盘交给了哪块屏，是在哪条连接上说的。没单独打开过应用时是 nil：键盘归谁，由人自己点。
    private var keyboardIsOn: (display: UInt32, since: UInt64?)?
    private var settling: Task<Void, Never>?
    /// 不在名单里了，等一会儿看它回不回来。
    private var vanishing: [UInt32: Task<Void, Never>] = [:]
    /// 刚要的，加好了就开窗口。
    private var arriving: Set<Int> = []
    /// 加的每一块上一次的编号。断得久了重新建过，编号就变了。
    private var known: [Int: UInt32] = [:]
    private var followers: [ModelFollower] = []
    private var focusObserver: (any NSObjectProtocol)?
    private var menuObserver: (any NSObjectProtocol)?
    /// 主窗口关了，什么都不能再打开。
    private var isClosed = false

    private var model: RemoteSessionModel { session.model }

    /// - Parameter openChannel: 在会话之外再开一条通道。
    init(session: RemoteSession, main: RemoteScreenView, system: RemoteScreenView.System, sessionPatience: RemoteSession.Patience, realtime: @escaping @Sendable (SocketAddress) -> SocketAddress?,
         openChannel: @escaping @Sendable (ChannelOpening.Purpose) async throws -> SecureChannel) {
        (self.session, self.main, self.system, self.sessionPatience, self.realtime, self.openChannel) = (session, main, system, sessionPatience, realtime, openChannel)
        main.siblings = { [weak self, unowned main] in self?.pictures(besides: main) ?? [] }
        focusObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: nil) { [weak self] notification in
            let window = notification.object as? NSWindow
            MainActor.assumeIsolated { self?.focusMoved(to: window) }
        }
        // 不管是哪个菜单，打开了就问一次：「只打开一个应用」在里面第几层，这里不用知道。
        menuObserver = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.askForAppWindows() }
        }
        followers = [ModelFollower { [weak self] in self?.followPhase() }, ModelFollower { [weak self] in self?.followDisplays() }, ModelFollower { [weak self] in self?.followAdded() },
                     ModelFollower { [weak self] in self?.divideLine() }, ModelFollower { [weak self] in self?.moveKeyboard() }]
    }

    /// 把这块屏开在新窗口里。已经开着的带到前面来。
    func open(_ id: UInt32) {
        if let window = opened[id]?.window { return show(window) }
        guard !isClosed, model.phase == .connected, let display = model.screensToOpen.first(where: { $0.id == id }) else { return }
        open(display)
    }

    private func open(_ display: DisplayInfo) {
        let id = display.id, slot = model.addedScreens.first { $0.display == id }?.slot, name = model.name(of: display).asLabel
        do {
            let screen = try makeScreen(for: display), window = ExtraWindowController(screen: screen, model: model)
            window.onClose = { [weak self, unowned screen] in self?.close(screen.display, isWanted: true) }
            window.onMinimize = { [weak self] in self?.divideLine() }
            window.onShortcut = { [weak self] in self?.pass($0) }
            window.copyPicture = copyPicture
            window.canPerform = { [main] in (main.window?.windowController as? RemoteWindowController)?.validateMenuItem($0) ?? true }
            let shape = model.wantedScreens.first { $0.slot == slot && $0.app != nil }?.shape
            window.place(for: CGSize(width: display.width, height: display.height), at: shape.map { CGSize(width: $0.width, height: $0.height) },
                         beside: ([main.window] + opened.values.map(\.window.window)).compactMap(\.self))
            opened[id] = Opened(screen: screen, window: window, slot: slot)
            model.openScreens.insert(id)
            // 新开的马上就会到前面。
            front = id
            moveKeyboard()
            divideLine()
            screen.resume()
            show(window)
        } catch {
            if let slot { giveUp(slot) }
            model.notice = String(localized: "没能打开「\(name)」的窗口：\(error.localizedDescription)")
        }
    }

    /// 在多开的窗口里按的，交给主窗口去做。
    private func pass(_ shortcut: PeaceDeskShortcut) {
        // 它正等人回答，例如「还有东西没传完」。在它自己那里按不动，从这里也不能绕过去。
        guard main.window?.attachedSheet == nil else { return showMain() }
        bringMainForward(for: shortcut)
        main.onShortcut(shortcut)
        // 缩在程序坞里变成了小窗，不放出来人看不见。先变完再放，两个动画不会撞上。
        if shortcut == .toggleMini, main.window?.isMiniaturized == true { showMain() }
    }

    /// 换屏、文件、还差一步的终端，都出在主窗口里。它可能被盖着，也可能缩在程序坞里，不带到前面来就像没按一样。
    private func bringMainForward(for shortcut: PeaceDeskShortcut) {
        let hasSomethingToShow = switch shortcut {
        // 小窗本来就浮在最上面。它不接键盘，带过来的话，人正打着的字就断了。
        case .showDisplay(let number): !model.isMini && model.screenChoices.indices.contains(number - 1)
        case .toggleFiles: model.isMini || !model.files.isShown
        case .openTerminal: !TerminalPanel.canOpenAtOnce(model)
        default: false
        }
        if hasSomethingToShow { showMain() }
    }

    private func showMain() { if let window = main.window?.windowController { show(window) } }

    /// 换到这台 Mac 时该到前面来的窗口：最近用过的那个，缩在程序坞里的跳过。全缩着是 nil。
    func windowToBringForward(main: NSWindowController) -> NSWindowController? {
        let others = opened.sorted { $0.key < $1.key }.map(\.value.window), byUse: [NSWindowController?] = [opened[front]?.window, main] + others
        return byUse.compactMap(\.self).first { $0.window?.isMiniaturized == false }
    }

    /// 有窗口没缩在程序坞里，主窗口不算。
    var isWatched: Bool { opened.values.contains { !$0.window.isMinimized } }

    /// 人刚把这块屏开在新窗口里，正等着看。断了以后自己重新开的不算。
    func isWaitedFor(_ id: UInt32?) -> Bool { id.flatMap { opened[$0] }?.screen.picture == .waiting }

    private func askForAppWindows() { if model.phase == .connected, model.offersToOpenApps { session.send(.listAppWindows) } }

    /// 把这个应用窗口单独打开：那台 Mac 给它加一块屏，搬过去，好了才有窗口。
    func open(_ window: AppWindow, on local: LocalScreen) {
        guard let slot = model.wantedScreens.first(where: { $0.window == window.id })?.slot else { return add(window.screenShape(on: local), for: window) }
        // 已经单独开着的带到前面来。还在搬的，搬好了就开。
        if let display = model.addedScreens.first(where: { $0.slot == slot })?.display { open(display) }
    }

    /// 给那台 Mac 再加一块屏。建一块要一两秒，好了才有窗口。
    /// - Parameter window: 这块屏只给它用。
    func add(_ shape: VirtualDisplayShape, for window: AppWindow? = nil) {
        guard !isClosed, model.phase == .connected, model.canAddScreen,
              let slot = (1...AddedScreen.most).first(where: { slot in !model.wantedScreens.contains { $0.slot == slot } }) else { return }
        arriving.insert(slot)
        model.wantedScreens.append(AddedScreen(slot: slot, shape: shape, window: window?.id, app: window?.app))
    }

    /// 不要这一块了，那台 Mac 会撤掉它。
    private func giveUp(_ slot: Int) {
        arriving.remove(slot)
        known[slot] = nil
        // 那边还没听到，人可能又加了一块，不能把上一块当成它。
        model.addedScreens.removeAll { $0.slot == slot }
        model.wantedScreens.removeAll { $0.slot == slot }
    }

    /// 主窗口关了：一起关掉，以后也不能再开。
    func close() {
        isClosed = true
        followers = []
        settling?.cancel()
        for observer in [focusObserver, menuObserver] { observer.map(NotificationCenter.default.removeObserver) }
        (focusObserver, menuObserver) = (nil, nil)
        // 加的屏等那台 Mac 锁了屏再撤：现在就撤，上面的窗口会跑到它自己的显示器上给人看见。
        for id in opened.keys { close(id, keepsScreen: true, isWanted: true) }
    }

    /// - Parameters:
    ///   - keepsScreen: 人另外加的屏跟着窗口一起撤，除非说了留着。
    ///   - isWanted: 人自己要关的。不是的话，他正用着的窗口没了，为什么却写在主窗口里：它可能被盖着，也可能缩在程序坞里，要带到前面来。
    private func close(_ id: UInt32, keepsScreen: Bool = false, isWanted: Bool = false) {
        guard let entry = opened.removeValue(forKey: id) else { return }
        let isMissed = !isWanted && entry.window.window.map(system.isFocused) == true
        vanishing.removeValue(forKey: id)?.cancel()
        model.openScreens.remove(id)
        entry.screen.pause()
        entry.window.close()
        if let slot = entry.slot, !keepsScreen { giveUp(slot) }
        divideLine()
        if isMissed { showMain() }
        // 正在关的窗口要留到它关完，这里放手得太早会崩。
        Task { withExtendedLifetime(entry) {} }
    }

    private func makeScreen(for display: DisplayInfo) throws -> ExtraScreen {
        let input = session.input
        let screen = ExtraScreen(display: display.id, name: model.name(of: display), request: model.request, view: try PictureView(), system: system, patience: sessionPatience,
                                 dial: { [openChannel] in try await openChannel(.screen($0)) }, realtime: realtime, onPicture: onPicture) { [weak self] in self?.pictureFailed(on: $0.display, because: $1) }
        let view = screen.screen
        // 键鼠和主窗口走同一条路，先后不会乱。
        view.onInput = { [main] in main.onInput($0) }
        view.onPointerMove = { [unowned view] x, y in input.movePointer(to: PointerPosition(sequence: view.pointerSequence, x: x, y: y, display: view.pointerDisplay)) }
        view.onHint = { [model] in model.inputHint = $0 }
        (view.capturesSystemShortcuts, view.cursor) = (main.capturesSystemShortcuts, main.cursor)
        view.siblings = { [weak self, unowned view] in self?.pictures(besides: view) ?? [] }
        equip(view)
        return screen
    }

    private func pictures(besides view: RemoteScreenView) -> [RemoteScreenView] { ([main] + opened.values.map(\.screen.screen)).filter { $0 !== view } }

    // MARK: 跟着主会话走

    private func followPhase() {
        switch model.phase {
        case .connecting, .reconnecting: for entry in opened.values { entry.screen.pause() }
        case .connected: for entry in opened.values { entry.screen.resume() }
        case .ended:
            for id in opened.keys { close(id) }
            // 还没加好的也不要了。
            (arriving, known, model.wantedScreens) = ([], [:], [])
        }
    }

    private func followDisplays() {
        let displays = model.displays, added = model.addedScreens
        // 主窗口换过来看这一块了，不用两个窗口看同一块。它要的虚拟屏还没建好、先看一眼真的屏，不算：一会儿就换走了，关掉的窗口却不会自己回来。
        if let showing = model.showing, !model.awaitsVirtualDisplay { close(showing, keepsScreen: true) }
        for (id, entry) in opened {
            if let display = displays.first(where: { $0.id == id }) {
                vanishing.removeValue(forKey: id)?.cancel()
                entry.screen.name = model.app(on: entry.slot) ?? display.name
            } else if let slot = entry.slot, !added.contains(where: { $0.slot == slot }) {
                // 断得久了，那台 Mac 正在重新建，见 `followAdded`。
                vanishing.removeValue(forKey: id)?.cancel()
            } else if vanishing[id] == nil {
                vanishing[id] = Task { [weak self, patience] in
                    try? await Task.sleep(for: patience.untilGone)
                    if !Task.isCancelled { self?.displayVanished(id) }
                }
            }
        }
    }

    /// 加的屏建好了，重新建了，还是没建成，都由那台 Mac 说。
    private func followAdded() {
        let displays = model.displays
        for slot in model.wantedScreens.map(\.slot) {
            guard let state = model.addedScreens.first(where: { $0.slot == slot }) else { continue }
            let window = opened.first { $0.value.slot == slot }?.key
            if let id = state.display {
                // 正在主窗口里看的也要跟过去，不然应用搬到了一块哪个窗口里都没有的屏上。锁着时先不跟，输密码的地方在主屏上。
                if window == nil, let old = known[slot], old != id, old == model.request.display {
                    guard model.screen == .unlocked else { continue }
                    model.request.display = id
                }
                known[slot] = id
            }
            // 那边换了标签页。重新连上时、再点一次时，都要说现在这一个。
            if !arriving.contains(slot), let now = state.window, let index = model.wantedScreens.firstIndex(where: { $0.slot == slot && $0.window != nil && $0.window != now }) { model.wantedScreens[index].window = now }
            switch (state.display, window) {
            case (nil, _) where state.problem != nil || arriving.contains(slot) && model.app(on: slot) != nil:
                let notice = appIsGone(from: slot, because: state.problem, closing: window != nil)
                // 应用多半是人自己在那边关掉的，主窗口不用出来。
                if let window { close(window, isWanted: state.problem == .windowClosed) } else { giveUp(slot) }
                model.notice = notice
            case (nil, let window?): displayVanished(window)
            case (nil, nil):
                // 已经加好、正在主窗口里看的没了，主窗口自己会换一块。
                if arriving.contains(slot) { model.notice = String(localized: "那台 Mac 没能另建一块屏幕，可以再试一次") }
                giveUp(slot)
            case (let id?, let window?): if id != window { move(window, to: id) }
            case (let id?, nil):
                guard arriving.contains(slot), let display = displays.first(where: { $0.id == id }) else { continue }
                // 刚加好的，人不可能已经选了它在主窗口里看：是以前看过的一块碰巧也用这个编号。等主窗口换回去再开。
                guard id != model.showing else {
                    model.request.display = nil
                    continue
                }
                arriving.remove(slot)
                if opened[id] == nil { open(display) }
            }
        }
    }

    /// 单独打开的应用没有了，或者没能搬过来，跟人怎么说。
    private func appIsGone(from slot: Int, because problem: AddedScreenProblem?, closing hasWindow: Bool) -> String {
        let name = model.app(on: slot)?.asLabel ?? ""
        return switch problem {
        case .windowClosed where hasWindow: String(localized: "「\(name)」在那台 Mac 上关掉了，这边的窗口也关了")
        case .windowClosed: String(localized: "「\(name)」在那台 Mac 上关掉了")
        case .windowCannotMove: String(localized: "没能把「\(name)」搬过来：正在全屏的、没有响应的窗口搬不动")
        default: String(localized: "没能把「\(name)」搬过来，可以再试一次")
        }
    }

    /// 重新建的那块编号变了，窗口接着用。
    private func move(_ old: UInt32, to new: UInt32) {
        guard opened[new] == nil, let entry = opened.removeValue(forKey: old) else { return }
        vanishing.removeValue(forKey: old)?.cancel()
        entry.screen.pause()
        entry.screen.display = new
        opened[new] = entry
        model.openScreens.remove(old)
        model.openScreens.insert(new)
        if front == old {
            front = new
            moveKeyboard()
        }
        divideLine()
        if model.phase == .connected { entry.screen.resume() }
    }

    private func displayVanished(_ id: UInt32) {
        vanishing[id] = nil
        // 一块都不剩多半是显示器睡了，画面先留着。
        guard let entry = opened[id], !model.displays.isEmpty else { return }
        let name = entry.screen.name.asLabel, isApp = model.app(on: entry.slot) != nil
        close(id)
        // 应用还开着，没了的只是给它加的那块屏。
        model.notice = isApp ? String(localized: "「\(name)」的画面断了，它的窗口已经关掉，可以再打开一次") : String(localized: "「\(name)」不在那台 Mac 上了，它的窗口已经关掉")
    }

    private func pictureFailed(on id: UInt32, because error: LinkError?) {
        guard let entry = opened[id] else { return }
        let name = entry.screen.name.asLabel
        close(id)
        if case .identity(let reason) = error {
            // 看着看着断了的，自己重新连时也可能要按指纹。
            model.notice = entry.screen.picture == .waiting ? String(localized: "没能打开「\(name)」的窗口：\(reason)") : String(localized: "「\(name)」的窗口已经关掉：\(reason)")
        } else {
            // 人另外加的那块跟着窗口撤了，没有可以换过去看的。
            model.notice = entry.slot != nil ? String(localized: "「\(name)」的画面过不来，它的窗口已经关掉")
                : model.hasSeveralScreens ? String(localized: "「\(name)」的画面过不来，它的窗口已经关掉。可以在「屏幕」里换过去看") : String(localized: "「\(name)」的画面过不来，它的窗口已经关掉。可以在「显示」里换过去看")
        }
    }

    // MARK: 几个窗口怎么分

    private func focusMoved(to window: NSWindow?) {
        // 设备列表、设置到了前面，几块屏之间谁先谁后没有变。
        guard let window, let id = window === main.window ? 0 : opened.first(where: { $0.value.window.window === window })?.key, id != front else { return }
        front = id
        moveKeyboard()
        settling?.cancel()
        settling = Task { [weak self, patience] in
            try? await Task.sleep(for: patience.untilFrontSettles)
            if !Task.isCancelled { self?.divideLine() }
        }
    }

    /// 单独打开过应用以后，那台 Mac 的键盘跟着前面的窗口换屏。不说的话，打的字会进上一个窗口里的应用，眼前却看不见。
    private func moveKeyboard() {
        // 这几样都要读到，变了才会再来一遍。换一条连接 `step` 一定会变：在旧的那条上刚说的，那边可能没听到，要再说一次。
        let showing = model.showing, isConnected = model.phase == .connected, isApp = model.app(on: opened[front]?.slot) != nil, _ = model.step
        guard isConnected, let display = opened[front] == nil ? showing : front, isApp || keyboardIsOn != nil else { return }
        let now = (display, session.connectedAt)
        if let keyboardIsOn, keyboardIsOn == now { return }
        keyboardIsOn = now
        session.send(.focusFrontWindow(display: display))
    }

    /// 几块屏的画面走同一条线路，也用同一个编码器：在前面的多给，其余的平分剩下的。
    private func divideLine() {
        let request = model.request, visible = (request.isWatching ? [0] : []) + opened.filter { !$0.value.window.isMinimized }.keys.sorted()
        let front = visible.contains(front) ? front : visible.first
        func share(of id: UInt32) -> Double? { Self.share(isFront: id == front, among: visible.count) }
        session.share = share(of: 0)
        for (id, entry) in opened {
            var request = request
            (request.display, request.virtualDisplay, request.isWatching, request.share) = (id, nil, visible.contains(id), share(of: id))
            entry.screen.request = request
        }
        onWatchedChange()
    }

    /// 占线路的几成。只有一个窗口在看时不分，nil 就是照旧。
    nonisolated static func share(isFront: Bool, among visible: Int) -> Double? { visible < 2 ? nil : isFront ? 0.7 : 0.3 / Double(visible - 1) }
}

extension RemoteSessionModel {
    /// 要了一块虚拟屏，那台 Mac 还没建好，先给看真的屏。
    var awaitsVirtualDisplay: Bool {
        request.virtualDisplay != nil && features.contains(.virtualDisplay) && !problems.contains(.virtualDisplayFailed) && displays.first { $0.id == showing }?.isVirtual == false
    }

    /// 能开在新窗口里的几块屏。主窗口正在看的、已经开着的不算。
    var screensToOpen: [DisplayInfo] {
        guard abilities.contains(.extraScreens), displays.count > 1, hasRoomForWindow else { return [] }
        return displays.prefix(16).filter { $0.id != showing && !openScreens.contains($0.id) }
    }

    /// 那台 Mac 能不能另外加屏。
    var offersToAddScreen: Bool { abilities.isSuperset(of: [.extraScreens, .addsScreens]) }
    var canAddScreen: Bool { offersToAddScreen && wantedScreens.count < AddedScreen.most && hasRoomForWindow }

    /// 正在加的也算上，加好了马上要用。
    private var hasRoomForWindow: Bool {
        openScreens.count + wantedScreens.count(where: { wanted in !addedScreens.contains { $0.slot == wanted.slot } }) < ScreenWelcome.maxScreens
    }
}
