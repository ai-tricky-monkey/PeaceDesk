import PeaceDeskCore
import PeaceDeskShare

/// 在画面里按了 ⌘V，而刚在这台 Mac 上复制的还没写进那台 Mac 的剪贴板：先扣住这一次，等它到了再补发。
///
/// 按键走 UDP，剪贴板走 TCP，两条路没有先后。不等的话，复制完马上切过去粘贴，出来的是那边的旧内容。
/// 只扣 V 这一个键，别的键和鼠标照常。
@MainActor final class PasteHold {
    /// 按了 ⌘V 却没有粘贴，为什么。
    enum Failure: Equatable {
        /// 等了太久，或者等的时候人又去做别的了。
        case late
        /// 刚复制的送不过去，粘贴出来的只会是旧的。
        case blocked(ClipboardEvent.SkipReason?)
    }

    private struct Held {
        /// 按下的那一刻带着的修饰键。
        let modifiers: ModifierFlags
        /// 等文件时是 nil：没有时限，传到哪了看得见，不想等可以按 Esc。
        var timeout: Task<Void, Never>?
    }

    private static let pasteKey: UInt16 = 0x09, escape: UInt16 = 0x35, copyKeys: Set<UInt16> = [0x07, 0x08]

    private let newestCopy: () -> (change: Int, status: LocalCopy.Status)
    private let hurry: () -> Void
    private let cancelFiles: () -> Void
    private let send: (InputEvent) -> Void
    private let report: (Failure) -> Void
    private let after: @MainActor (Duration, @escaping @MainActor () -> Void) -> Task<Void, Never>
    private var held: Held?
    /// 那台 Mac 上现在按着的修饰键。
    private var pressedModifiers: Set<UInt16> = []
    /// 不用为它扣住的那一份：已经说过送不过去，或者人后来在那台 Mac 上按过 ⌘C，要粘贴的是那边的。
    private var dismissed: Int?
    /// 等满了时限也没送到的那一份。
    private var overdue: Int?

    /// 按过 ⌘V，正等着。
    var isHeld: Bool { held != nil }

    /// - Parameters:
    ///   - newestCopy: 本机剪贴板眼前这一份，和它送到了没有。每次按 ⌘V 都问，不能慢。
    ///   - hurry: 有人在等了，马上送。
    ///   - cancelFiles: 正等着文件，人按了 Esc。
    ///   - send: 直接发给那台 Mac。
    init(newestCopy: @escaping () -> (change: Int, status: LocalCopy.Status), hurry: @escaping () -> Void, cancelFiles: @escaping () -> Void = {},
         send: @escaping (InputEvent) -> Void, report: @escaping (Failure) -> Void,
         after: @escaping @MainActor (Duration, @escaping @MainActor () -> Void) -> Task<Void, Never> = PasteHold.run) {
        self.newestCopy = newestCopy
        self.hurry = hurry
        self.cancelFiles = cancelFiles
        self.send = send
        self.report = report
        self.after = after
    }

    private static func run(after delay: Duration, _ body: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { body() }
        }
    }

    /// 按下一个键、还没发出去时问。返回 true 就先不发。
    func holdsBack(_ press: KeySignal, _ modifiers: ModifierFlags) -> Bool {
        guard press.kind == .press(isRepeat: false) else { return false }
        // 等文件时说了按 Esc 取消，这一下是按给这边的。⌥⌘⎋ 是那台 Mac 的「强制退出」，不算。
        if press.code == Self.escape, modifiers.isDisjoint(with: [.command, .option, .control]), let held, held.timeout == nil {
            giveUp(nil)
            cancelFiles()
            return true
        }
        guard press.code == Self.pasteKey, modifiers.contains(.command), !modifiers.contains(.control) else { return false }
        // 等得着急又按了一下，还是同一次粘贴。
        guard held == nil else { return true }
        let copy = newestCopy()
        guard !isDismissed(copy) else { return false }
        switch copy.status {
        case .settled: return false
        case .blocked(let reason):
            // 只扣头一次。再按就放行：那台 Mac 上可能又复制了别的，这边不一定知道。
            dismissed = copy.change
            report(.blocked(reason))
        case .pending, .files:
            held = Held(modifiers: modifiers)
            wait(for: copy.status)
        }
        return true
    }

    /// 还没看过是什么的不算：文字几十毫秒就到，等一下总没有错。等过一次还没到就不再等，可能剪贴板那条线根本没连上。
    private func isDismissed(_ copy: (change: Int, status: LocalCopy.Status)) -> Bool { copy.change == dismissed && (copy.status != .pending || copy.change == overdue) }

    private func wait(for status: LocalCopy.Status) {
        if status != .pending {
            held?.timeout?.cancel()
            held?.timeout = nil
        } else if held?.timeout == nil {
            held?.timeout = after(.seconds(3)) { [weak self] in
                guard let self, held != nil else { return }
                overdue = newestCopy().change
                giveUp(.late)
            }
        }
        hurry()
    }

    /// 别的按键和鼠标都照常发出去了。人已经在做别的，这时再粘贴，会粘到不该粘的地方。
    func noteSent(_ event: InputEvent) {
        switch event {
        case .key(let code, let isDown, _, let modifiers):
            if ModifierKey.named(code) != nil {
                if isDown { pressedModifiers.insert(code) } else { pressedModifiers.remove(code) }
            } else if isDown {
                interrupt(isEscape: code == Self.escape)
                if Self.copyKeys.contains(code), modifiers.contains(.command) { dismissed = newestCopy().change }
            }
        case .button(_, isDown: true, _, _, _), .capsLockKey(isDown: true): interrupt()
        case .releaseAll: pressedModifiers = []
        case .button, .scroll, .gesture, .capsLockKey, .pointerRested: break
        }
    }

    /// 等文件时不用马上说：还在传，传好了会叫人再按一次。
    private func interrupt(isEscape: Bool = false) {
        guard let held else { return }
        giveUp(isEscape || held.timeout == nil ? nil : .late)
    }

    /// 本机剪贴板那边有了进展。
    func refresh() {
        guard let held else { return }
        let copy = newestCopy()
        switch copy.status {
        case .files where isDismissed(copy), .settled:
            giveUp(nil)
            paste(with: held.modifiers)
        case .pending, .files: wait(for: copy.status)
        case .blocked(let reason):
            dismissed = copy.change
            giveUp(.blocked(reason))
        }
    }

    /// 那次 ⌘V 就当没按过。
    func giveUp(_ failure: Failure?) {
        guard let held else { return }
        held.timeout?.cancel()
        self.held = nil
        if let failure { report(failure) }
    }

    private func paste(with modifiers: ModifierFlags) {
        // 等的时候人多半已经松开了 ⌘，那就替他按一下。
        let released = ModifierKey.sided.filter { modifiers.contains($0.ownBit) && !pressedModifiers.contains($0.code) }.map(\.code)
        for code in released { send(.key(code: code, isDown: true, isRepeat: false, flags: modifiers)) }
        for isDown in [true, false] { send(.key(code: Self.pasteKey, isDown: isDown, isRepeat: false, flags: modifiers)) }
        for code in released.reversed() { send(.key(code: code, isDown: false, isRepeat: false, flags: [])) }
    }
}
