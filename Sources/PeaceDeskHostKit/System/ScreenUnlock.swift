import CoreGraphics
import PeaceDeskCore
import PeaceDeskLink
import Foundation
import IOKit
import notify
import Synchronization

/// 替人打一遍密码，走到了哪一步。只管先后和时机：密码和系统都不经过它，时间由调用方传入，微秒。
package struct UnlockAttempt: Sendable {
    /// 锁屏界面现在的样子。四样都对，打的字才会进密码框。
    package struct Screen: Equatable, Sendable {
        package var isLocked: Bool
        /// 密码界面出来了。
        package var showsPasswordField: Bool
        /// 键盘正归 loginwindow 独占：它的密码框在等字。
        package var isTakingPassword: Bool
        /// 眼前就是这个用户的锁屏。登录窗口、切到了别的用户，都不是。
        package var isOnScreen: Bool

        package init(isLocked: Bool, showsPasswordField: Bool, isTakingPassword: Bool, isOnScreen: Bool) {
            self.isLocked = isLocked
            self.showsPasswordField = showsPasswordField
            self.isTakingPassword = isTakingPassword
            self.isOnScreen = isOnScreen
        }

        var isReady: Bool { isLocked && showsPasswordField && isTakingPassword && isOnScreen }
    }

    package struct Timing: Sendable {
        /// 点亮屏幕后，密码框最多等这么久。
        package var untilReady: UInt64 = 5_000_000
        /// 密码框刚出来时，loginwindow 还会再设两次焦点，这时打的字会丢。
        package var untilSettled: UInt64 = 600_000
        package var betweenKeys: UInt64 = 15_000
        /// 按下回车后这么久还锁着，就是密码不对。
        package var untilRejected: UInt64 = 6_000_000
        package var betweenLooks: UInt64 = 50_000
        package init() {}
    }

    enum Step: Equatable {
        case look(after: UInt64)
        case type(character: Int)
        case pressEnter
        case finish(UnlockResult)
    }

    private enum Phase { case waiting(readySince: UInt64?), typing(typed: Int), confirming(until: UInt64) }

    private let length: Int, timing: Timing, deadline: UInt64
    private var phase = Phase.waiting(readySince: nil)

    init(length: Int, timing: Timing, at now: UInt64) {
        self.length = length
        self.timing = timing
        deadline = now &+ timing.untilReady
    }

    /// 每打一个字之前都要重新看一眼屏幕，拿来问下一步。
    mutating func next(_ screen: Screen, isCancelled: Bool = false, at now: UInt64) -> Step {
        switch phase {
        case .waiting(let readySince):
            // 还没打字，桌面就开着，或者有人先解开了。
            guard screen.isLocked || !screen.isOnScreen else { return .finish(.notLocked) }
            guard !isCancelled else { return .finish(.notReady) }
            guard screen.isReady else {
                phase = .waiting(readySince: nil)
                return now < deadline ? .look(after: timing.betweenLooks) : .finish(.notReady)
            }
            let since = readySince ?? now
            phase = .waiting(readySince: since)
            guard now &- since >= timing.untilSettled else { return .look(after: timing.betweenLooks) }
            phase = .typing(typed: 1)
            return .type(character: 0)
        case .typing(let typed):
            // 有人在那台 Mac 前面解了锁，或者密码框没了：剩下的字会打进桌面上的应用里，更不能按回车。
            guard screen.isReady, !isCancelled else { return .finish(.interrupted) }
            guard typed < length else {
                phase = .confirming(until: now &+ timing.untilRejected)
                return .pressEnter
            }
            phase = .typing(typed: typed + 1)
            return .type(character: typed)
        case .confirming(let until):
            // 回车收不回来，被取消了也要看到结果。
            guard screen.isLocked else { return .finish(.unlocked) }
            return now < until ? .look(after: timing.betweenLooks) : .finish(.rejected)
        }
    }
}

/// 替主控端把登录密码打进锁屏界面。只有被控端自己能在两个字之间再看一眼屏幕，隔着网络做不到。
///
/// 一次锁屏最多替人打一遍：再错几次系统会越锁越久，密码改了也该由人来输。
package final class ScreenUnlock: Sendable {
    package enum Key: Equatable, Sendable { case character(Unicode.Scalar), enter }

    package struct System: Sendable {
        var readScreen: @Sendable () -> UnlockAttempt.Screen
        /// 点亮屏幕，把密码界面请出来。
        var wakeDisplay: @Sendable () -> Void
        /// 按一下再松开。
        var press: @Sendable (Key) -> Void
        /// 解锁了才返回。
        var untilUnlocked: @Sendable () async -> Void

        package init(readScreen: @escaping @Sendable () -> UnlockAttempt.Screen, wakeDisplay: @escaping @Sendable () -> Void, press: @escaping @Sendable (Key) -> Void,
                     untilUnlocked: @escaping @Sendable () async -> Void) {
            self.readScreen = readScreen
            self.wakeDisplay = wakeDisplay
            self.press = press
            self.untilUnlocked = untilUnlocked
        }
    }

    private struct State {
        var last: Task<UnlockResult, Never>?
        /// 这次锁屏已经替人打过一遍了，结果是它。
        var spent: UnlockResult?
        var untilUnlocked: Task<Void, Never>?
    }

    private static let maximumLength = 256
    private let system: System
    private let timing: UnlockAttempt.Timing
    private let state = Mutex(State())

    package init(system: System, timing: UnlockAttempt.Timing = UnlockAttempt.Timing()) {
        self.system = system
        self.timing = timing
    }

    deinit { state.withLock { $0.untilUnlocked?.cancel() } }

    /// 见 `HostServices.unlock`。
    package func unlock(with password: Data, onTyped: @escaping @Sendable () -> Void = {}) async -> UnlockResult {
        let attempt = state.withLock { state in
            // 一个接一个来。上一遍有了结果，才知道还用不用打。
            let attempt = Task { [self, earlier = state.last] in
                _ = await earlier?.value
                return await type(password, onTyped)
            }
            state.last = attempt
            return attempt
        }
        return await withTaskCancellationHandler { await attempt.value } onCancel: { attempt.cancel() }
    }

    private func type(_ password: Data, _ onTyped: @Sendable () -> Void) async -> UnlockResult {
        guard var characters = Self.characters(of: password) else { return .rejected }
        // 网络和 JSON 那边的几份归系统管，抹不到；自己这份用完就抹掉。
        defer { characters.withUnsafeMutableBytes { _ = memset_s($0.baseAddress!, $0.count, 0, $0.count) } }
        if system.readScreen().isLocked, let spent = state.withLock({ $0.spent }) { return spent }

        // 没有它，人不在的时候系统会把每次等待都拖长好几倍。
        let lowLatency = LowLatencyActivity(reason: String(localized: "正在解锁"))
        defer { withExtendedLifetime(lowLatency) {} }
        system.wakeDisplay()
        var attempt = UnlockAttempt(length: characters.count, timing: timing, at: LinkClock.now())
        while true {
            switch attempt.next(system.readScreen(), isCancelled: Task.isCancelled, at: LinkClock.now()) {
            case .look(let delay):
                await Self.pause(delay)
            case .type(let index):
                system.press(.character(characters[index]))
                await Self.pause(timing.betweenKeys)
            case .pressEnter:
                system.press(.enter)
                onTyped()
            case .finish(let result):
                if result == .interrupted || result == .rejected { spend(on: result) }
                return result
            }
        }
    }

    /// 等人自己解开以后，下一次锁屏才又能替他打。
    private func spend(on result: UnlockResult) {
        state.withLock {
            $0.spent = result
            $0.untilUnlocked = Task { [weak self, system] in
                await system.untilUnlocked()
                self?.state.withLock { $0.spent = nil }
            }
        }
    }

    /// 另起一个任务来等，被取消了也照样等满：按过回车以后还要接着看结果。
    private static func pause(_ microseconds: UInt64) async { await Task { try? await Task.sleep(for: .microseconds(Int64(microseconds))) }.value }

    /// 空的、太长的、不是文字的、带换行和控制符的，都不会是能在锁屏界面输的密码，返回 nil。不经过 String，它的内存抹不掉。
    static func characters(of password: Data) -> [Unicode.Scalar]? {
        guard (1...maximumLength).contains(password.count) else { return nil }
        var characters: [Unicode.Scalar] = [], bytes = password.makeIterator(), decoder = UTF8()
        // 一次要够，中途换地方的话旧的那份就抹不到了。
        characters.reserveCapacity(password.count)
        while true {
            switch decoder.decode(&bytes) {
            case .scalarValue(let character) where character.properties.generalCategory != .control: characters.append(character)
            case .emptyInput: return characters
            case .scalarValue, .error: return nil
            }
        }
    }
}

extension ScreenUnlock.System {
    /// - Parameter untilUnlocked: 解锁了才返回。
    static func live(wakeDisplay: @escaping @Sendable () -> Void, untilUnlocked: @escaping @Sendable () async -> Void) -> Self {
        // loginwindow 用它公布密码界面在不在，读它不要任何授权。
        var lockScreen: Int32 = -1
        _ = notify_register_check("com.apple.sessionagent.screenLockUIIsShowing", &lockScreen)
        nonisolated(unsafe) let source = CGEventSource(stateID: .hidSystemState)
        return Self(
            readScreen: { [lockScreen] in readScreen(lockScreen) }, wakeDisplay: wakeDisplay,
            press: { key in
                let (code, text): (CGKeyCode, [UniChar]) = switch key {
                // 带着字一起发，不看那边是什么键盘布局。
                case .character(let character): (49, Array(character.utf16))
                case .enter: (36, [])
                }
                for isDown in [true, false] {
                    guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown) else { return }
                    // 刚合成过 ⌃⌘Q 锁屏的话，不清掉就会沾上 ⌃⌘。
                    event.flags = []
                    if !text.isEmpty { event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text) }
                    event.post(tap: .cghidEventTap)
                }
            },
            untilUnlocked: untilUnlocked)
    }

    /// 读不到的一律当成不对：宁可不打，也不能打到别处去。
    private static func readScreen(_ lockScreen: Int32) -> UnlockAttempt.Screen {
        var isShowing: UInt64 = 0
        let status = notify_get_state(lockScreen, &isShowing)
        let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        return UnlockAttempt.Screen(isLocked: ScreenLock.System.isConsoleLocked() ?? false, showsPasswordField: status == 0 && isShowing == 1,
                                    isTakingPassword: (session["kCGSSessionSecureInputPID"] as? pid_t).map(isLoginWindow) ?? false,
                                    isOnScreen: session["kCGSSessionOnConsoleKey"] as? Bool ?? false)
    }

    private static func isLoginWindow(_ process: pid_t) -> Bool {
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(process, &path, UInt32(path.count))
        return length > 0 && String(decoding: path.prefix(Int(length)), as: UTF8.self) == "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"
    }
}
