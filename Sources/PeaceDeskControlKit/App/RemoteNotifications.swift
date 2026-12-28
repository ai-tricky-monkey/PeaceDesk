import AppKit
import PeaceDeskCore
import PeaceDeskLink

/// 那台 Mac 上有了结果，人又没在看，就在这台 Mac 上叫他一声：终端响铃了、停下来了，文件传完了。
@MainActor final class RemoteNotifications {
    /// 那边可以一直响，同一个终端这么久才叫一次。
    private static let quiet = Duration.seconds(10)
    /// 比这快的不说，人多半还在跟前。
    private static let long = Duration.seconds(10)

    var choices: NotificationChoices { didSet { system.saveChoices(choices) } }
    /// 开着的窗口，按说它们的那条通知的标识来找。
    var windows: () -> [String: NSWindow] = { [:] }
    /// 点了通知，可它说的那个窗口早就关了。一个窗口都没有的话，要有「我的 Mac」。
    var showDevicesIfNothingIsOpen: () -> Void = {}

    private let system: SystemNotifications
    /// 每个终端上次是什么时候叫的。看过就忘掉。
    private var lastRang: [String: ContinuousClock.Instant] = [:]
    /// 刚叫过又响的，只留最后一句，时候到了再说。话是另一台机器写的，说的时候才去清理：它一秒能写几万句。
    private var held: [String: (notice: () -> SystemNotifications.Notice, choice: KeyPath<NotificationChoices, Bool>, wait: Task<Void, Never>)] = [:]
    /// 还没弹出来的。第一次要先问人让不让，他可能过一会儿才答。
    private var waiting: [String: SystemNotifications.Notice] = [:]
    private(set) var sending: Task<Void, Never>?
    private var isAsking = false
    private var windowObserver: (any NSObjectProtocol)?

    init(system: SystemNotifications) {
        self.system = system
        choices = system.choices
        // 切回这个应用时也会再来一次。
        windowObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeMainNotification, object: nil, queue: nil) { [weak self] notification in
            let window = notification.object as? NSWindow
            MainActor.assumeIsolated { self?.seen(window) }
        }
        system.listen { [weak self] in self?.open($0) }
    }

    isolated deinit { windowObserver.map(NotificationCenter.default.removeObserver) }

    /// 同一个会话关了再开，还是同一个标识：昨天的通知，今天点了也找得到它。
    static func id(of terminal: TerminalWindowController) -> String { "terminal \(terminal.host) \(terminal.session)" }

    static func filesID(of host: DeviceID) -> String { "files \(host)" }
    /// 没传成的另算一条，后一批传完了不能把它顶掉。
    static func missedFilesID(of host: DeviceID) -> String { "missed files \(host)" }

    /// - Parameter words: 程序发来的那句话，清理过的。只是响铃就是空的。
    func terminalRang(_ terminal: TerminalWindowController, saying words: @autoclosure @escaping () -> String) {
        guard choices.whenTerminalRings else { return }
        // 这一声已经叫过他，停下来时就不用再叫。关着这个开关的，人不知道响过。
        terminal.work.personKnows()
        let program = terminal.programTitle
        announce(terminal, if: \.whenTerminalRings) {
            let words = words(), bell = program.isEmpty ? String(localized: "终端响铃了") : String(localized: "终端响铃了 · \(program)")
            return words.isEmpty ? bell : words
        }
    }

    /// 忙了一阵，停下来了。可能做完了，也可能在等人回话，分不出来，所以不说做完了。
    func terminalStopped(_ terminal: TerminalWindowController) {
        let program = terminal.programTitle
        announce(terminal, if: \.whenTerminalStops) { program.isEmpty ? String(localized: "停下来了") : String(localized: "停下来了 · \(program)") }
    }

    private func announce(_ terminal: TerminalWindowController, if choice: KeyPath<NotificationChoices, Bool>, _ words: @escaping () -> String) {
        guard choices[keyPath: choice], !(system.isAppInFront() && system.currentWindow() === terminal.window) else { return }
        let id = Self.id(of: terminal), now = system.now(), host = terminal.hostName
        let notice = { SystemNotifications.Notice(id: id, title: host.asLabel, body: words()) }
        if let last = lastRang[id], now - last < Self.quiet { return hold(notice, as: id, for: Self.quiet - (now - last), if: choice) }
        held.removeValue(forKey: id)?.wait.cancel()
        lastRang[id] = now
        notify(notice())
    }

    /// 人看得到的只有最新那条，不能一直停在过时的那句上。
    private func hold(_ notice: @escaping () -> SystemNotifications.Notice, as id: String, for time: Duration, if choice: KeyPath<NotificationChoices, Bool>) {
        let wait = held[id]?.wait ?? Task { [weak self, system] in
            await system.wait(time)
            guard !Task.isCancelled, let self, let (notice, choice, _) = held.removeValue(forKey: id), choices[keyPath: choice] else { return }
            lastRang[id] = system.now()
            notify(notice())
        }
        held[id] = (notice, choice, wait)
    }

    /// 一批文件传完了，或者没传成。人自己取消的不用说。
    /// - Parameters:
    ///   - sent: 传成了几个文件。
    ///   - begun: 什么时候开始传的。
    func filesEnded(_ transfer: FilePanelModel.Transfer, sent: Int, since begun: ContinuousClock.Instant, with host: DeviceID, named name: String) {
        guard choices.whenFilesFinish, !system.isAppInFront(), system.now() - begun >= Self.long else { return }
        let isComplete = transfer.skipped.isEmpty && transfer.state == .finished
        notify(.init(id: isComplete ? Self.filesID(of: host) : Self.missedFilesID(of: host), title: name.asLabel, body: Self.outcome(of: transfer, sent: sent)))
    }

    private static func outcome(of transfer: FilePanelModel.Transfer, sent: Int) -> String {
        let missed = transfer.skipped.count
        if missed > 0 { return sent > 0 ? String(localized: "传完了 \(sent) 个文件，有 \(missed) 个没传成") : String(localized: "有 \(missed) 个文件没传成") }
        // 半路停下的，说不准传成了几个。
        if case .failed(let reason) = transfer.state { return String(localized: "有文件没传成：\(reason.asLabel)") }
        return sent > 0 ? String(localized: "传完了 \(sent) 个文件") : String(localized: "传完了")
    }

    private func notify(_ notice: SystemNotifications.Notice) {
        waiting[notice.id] = notice
        // 系统问着，人一直没理它：后来的也得有点动静。
        guard sending == nil else { return isAsking ? system.bounceIcon() : () }
        sending = Task {
            let isAllowed = await isAllowed()
            sending = nil
            let notices = exchange(&waiting, with: [:]).values
            if isAllowed { notices.forEach(system.post) } else if !notices.isEmpty { system.bounceIcon() }
        }
    }

    /// 没问过才问。人拒绝过就不再提。
    private func isAllowed() async -> Bool {
        switch await system.permission() {
        case .granted: return true
        case .denied: return false
        case .notAsked:
            isAsking = true
            defer { isAsking = false }
            return await system.askPermission()
        }
    }

    private func seen(_ window: NSWindow?) {
        for (id, open) in windows() where open === window {
            (waiting[id], lastRang[id]) = (nil, nil)
            held.removeValue(forKey: id)?.wait.cancel()
            system.withdraw(id)
        }
    }

    /// 点的可能是很久以前的，那个窗口早就关了。不去重新打开它：那等于替人连一次。
    private func open(_ id: String) {
        system.activate()
        guard let window = windows()[id] else { return showDevicesIfNothingIsOpen() }
        // 缩在程序坞里的是整组标签页，要先放出来，才换得到响铃的那一页。
        let docked = window.tabGroup?.selectedWindow ?? window
        if docked.isMiniaturized { docked.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }
}
