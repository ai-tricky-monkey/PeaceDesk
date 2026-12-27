import CoreGraphics
import PeaceDeskCore
import Foundation
import Synchronization

/// 人另外加的几块屏：扩展桌面，不当主屏，也不动别的屏的位置。
///
/// 一块屏一个小进程，进程一死屏就没了，被控端崩了也不用谁来善后。
final class AddedScreens: Sendable {
    private struct Entry {
        var screen: AddedScreen
        /// 第几次要的。撤了又要一块一样的，也是另一块。
        let round: Int
        var helper: Helper?
        /// 建好、核对过才有。
        var display: CGDirectDisplayID?
        /// 不自己重建，免得建了又没、没了又建。
        var hasFailed = false
        /// 因为那个窗口才没有的，见 `AddedScreen.window`。
        var problem: AddedScreenProblem?
        /// 从这时起窗口可能已经在这块屏上了，撤屏之前要先送回去。
        var guest: BorrowedAppWindow?

        /// 说的是同一块。换了标签页，窗口的编号就变了，说哪一个都算。
        func isSame(as other: AddedScreen) -> Bool {
            var other = other
            if let window = other.window, guest?.ids.contains(window) == true { other.window = screen.window }
            return other == screen
        }

        var report: AddedScreenState {
            let window = guest?.ids.last
            return AddedScreenState(slot: screen.slot, display: display, problem: problem, window: window == screen.window ? nil : window)
        }
    }

    private struct State {
        var entries: [Int: Entry] = [:]
        var rounds = 0
        /// 没能送回去的窗口：锁着屏，或者应用没有反应。
        var strays: [BorrowedAppWindow] = []
        /// 键盘该归这块屏，还没交成：锁着屏，或者窗口还没搬到。
        var keyboardIsDue: CGDirectDisplayID?
        var onChange: @Sendable ([AddedScreenState]) -> Void = { _ in }

        /// 不放开锁就说，先后才不会颠倒。
        func report() { onChange(entries.values.filter { $0.display != nil || $0.hasFailed }.map(\.report).sorted { $0.slot < $1.slot }) }
    }

    /// 改的是同一张桌面，核对的办法也一样。
    private let keeper: VirtualDisplayKeeper
    /// 搬不了别的应用的窗口时是 nil。
    private let windows: AppWindowSystem?
    private let state = Mutex(State())
    /// 应用没有反应时，交一次键盘要等一会儿。
    private let keyboard = DispatchQueue(label: "peacedesk.app-keyboard", qos: .userInteractive)

    init(keeper: VirtualDisplayKeeper, windows: AppWindowSystem? = nil) {
        (self.keeper, self.windows) = (keeper, windows)
        guard let windows else { return }
        // 上次启动时没来得及送回去的。排在最前面：又要同一个窗口的话，才不会把它现在待的地方当成原处。
        for loan in windows.loans.all { keeper.inTurn { [weak self] in await self?.sendHome(BorrowedAppWindow(returning: loan, system: windows)) } }
    }

    deinit { state.withLock { for entry in $0.entries.values { entry.helper?.kill() } } }

    /// 照这份名单来：少的建，多的撤，一样的不动。空着的屏撤起来是马上的，借了窗口的先把窗口送回去。建一块要一两秒。
    /// - Parameter onChange: 马上说一次现在有哪几块，以后变了再说。
    func show(_ wanted: [AddedScreen], onChange: @escaping @Sendable ([AddedScreenState]) -> Void) {
        let (unwanted, missing) = state.withLock { state in
            // 名单来自网络。
            let wanted = Dictionary(wanted.filter { (1...AddedScreen.most).contains($0.slot) }.map { ($0.slot, $0) }) { first, _ in first }
            for screen in wanted.values where state.entries[screen.slot]?.isSame(as: screen) == true { state.entries[screen.slot]?.screen = screen }
            let unwanted = state.entries.values.filter { $0.screen != wanted[$0.screen.slot] }
            for entry in unwanted { state.entries[entry.screen.slot] = nil }
            let missing = wanted.values.filter { state.entries[$0.slot] == nil }.sorted { $0.slot < $1.slot }.map { screen in
                state.rounds += 1
                return Entry(screen: screen, round: state.rounds)
            }
            for entry in missing { state.entries[entry.screen.slot] = entry }
            state.onChange = onChange
            state.report()
            return (unwanted, missing)
        }
        let helpers = unwanted.filter { $0.guest == nil }.compactMap(\.helper)
        if !helpers.isEmpty { remove(helpers, keepingMain: keeper.desktop.screens().first(where: \.isMain)?.id) }
        for entry in unwanted { if let guest = entry.guest, let helper = entry.helper { keeper.inTurn { [self] in await remove(helper, afterReturning: guest) } } }
        for entry in missing { keeper.inTurn { [self] in await build(entry) } }
    }

    /// 上面的窗口由系统挪回别的屏上。
    private func remove(_ helpers: [Helper], keepingMain main: CGDirectDisplayID?) {
        helpers.forEach { $0.kill() }
        keeper.inTurn { [keeper] in
            await keeper.retire(helpers)
            await keeper.keepMain(main)
        }
    }

    // MARK: 建

    private func build(_ entry: Entry) async {
        var guest: BorrowedAppWindow?
        do {
            // 排队的时候人可能已经不要了。
            try change(entry) { _ in }
            if let window = entry.screen.window {
                guard let windows else { throw AddedScreenProblem.windowCannotMove }
                // 上次没能送回去的接着用：它记着真正的原处。
                guest = takeStray { $0.ids.contains(window) } ?? BorrowedAppWindow(window, of: entry.screen.app, system: windows)
                try await guest?.prepare()
            }
            await keeper.wake()
            let shape = entry.screen.shape
            let request = try VirtualDisplayRequest.fitting(width: Double(shape.width), height: Double(shape.height), scale: Double(shape.scale), refreshRate: 60, isHDR: false)
            do { try await build(request, isSalted: false, for: entry, guest) } catch VirtualDisplayError.wrongMode {
                // 系统按身份恢复了别的模式，换一个它没见过的身份，只换一次。
                try await build(request, isSalted: true, for: entry, guest)
            }
            if let guest { watch(guest, for: entry) }
        } catch {
            if let guest { await sendHome(guest) }
            try? change(entry) { ($0.hasFailed, $0.problem, $0.guest) = (true, error as? AddedScreenProblem, nil) }
        }
    }

    private func build(_ request: VirtualDisplayRequest, isSalted: Bool, for entry: Entry, _ guest: BorrowedAppWindow?) async throws {
        let others = keeper.desktop.screens(), helper = try Helper(launch: keeper.launch) { [weak self] in self?.helperExited($0) }
        do {
            // 登记了，人一不要就能马上杀掉它，下面跟着就停。
            try change(entry) { $0.helper = helper }
            helper.create(VirtualDisplaySpec(request: request, dynamicRange: .standard, isSalted: isSalted, slot: entry.screen.slot))
            let id = try await keeper.confirmMode(of: helper, request, within: keeper.timing.online)
            try await keepInPlace(others, besides: id, by: helper)
            // 系统可能晚一步才恢复旧模式。
            _ = try await keeper.confirmMode(of: helper, request, within: keeper.timing.settle)
            if let guest {
                try change(entry) { $0.guest = guest }
                try await guest.bring(to: id) { [self] in isWanted(entry) }
            }
            try change(entry) {
                // 刚核对完它就死了，这时还没有登记，不会有别人来收拾。
                _ = try helper.displayID()
                $0.display = id
            }
        } catch {
            if let guest { await sendHome(guest) }
            remove([helper], keepingMain: others.first(where: \.isMain)?.id)
            throw error
        }
    }

    /// 多了一块屏，系统可能套用它记得的另一种排列：换了主屏，或者挪了别的屏。照原来的放回去，连着看几次都对才算定了。
    private func keepInPlace(_ others: [VirtualDisplayDesktop.Screen], besides id: CGDirectDisplayID, by helper: Helper) async throws {
        var nextTry = ContinuousClock.now, steady = 0
        let deadline = nextTry + keeper.timing.online
        while steady < keeper.timing.steadyLooks {
            _ = try helper.displayID()
            let screens = keeper.desktop.screens(), now = ContinuousClock.now
            // 又多了没记下的屏（刚插上的，点亮时还没连上的），记录就不作数了，听系统的。
            guard screens.allSatisfy({ screen in screen.id == id || others.contains { $0.id == screen.id } }) else { return }
            let present = others.filter { old in old.id != id && !old.isMirroring && screens.contains { $0.id == old.id } }
            if present.allSatisfy({ old in screens.contains { ($0.id, $0.x, $0.y) == (old.id, old.x, old.y) } }) {
                steady += 1
            } else {
                steady = 0
                guard now < deadline else {
                    // 别的屏差一点还能用。主屏换了人不行：菜单栏和程序坞都跟着跑了。
                    guard screens.contains(where: { $0.id == id && $0.isMain }) else { return }
                    throw VirtualDisplayError.timedOut
                }
                if now >= nextTry {
                    // 新来的跟着原来的主屏走，相对位置不变。原来的主屏拔掉了，也听系统的。
                    guard let main = others.first(where: \.isMain), let new = VirtualDisplayDesktop.placements(makingMain: main.id, in: screens)?.first(where: { $0.id == id }) else { return }
                    helper.arrange(present.map { VirtualDisplayPlacement(id: $0.id, x: $0.x, y: $0.y) } + [new])
                    nextTry = now + keeper.timing.retry
                }
            }
            try await Task.sleep(for: keeper.timing.poll)
        }
    }

    private func helperExited(_ helper: Helper) {
        guard let lost = lose(where: { $0.helper === helper }) else { return }
        remove([helper], keepingMain: nil)
        // 系统把上面的窗口挪到了别的屏上，位置和大小都不是原来的。
        if let guest = lost.guest { keeper.inTurn { [self] in await sendHome(guest) } }
    }

    /// 正用着的一块没了，返回它之前的样子。还没建好的由建的那边收拾，这里返回 nil。
    private func lose(because problem: AddedScreenProblem? = nil, where isIt: (Entry) -> Bool) -> Entry? {
        state.withLock { state in
            guard let entry = state.entries.values.first(where: { $0.display != nil && isIt($0) }) else { return nil }
            var gone = entry
            (gone.display, gone.hasFailed, gone.problem, gone.guest) = (nil, true, problem, nil)
            state.entries[entry.screen.slot] = gone
            state.report()
            return entry
        }
    }

    private func isWanted(_ entry: Entry) -> Bool { state.withLock { $0.entries[entry.screen.slot]?.round == entry.round } }

    /// 已经不要这一块了就抛错。
    private func change(_ entry: Entry, _ body: (inout Entry) throws -> Void) throws {
        try state.withLock { state in
            guard var current = state.entries[entry.screen.slot], current.round == entry.round else { throw CancellationError() }
            try body(&current)
            state.entries[entry.screen.slot] = current
            state.report()
        }
    }

    // MARK: 借来的窗口

    /// 键盘交给这块屏上最前面的窗口。不去排队：前面可能正在建屏，要等一两秒。
    func focusFrontWindow(on display: CGDirectDisplayID) {
        guard let windows else { return }
        // 以最近说的为准，上一次欠着的不用还了。
        state.withLock { $0.keyboardIsDue = nil }
        keyboard.asyncAfter(deadline: .now() + windows.timing.click) { [weak self] in self?.handOverKeyboard(to: display) }
    }

    /// 锁着屏，或者窗口还没搬到，就先欠着，由 `check` 补上。
    /// - Parameter asked: nil 是补上一次欠着的。
    private func handOverKeyboard(to asked: CGDirectDisplayID? = nil) {
        guard let windows, let display = asked ?? state.withLock(\.keyboardIsDue) else { return }
        let isLocked = windows.isScreenLocked(), front = isLocked ? nil : windows.frontWindow(on: display)
        state.withLock { state in
            let isExpectingWindow = state.entries.values.contains { $0.screen.window != nil && !$0.hasFailed && ($0.display ?? display) == display }
            state.keyboardIsDue = isLocked || front == nil && isExpectingWindow ? display : nil
        }
        front?.window.focus()
    }

    /// 窗口关掉了，应用退出了，这块屏也就不用留着。
    private func watch(_ guest: BorrowedAppWindow, for entry: Entry) {
        guard let interval = windows?.timing.look else { return }
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: interval)
                guard let self, state.withLock({ $0.entries[entry.screen.slot].map { $0.round == entry.round && $0.display != nil } }) == true else { return }
                _ = await keeper.inTurn { [self] in await check(guest, for: entry) }.result
            }
        }
    }

    private func check(_ guest: BorrowedAppWindow, for entry: Entry) async {
        guard isWanted(entry) else { return }
        let id = guest.ids.last, problem = await guest.check { [self] in isWanted(entry) }
        if guest.ids.last != id { state.withLock { $0.report() } }
        keyboard.async { [weak self] in self?.handOverKeyboard() }
        guard let problem, let helper = lose(because: problem, where: { $0.round == entry.round })?.helper else { return }
        await remove(helper, afterReturning: guest)
    }

    /// 先把窗口送回去再撤：屏先没了，系统会把它扔到别处。
    private func remove(_ helper: Helper, afterReturning guest: BorrowedAppWindow) async {
        let main = keeper.desktop.screens().first(where: \.isMain)?.id
        await sendHome(guest)
        await keeper.retire([helper])
        await keeper.keepMain(main)
    }

    /// 这会儿送不回去的，等解了锁、过一会儿再送，几次都不行就留在系统放的地方。
    private func sendHome(_ guest: BorrowedAppWindow, triesLeft: Int = 5) async {
        guard let windows, !state.withLock({ $0.strays.contains { $0 === guest } }), await !guest.putBack() else { return }
        guard triesLeft > 0 else { return await guest.giveUp() }
        state.withLock { $0.strays.append(guest) }
        Task { [weak self] in
            repeat { try? await Task.sleep(for: windows.timing.look) } while windows.isScreenLocked()
            self?.keeper.inTurn { [weak self] in
                // 又要同一个窗口的话，已经接着用上了。
                guard let self, takeStray(where: { $0 === guest }) != nil else { return }
                await sendHome(guest, triesLeft: triesLeft - 1)
            }
        }
    }

    private func takeStray(where isIt: (BorrowedAppWindow) -> Bool) -> BorrowedAppWindow? {
        state.withLock { state in state.strays.firstIndex(where: isIt).map { state.strays.remove(at: $0) } }
    }
}
