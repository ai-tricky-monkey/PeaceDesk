import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskShare
import Foundation
import Synchronization

/// 收主控端的键鼠：去重、排好顺序、注入，并记着按住了什么，断线时全部抬起。
package final class InputReceiver: Sendable {
    private struct State {
        var lane = InputLaneReceiver()
        var held = HeldInputs()
        var injectedAt: UInt64 = 0
        var actedAt: UInt64 = 0
        var ignoresKeys = false
        var ignoresEverything = false
        var isStopped = false
    }

    private let link: RealtimeLink
    private let injector: any InputInjecting
    private let drags: DragWatch?
    private let state = Mutex(State())

    package init(link: RealtimeLink, injector: any InputInjecting, drags: DragWatch? = nil) {
        self.link = link
        self.injector = injector
        self.drags = drags
    }

    /// 在实时通道的接收队列上调用。返回 false 表示这个包不归键鼠管。
    package func handle(_ packet: RealtimeLink.Packet) -> Bool {
        switch packet.kind {
        case .pointer:
            guard case .pointer(let position)? = try? RealtimeMessage(packet.payload) else { return true }
            state.withLock { if !$0.isStopped { move(to: position, &$0, at: packet.receivedAt) } }
        case .input:
            // 注入放在锁里：`releaseAll` 从别的线程来，不能插到一批事件中间。
            let next = state.withLock { state -> UInt32? in
                guard !state.isStopped else { return nil }
                for event in (try? state.lane.accept(packet.payload)) ?? [] {
                    if case .pointerRested(let position) = event {
                        move(to: position, &state, at: packet.receivedAt)
                    } else {
                        if event.isDeliberate { state.actedAt = packet.receivedAt }
                        if state.ignoresEverything || state.ignoresKeys && event.isKey { continue }
                        if event == .releaseAll { cancelDrag(&state) }
                        inject(state.held.apply(event))
                        state.injectedAt = packet.receivedAt
                    }
                }
                return state.lane.expected
            }
            if let next { link.send(.inputAck(next: next)) }
        default:
            return false
        }
        return true
    }

    private func move(to position: PointerPosition, _ state: inout State, at now: UInt64) {
        guard !state.ignoresEverything, state.held.accept(position) else { return }
        injector.movePointer(to: position, heldButtons: state.held.buttons)
        state.injectedAt = now
    }

    private func inject(_ events: [InputEvent]) {
        for event in events {
            drags?.willInject(event)
            injector.inject(event)
        }
    }

    /// 正拖着文件时，松开左键就等于放在鼠标所在的地方，访达可能把它们移走。不是人自己松的手，都先取消。
    @discardableResult
    private func cancelDrag(_ state: inout State) -> Bool {
        guard let start = drags?.cancel() else { return false }
        _ = state.held.apply(.button(0, isDown: false, clickCount: 1, at: state.held.position, flags: []))
        injector.cancelDrag(releasingAt: start)
        return true
    }

    /// 主控端的人把文件拖出了画面，接着在那边拖，这边的取消。已经放下了，或者又拖起了别的，都不动。
    func takeDrag(_ copy: UUID) { state.withLock { if drags?.isDragging(copy) == true { cancelDrag(&$0) } } }

    /// 最后一次注入键鼠的时刻。
    var injectedAt: UInt64 { state.withLock { $0.injectedAt } }
    /// 人最后一次按键、点击或滚动的时刻。晃鼠标、松开都不算。
    var actedAt: UInt64 { state.withLock { $0.actedAt } }

    /// 那边的屏幕关着时什么都不收。刚点完「关闭屏幕」，手还在动鼠标；要接着用时按的第一下也只用来点亮，不然密码里会多一个字。
    func ignoreEverything(_ ignores: Bool) { set(\.ignoresEverything, to: ignores) }

    /// 正在替人输密码时不收按键：人也在按的话，两边的字混在一起，白白输错一次。
    func ignoreKeys(_ ignores: Bool) { set(\.ignoresKeys, to: ignores) }

    private func set(_ ignoring: WritableKeyPath<State, Bool>, to ignores: Bool) {
        state.withLock { state in
            // 按着的先抬起来，它们自己的抬起接下来也收不到了。
            if ignores {
                cancelDrag(&state)
                inject(state.held.releaseAll())
            }
            state[keyPath: ignoring] = ignores
        }
    }

    /// 返回是否真有东西按着。
    @discardableResult
    func releaseAll() -> Bool {
        state.withLock { state in
            let isDragging = cancelDrag(&state), releases = state.held.releaseAll()
            inject(releases)
            return isDragging || !releases.isEmpty
        }
    }

    /// 换一块屏看之前调。手指可能还捏着，后面的几步会落到新的那块屏上，原来的应用就等不到结束了。
    func cancelGestures() { state.withLock { inject($0.held.cancelGestures()) } }

    /// 会话结束时调：抬起按住的，之后到的一律不注入，否则没有人再替它们抬起来。
    func stop() {
        state.withLock { $0.isStopped = true }
        releaseAll()
    }
}

private extension InputEvent {
    var isKey: Bool {
        switch self {
        case .key, .capsLockKey: true
        default: false
        }
    }

    var isDeliberate: Bool {
        switch self {
        case .key(_, let isDown, _, _), .button(_, let isDown, _, _, _), .capsLockKey(let isDown): isDown
        case .scroll: true
        case .gesture(let gesture, _, _): !gesture.isOver
        case .releaseAll, .pointerRested: false
        }
    }
}
