import CoreGraphics
import PeaceDeskCore
import Foundation
import Synchronization

/// 被控端手里的虚拟屏：建、设为主屏、换、撤。
///
/// 屏由单独的小进程持有（`VirtualDisplayHelper`），一个进程一块屏，要换尺寸、刷新率或 HDR 就换进程。
/// 只能在跑着 `NSApplication` 事件循环的进程里用，否则系统不告诉我们新屏的模式。
public final class VirtualDisplayKeeper: Sendable {
    /// 正在用的虚拟屏。
    public struct Shown: Equatable, Sendable {
        public let id: CGDirectDisplayID
        /// 要的样子。要了 120 帧系统只给 60 时，这里仍是 120。
        public let request: VirtualDisplayRequest
        /// 实际做到的一档。要了 HDR 却是 `.standard`，说明系统没给高光。
        public let dynamicRange: VirtualDisplayDynamicRange
    }

    struct Timing: Sendable {
        /// 从启动小进程到屏上线。
        var online = Duration.seconds(3)
        /// 上线后模式和高光可能过一会儿才对；撤屏后系统自己恢复排列也要一会儿。
        var settle = Duration.seconds(1)
        var retry = Duration.milliseconds(200)
        var poll = Duration.milliseconds(30)
        /// 屏一上线，系统可能套用它记得的排列；小进程一死，系统会撤销它改过的排列。两样都可能晚到，把主屏换走，所以连着看这么多次都对才算定了。
        var steadyLooks = 10
        /// 宽限到期却没有别的屏时，隔多久再看一次。
        var recheck = Duration.seconds(5)
    }

    typealias Launch = @Sendable (_ onEvent: @escaping @Sendable (VirtualDisplayChildEvent) -> Void) throws -> VirtualDisplayChild

    private struct Current {
        let shown: Shown
        /// 照它建的，帧率可能比要的低。
        let spec: VirtualDisplaySpec
        let helper: Helper
    }

    private struct State {
        var current: Current?
        /// 第一块虚拟屏出现之前的样子，全部撤掉后照它检查。
        var original: [VirtualDisplayDesktop.Screen]?
        var showing: Task<CGDirectDisplayID, any Error>?
        var removal: Task<Void, Never>?
        var turn: Task<Void, Never>?
    }

    private let dynamicRanges: [VirtualDisplayDynamicRange]?
    let desktop: VirtualDisplayDesktop
    let timing: Timing
    let launch: Launch
    let wake: @Sendable () async -> Void
    private let onLost: @Sendable () -> Void
    private let state = Mutex(State())

    /// - Parameters:
    ///   - wake: 每次 `show` 先调用它，把显示器点亮再返回；显示器睡着时系统不让建。点不亮也要在几秒内返回，换屏和撤屏都排在它后面。
    ///   - onLost: 正在用的虚拟屏意外没了。调用时主屏已经恢复，在后台线程上。
    public convenience init(wake: @escaping @Sendable () async -> Void, onLost: @escaping @Sendable () -> Void) {
        self.init(
            dynamicRanges: VirtualDisplayAPI()?.dynamicRanges, desktop: .live, timing: Timing(),
            launch: { onEvent in
                guard let executable = Bundle.main.executableURL else { throw VirtualDisplayError.helperFailed(String(localized: "找不到自己的可执行文件")) }
                return try VirtualDisplayProcess.launch(executable: executable, arguments: [VirtualDisplayHelper.argument], onEvent: onEvent)
            },
            wake: wake, onLost: onLost)
    }

    init(
        dynamicRanges: [VirtualDisplayDynamicRange]?, desktop: VirtualDisplayDesktop, timing: Timing, launch: @escaping Launch,
        wake: @escaping @Sendable () async -> Void, onLost: @escaping @Sendable () -> Void
    ) {
        self.dynamicRanges = dynamicRanges
        self.desktop = desktop
        self.timing = timing
        self.launch = launch
        self.wake = wake
        self.onLost = onLost
    }

    deinit {
        state.withLock {
            $0.removal?.cancel()
            $0.current?.helper.kill()
        }
    }

    public var isSupported: Bool { dynamicRanges != nil }
    public var shown: Shown? { state.withLock(\.current?.shown) }

    /// 把桌面换到这样一块虚拟屏上，返回时它已经上线、核对过、是主屏。已经有一样的就直接用，模式或主屏被人动过就改回来。
    ///
    /// 新的好了才撤旧的，任何时候都至少有一块屏。失败时抛错并收拾干净，之前那块还在就继续用，以 `shown` 为准。
    /// 建到一半又来了新的 `show` 或 `remove`，这次就抛 `CancellationError`。
    public func show(_ request: VirtualDisplayRequest) async throws -> CGDirectDisplayID {
        let showing = startShowing(request)
        return try await withTaskCancellationHandler { try await showing.value } onCancel: { showing.cancel() }
    }

    /// 同 `show`，只是返回时就已经排上了队：紧接着的 `removeSoon` 一定算在它后面，不会被它取消。
    public func startShowing(_ request: VirtualDisplayRequest) -> Task<CGDirectDisplayID, any Error> {
        guard isSupported else { return Task { throw VirtualDisplayError.unsupported } }
        return state.withLock { state in
            state.removal?.cancel()
            state.removal = nil
            state.showing?.cancel()
            let showing = Self.enqueue(&state) { [self] in try await replace(with: request) }
            state.showing = showing
            return showing
        }
    }

    /// 掉线后先留着，`grace` 之内没有 `show` 才撤，免得窗口来回跳。它是唯一一块屏时一直留着，等接上别的屏再撤。
    public func removeSoon(after grace: Duration = .seconds(60)) {
        state.withLock { state in
            state.removal?.cancel()
            state.removal = Task { [weak self, timing] in
                try? await Task.sleep(for: grace)
                while !Task.isCancelled, self?.removeIfAnotherScreenIsOnline() == false { try? await Task.sleep(for: timing.recheck) }
            }
        }
    }

    /// 立刻撤掉，等主屏恢复了再返回。没接显示器的 Mac 上撤完就没有画面了。
    public func remove() async {
        let removing = state.withLock { state in
            state.removal?.cancel()
            state.removal = nil
            state.showing?.cancel()
            return Self.enqueue(&state) { [self] in await takeDown() }
        }
        _ = await removing.result
    }

    // MARK: 排队

    /// 人另外加的屏改的也是这张桌面，和这里的活排一个队。
    @discardableResult
    func inTurn(_ work: @escaping @Sendable () async -> Void) -> Task<Void, any Error> { state.withLock { Self.enqueue(&$0, work) } }

    /// 一次只办一件事：建、换、撤改的都是同一张桌面。
    private static func enqueue<Value: Sendable>(_ state: inout State, _ work: @escaping @Sendable () async throws -> Value) -> Task<Value, any Error> {
        let previous = state.turn
        let task = Task {
            await previous?.value
            return try await work()
        }
        state.turn = Task { _ = await task.result }
        return task
    }

    private func removeIfAnotherScreenIsOnline() -> Bool {
        let screens = desktop.screens()
        return state.withLock { state in
            // 拿到锁之前可能刚好重连了。过了这里再来的 show 会排在后面，重新建一块。
            guard !Task.isCancelled else { return true }
            if let current = state.current, !screens.contains(where: { $0.id != current.shown.id && !$0.isAdded }) { return false }
            state.removal = nil
            _ = Self.enqueue(&state) { [self] in await takeDown() }
            return true
        }
    }

    private func helperExited(_ helper: Helper) {
        state.withLock { state in
            guard state.current?.helper === helper else { return }
            state.current = nil
            _ = Self.enqueue(&state) { [self] in
                // 排在前面的 show 可能已经换上了新的一块。
                guard shown == nil else { return }
                try? await settle(retiring: [helper])
                onLost()
            }
        }
    }

    // MARK: 换和撤

    private func replace(with request: VirtualDisplayRequest) async throws -> CGDirectDisplayID {
        try Task.checkCancellation()
        await wake()
        try Task.checkCancellation()
        let old = state.withLock(\.current)
        if let old, try await !isStillOnline(old.shown.id) {
            // 屏没了、进程还在，它还占着这个身份，不先结束它，同样的屏就建不出来。
            state.withLock { $0.current = nil }
            old.helper.kill()
        }
        var launched: [Helper] = []
        let result: Result<CGDirectDisplayID, any Error>
        do {
            let new = try await build(request, launched: &launched)
            try state.withLock { state in
                // 刚核对完它就死了，这时还没有登记，不会有别人来收拾。
                _ = try new.helper.displayID()
                state.current = new
            }
            result = .success(new.shown.id)
        } catch {
            result = .failure(error)
        }
        // 试失败的和旧的都留到这里才撤，桌面上始终有屏。收尾不理会取消，不能半途而废。
        if let old { launched.append(old.helper) }
        let kept = state.withLock(\.current?.helper), retired = launched.filter { $0 !== kept }
        let settled = await Task { try await self.settle(retiring: retired) }.result
        let id = try result.get()
        try settled.get()
        return id
    }

    /// 睡着时有的屏会掉线，刚点亮时不一定都回来了，等一小会儿再下结论。
    private func isStillOnline(_ id: CGDirectDisplayID) async throws -> Bool {
        let deadline = ContinuousClock.now + timing.settle
        while !desktop.screens().contains(where: { $0.id == id }) {
            guard .now < deadline else { return false }
            try await Task.sleep(for: timing.poll)
        }
        return true
    }

    private func takeDown() async {
        let helper = state.withLock { state in
            defer { state.current = nil }
            return state.current?.helper
        }
        if let helper { try? await settle(retiring: [helper]) }
    }

    /// 结束小进程，等它们的屏真的消失：系统撤屏是异步的，最多要两秒左右。
    func retire(_ helpers: [Helper]) async {
        helpers.forEach { $0.kill() }
        // 小进程早就死了的话，它的编号可能已经给了现在这块。
        let retired = Set(helpers.compactMap(\.lastKnownDisplayID)).subtracting([shown?.id].compactMap(\.self)), deadline = ContinuousClock.now + timing.online
        while .now < deadline, desktop.screens().contains(where: { retired.contains($0.id) }) { try? await Task.sleep(for: timing.poll) }
    }

    /// 撤掉不要的，再把主屏放对：还有虚拟屏就是它，没有就是原来那块。
    private func settle(retiring helpers: [Helper]) async throws {
        await retire(helpers)
        if let current = state.withLock(\.current) {
            if !helpers.isEmpty { try await makeMain(current.helper, current.shown.id, looks: timing.steadyLooks) }
        } else {
            await restoreMain()
        }
    }

    // MARK: 建

    private func build(_ request: VirtualDisplayRequest, launched: inout [Helper]) async throws -> Current {
        if let current = state.withLock(\.current), current.shown.request == request {
            // 模式不对又换不回来，才往下重建。
            do { return try await reuse(current, for: request) } catch VirtualDisplayError.wrongMode {}
        }
        do {
            return try await buildBrightest(request, launched: &launched)
        } catch VirtualDisplayError.wrongMode(let actual) where request.refreshRate == .hz120 && !actual.isMirrored
            && (actual.width, actual.height, actual.pixelWidth, actual.pixelHeight) == (request.width, request.height, request.pixelWidth, request.pixelHeight) {
            // 要了 120 帧系统却只给 60 时，用 60 帧的也比没有强。要在这一次里做完：另外再 `show` 一次的话，这当中人走了排好的撤屏就被它取消了，再没有人来撤。
            let slower = try VirtualDisplayRequest(width: request.width, height: request.height, scale: request.scale, refreshRate: .hz60, isHDR: request.isHDR)
            let made = try await buildBrightest(slower, launched: &launched)
            return Current(shown: Shown(id: made.shown.id, request: request, dynamicRange: made.shown.dynamicRange), spec: made.spec, helper: made.helper)
        }
    }

    /// 要 HDR 的从最亮的一档试起。
    private func buildBrightest(_ request: VirtualDisplayRequest, launched: inout [Helper]) async throws -> Current {
        let tiers = request.isHDR ? dynamicRanges ?? [] : []
        var isSalted = false
        for range in tiers where range != .standard {
            do {
                return try await build(request, range, isSalted: &isSalted, launched: &launched)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
        }
        return try await build(request, .standard, isSalted: &isSalted, launched: &launched)
    }

    /// 系统会按身份恢复上次的模式，恢复错了就换一个它没见过的身份，只换一次。
    private func build(_ request: VirtualDisplayRequest, _ range: VirtualDisplayDynamicRange, isSalted: inout Bool, launched: inout [Helper]) async throws -> Current {
        do {
            return try await build(VirtualDisplaySpec(request: request, dynamicRange: range, isSalted: isSalted), launched: &launched)
        } catch VirtualDisplayError.wrongMode where !isSalted {
            isSalted = true
            return try await build(VirtualDisplaySpec(request: request, dynamicRange: range, isSalted: true), launched: &launched)
        }
    }

    private func build(_ spec: VirtualDisplaySpec, launched: inout [Helper]) async throws -> Current {
        // 同一身份同时只能有一块屏。要建的可能正好就是现在这块：HDR 建不成，退回了一样大的 SDR。
        if let current = state.withLock(\.current), current.spec.identity == spec.identity { return try await reuse(current, for: spec.request) }
        let screens = desktop.screens()
        state.withLock { if $0.original == nil { $0.original = screens.filter { !$0.isAdded } } }
        let helper = try Helper(launch: launch) { [weak self] in self?.helperExited($0) }
        launched.append(helper)
        helper.create(spec)
        let id = try await confirmMode(of: helper, spec.request, within: timing.online)
        let range = spec.dynamicRange == .standard ? .standard : try await measureDynamicRange(of: id)
        guard range != .standard || spec.dynamicRange == .standard else { throw NoHighlights() }
        try await makeMain(helper, id, looks: timing.steadyLooks)
        // 系统可能晚一步才恢复旧模式。
        _ = try await confirmMode(of: helper, spec.request, within: timing.settle)
        return Current(shown: Shown(id: id, request: spec.request, dynamicRange: range), spec: spec, helper: helper)
    }

    private struct NoHighlights: Error {}

    /// 屏不用重建，但掉线期间可能有人动过它的模式或者主屏。
    private func reuse(_ current: Current, for request: VirtualDisplayRequest) async throws -> Current {
        _ = try await confirmMode(of: current.helper, current.spec.request, within: timing.settle)
        try await makeMain(current.helper, current.shown.id, looks: 1)
        return Current(shown: Shown(id: current.shown.id, request: request, dynamicRange: current.shown.dynamicRange), spec: current.spec, helper: current.helper)
    }

    func confirmMode(of helper: Helper, _ request: VirtualDisplayRequest, within limit: Duration) async throws -> CGDirectDisplayID {
        var nextTry = ContinuousClock.now
        let deadline = nextTry + limit
        var wrongSince: ContinuousClock.Instant?
        while true {
            let id = try helper.displayID(), now = ContinuousClock.now
            if let id, let reading = desktop.reading(id) {
                if reading.matches(request) { return id }
                let since = wrongSince ?? now
                guard now - since < timing.settle else { throw VirtualDisplayError.wrongMode(reading) }
                wrongSince = since
                // 能直接换过来就不用重建。镜像时不行，会连累被镜像的实体屏。
                if now >= nextTry, !reading.isMirrored {
                    desktop.selectMode(id, request)
                    nextTry = now + timing.retry
                }
            } else if now >= deadline {
                throw VirtualDisplayError.timedOut
            }
            try await Task.sleep(for: timing.poll)
        }
    }

    /// 量出来的才算数：建的时候要了 HDR，系统不一定给。
    private func measureDynamicRange(of id: CGDirectDisplayID) async throws -> VirtualDisplayDynamicRange {
        let deadline = ContinuousClock.now + timing.online
        var listedSince: ContinuousClock.Instant?
        while true {
            let headroom = await desktop.headroom(id), now = ContinuousClock.now
            // 参考屏报 10 倍，普通 HDR 屏报 5 倍（sill 实测，没有中间值）。
            if let headroom, headroom > 1 { return headroom > 7 ? .referenceHDR : .toneMappedHDR }
            if headroom != nil { listedSince = listedSince ?? now }
            guard now < listedSince.map({ $0 + timing.settle }) ?? deadline else { return .standard }
            try await Task.sleep(for: timing.poll)
        }
    }

    // MARK: 主屏

    /// 排列由持有这块屏的小进程提交：它一死系统就恢复原样，被控端崩了也不用谁来善后。
    private func makeMain(_ helper: Helper, _ id: CGDirectDisplayID, looks: Int) async throws {
        try await waitForMain(id, patience: .zero, looks: looks) { screens in
            _ = try helper.displayID()
            if let placements = VirtualDisplayDesktop.placements(makingMain: id, in: screens) { helper.arrange(placements) }
        }
    }

    /// 虚拟屏都撤了。系统会自己恢复原来的排列，没恢复才动手。
    private func restoreMain() async {
        let original = state.withLock { state in
            defer { state.original = nil }
            return state.original
        }
        guard let original, let main = original.first(where: \.isMain) else { return }
        try? await waitForMain(main.id, patience: timing.settle, looks: timing.steadyLooks) { screens in
            // 原来的主屏拔掉了，或者多了没记下的屏（后来插的，点亮时还没连上的），记录就不作数了，听系统的。
            guard screens.contains(where: { $0.id == main.id }), screens.allSatisfy({ screen in screen.isAdded || original.contains { $0.id == screen.id } }) else { throw VirtualDisplayError.notMain }
            // 人另外加的跟着主屏走，相对位置不变。
            let added = VirtualDisplayDesktop.placements(makingMain: main.id, in: screens.filter { $0.isAdded || $0.id == main.id })?.filter { $0.id != main.id } ?? []
            _ = desktop.arrange(original.filter { old in !old.isMirroring && screens.contains { $0.id == old.id } }.map { VirtualDisplayPlacement(id: $0.id, x: $0.x, y: $0.y) } + added)
        }
    }

    /// 少了一块人另外加的屏，系统可能把主屏也换走。该是谁还是谁：有虚拟屏就是它，没有就是 `other`。
    func keepMain(_ other: CGDirectDisplayID?) async {
        if let current = state.withLock(\.current) {
            try? await makeMain(current.helper, current.shown.id, looks: timing.steadyLooks)
        } else if let other {
            try? await waitForMain(other, patience: timing.settle, looks: timing.steadyLooks) { screens in
                guard let placements = VirtualDisplayDesktop.placements(makingMain: other, in: screens) else { throw VirtualDisplayError.notMain }
                _ = desktop.arrange(placements)
            }
        }
    }

    /// 等到连着 `looks` 次都看到 `id` 是主屏。先等 `patience`，再每隔一会儿提交一次排列：屏刚出现或消失时系统会拒绝改排列（错误 1001），过一会儿就好。
    private func waitForMain(_ id: CGDirectDisplayID, patience: Duration, looks: Int, arrange: ([VirtualDisplayDesktop.Screen]) throws -> Void) async throws {
        var nextTry = ContinuousClock.now + patience
        let deadline = nextTry + timing.online
        var steady = 0
        while true {
            let screens = desktop.screens(), now = ContinuousClock.now
            if screens.contains(where: { $0.id == id && $0.isMain }) {
                steady += 1
                if steady >= looks { return }
            } else {
                steady = 0
                guard now < deadline else { throw VirtualDisplayError.notMain }
                if now >= nextTry {
                    try arrange(screens)
                    nextTry = now + timing.retry
                }
            }
            try await Task.sleep(for: timing.poll)
        }
    }
}

/// 一个小进程，和它报告过的情况。
final class Helper: Sendable {
    private struct State {
        var child: VirtualDisplayChild?
        var displayID: CGDirectDisplayID?
        var failure: String?
        var isArranging = false
    }

    private let state = Mutex(State())

    init(launch: VirtualDisplayKeeper.Launch, onExit: @escaping @Sendable (Helper) -> Void) throws {
        let child = try launch { [weak self] event in
            guard let self else { return }
            note(event)
            if event == .exited { onExit(self) }
        }
        state.withLock { $0.child = child }
    }

    private func note(_ event: VirtualDisplayChildEvent) {
        state.withLock { state in
            switch event {
            case .reply(.created(let id)): state.displayID = id
            case .reply(.arranged): state.isArranging = false
            case .reply(.failed(let reason)): state.failure = reason
            case .exited: state.failure = state.failure ?? String(localized: "小进程意外退出")
            }
        }
    }

    /// 还没建好时是 nil，出了问题就抛错。
    func displayID() throws -> CGDirectDisplayID? {
        try state.withLock { state in
            if let failure = state.failure { throw VirtualDisplayError.helperFailed(failure) }
            return state.displayID
        }
    }

    var lastKnownDisplayID: CGDirectDisplayID? { state.withLock(\.displayID) }

    func create(_ spec: VirtualDisplaySpec) { state.withLock(\.child)?.send(.create(spec)) }

    func arrange(_ placements: [VirtualDisplayPlacement]) {
        let child = state.withLock { state -> VirtualDisplayChild? in
            // 上一次还没答复，说明系统正忙，不再往里堆。
            guard !state.isArranging else { return nil }
            state.isArranging = true
            return state.child
        }
        child?.send(.arrange(placements))
    }

    func kill() { state.withLock(\.child)?.kill() }
}
