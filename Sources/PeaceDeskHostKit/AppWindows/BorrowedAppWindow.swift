import CoreGraphics
import PeaceDeskCore
import Foundation
import Synchronization

/// 从一个应用那里借来的窗口：搬到单独一块虚拟屏上铺满，撤屏之前送回原处。
///
/// 应用卡住时问一句就要等到超时，所以有自己的队列，不在主线程上，也不占大家共用的线程。
/// 几件事排在 `VirtualDisplayKeeper.inTurn` 里做，不会同时进来。
actor BorrowedAppWindow {
    struct Timing: Sendable {
        /// 挪一次不一定到位，隔这么久再看一眼。
        var retry = Duration.milliseconds(100)
        /// 应用可能正忙，找它的窗口最多等这么久。
        var find = Duration.seconds(1)
        var bring = Duration.seconds(3)
        /// 退出时也在等它，不能久。
        var putBack = Duration.milliseconds(1_500)
        /// 借着的时候，隔多久看一眼还在不在。
        var look = Duration.seconds(1)
        /// 连着几次都不在才算关掉了：有的应用关一个再开一个，当中会空一会儿。
        var misses = 2
        /// 把窗口带到前面的那一下点击也会送过来，等它点中的先到了前面，再交键盘。
        var click = DispatchTimeInterval.milliseconds(50)
    }

    /// 它有过的编号，现在的在最后。换一个标签页，系统就算它是另一个窗口了。
    nonisolated var ids: [CGWindowID] { knownAs.withLock(\.self) }
    private let knownAs: Mutex<[CGWindowID]>
    private let app: String?
    private let system: AppWindowSystem
    private let queue = DispatchSerialQueue(label: "peacedesk.app-window", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var held: (seen: AppWindowSystem.Seen, window: any MovableWindow)?
    /// 头一次找到时记下原处。
    private var loan: AppWindowLoan?
    /// 动过它，还没有送回去。盘上也记着。
    private var isAway = false
    private var screen: CGDirectDisplayID?
    /// 来的时候锁着屏，等解了锁再搬。
    private var isWaiting = false
    private var misses = 0

    init(_ id: CGWindowID, of app: String?, system: AppWindowSystem) {
        knownAs = Mutex([id])
        (self.app, self.system) = (app, system)
    }

    /// 上一次启动时借的，还没有送回去。
    init(returning loan: AppWindowLoan, system: AppWindowSystem) {
        knownAs = Mutex([loan.window])
        (app, self.system, self.loan, isAway) = (nil, system, loan, true)
    }

    /// 建屏之前先看一眼搬不搬得动，免得白建一块。锁着屏时看不出来，先当作搬得动。
    func prepare() async throws {
        guard !system.isScreenLocked() else { return }
        _ = try await find()
    }

    /// 搬到这块屏上铺满，不许改大小的放在正中。锁着屏时先记下，解了锁由 `check` 补上。
    func bring(to screen: CGDirectDisplayID, while isWanted: @Sendable () -> Bool) async throws {
        self.screen = screen
        isWaiting = system.isScreenLocked()
        guard !isWaiting else { return }
        let window = try await find()
        if !isAway {
            guard let loan else { throw AddedScreenProblem.windowCannotMove }
            // 存不下来就不搬：崩了以后没有人记得它原来在哪。
            try system.loans.save(loan)
            isAway = true
        }
        window.reveal()
        guard await settle(window, within: system.timing.bring, while: isWanted, in: { await system.area(screen) }) else { throw AddedScreenProblem.windowCannotMove }
    }

    /// 借着的时候隔一会儿看一眼。窗口没有了，或者解了锁也没能搬过来，就说为什么。
    func check(while isWanted: @Sendable () -> Bool) async -> AddedScreenProblem? {
        // 锁着的时候什么都看不准。
        guard !system.isScreenLocked(), let screen else { return nil }
        if isWaiting {
            do { try await bring(to: screen, while: isWanted) } catch { return error as? AddedScreenProblem ?? .windowCannotMove }
            return nil
        }
        guard isRunning else { return .windowClosed }
        misses = isStillThere() ? 0 : misses + 1
        return misses < system.timing.misses ? nil : .windowClosed
    }

    /// 送回原处。返回 false 是这会儿办不到：锁着屏，应用没有反应，或者正从全屏里退出来。
    func putBack() async -> Bool {
        guard isAway, isRunning else { return finish() }
        // 锁着的时候看不准它是不是关掉了，先试着送。
        let isLocked = system.isScreenLocked()
        // 刚换了标签页的，送现在这一个。
        if !isLocked { _ = isStillThere() }
        guard let loan, let seen = system.window(loan.window) else { return isLocked ? false : finish() }
        // 看不见的也送：应用自己收着的，在别的桌面上的，再出来时就在原处。这样的窗口重新找是找不到的，用手里这一个。
        guard let window = system.find(seen) ?? held?.window else { return false }
        // 全屏的搬不动。先让它退出来，动画做完了再送。
        guard !window.isFullScreen else {
            window.leaveFullScreen()
            return false
        }
        guard await settle(window, within: system.timing.putBack, in: { loan.home(on: system.screens()) }) else { return false }
        return finish()
    }

    /// 几次都送不回去：留在系统放的地方，也不用再记着。
    func giveUp() { _ = finish() }

    private func finish() -> Bool {
        if isAway, let loan { system.loans.remove(loan) }
        (isAway, loan) = (false, nil)
        return true
    }

    // MARK: 找和挪

    private func find() async throws -> any MovableWindow {
        let deadline = ContinuousClock.now + system.timing.find
        while true {
            guard let seen = ids.reversed().lazy.compactMap(system.window).first, isRightApp(seen) else { throw AddedScreenProblem.windowClosed }
            if let window = system.find(seen), let frame = window.frame {
                guard !window.isFullScreen else { throw AddedScreenProblem.windowCannotMove }
                let screens = system.screens()
                if loan == nil, let screen = screens.first(where: { $0.frame.contains(frame.center) }) ?? screens.first, let startedAt = system.startTime(seen.process) {
                    loan = AppWindowLoan(window: seen.id, process: seen.process, startedAt: startedAt, screen: screen, frame: frame)
                }
                hold((seen, window))
                return window
            }
            guard .now < deadline else { throw AddedScreenProblem.windowCannotMove }
            try await Task.sleep(for: system.timing.retry)
        }
    }

    /// 主控端留着的是裁短过的名字。
    private func isRightApp(_ seen: AppWindowSystem.Seen) -> Bool { app.map { seen.app.unicodeScalars.starts(with: $0.unicodeScalars) } ?? true }

    /// 应用没有退出过。
    private var isRunning: Bool { loan.map { system.startTime($0.process) == $0.startedAt } ?? false }

    /// 从这时起管的是这一个，它也继承原处。
    private func hold(_ new: (seen: AppWindowSystem.Seen, window: any MovableWindow)) {
        held = new
        guard loan != nil, loan?.window != new.seen.id else { return }
        loan?.window = new.seen.id
        knownAs.withLock { $0 = $0.filter { $0 != new.seen.id } + [new.seen.id] }
        if isAway, let loan { try? system.loans.save(loan) }
    }

    /// 换了标签页，或者关掉一个又开了一个，就接着管屏上的那一个。
    private func isStillThere() -> Bool {
        guard let held else { return false }
        let mine = system.window(held.seen.id)
        // 收着的、在别的桌面上的都没有关。应用没有反应时说不准，也当作还在。
        if mine?.isOnScreen == true || held.window.isPutAway ?? true || system.isOnAnotherDesktop(held.seen.id) { return true }
        guard let screen, let other = system.frontWindow(on: screen, of: held.seen.process) else { return false }
        // 应用只是把它收了起来，屏上的是另外开的：屏留着，原处还是它的。
        if let mine, !mine.frame.isAlmost(other.seen.frame) || other.window.isFullScreen { return true }
        hold(other)
        return true
    }

    /// 放进这一块里铺满，铺不满的放在正中。隔一会儿再看还是那样，才算放稳了：系统会把窗口往屏幕里推，应用自己也会改大小。
    private func settle(_ window: any MovableWindow, within limit: Duration, while isWanted: () -> Bool = { true }, in place: () async -> CGRect?) async -> Bool {
        let deadline = ContinuousClock.now + limit
        var last: CGRect?, tries = 0
        while isWanted() {
            // 没有反应的时候不叫它挪：叫一次就要等一次超时。
            if let place = await place(), let frame = window.frame {
                if frame == last, place.insetBy(dx: -1, dy: -1).contains(frame.origin), frame.size == place.size || tries > 1 { return true }
                window.move(to: place.origin)
                if window.canResize { window.resize(to: place.size) }
                // 刚才还放不下，被系统推开了，改完大小要再挪一次。
                let size = window.frame?.size ?? place.size
                window.move(to: CGPoint(x: place.minX + max(0, (place.width - size.width) / 2).rounded(), y: place.minY + max(0, (place.height - size.height) / 2).rounded()))
                (last, tries) = (window.frame, tries + 1)
            }
            guard .now < deadline else { return false }
            try? await Task.sleep(for: system.timing.retry)
        }
        return false
    }
}

extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }

    /// 差不多在同一个地方，也差不多大。换标签页时有的应用会把窗口凑成整行高。
    fileprivate func isAlmost(_ other: CGRect) -> Bool {
        let shared = intersection(other)
        return shared.width * shared.height > 0.8 * max(width * height, other.width * other.height)
    }
}
