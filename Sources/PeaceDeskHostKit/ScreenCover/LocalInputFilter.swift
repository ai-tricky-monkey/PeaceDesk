import CoreGraphics

/// 遮着屏幕时，这台 Mac 自己的键盘鼠标发来的事件哪些还得放过去，有没有人比划着要收回。不碰系统，时刻由调用方传入，微秒。
struct LocalInputFilter {
    enum Event: Equatable {
        case keyDown(Int64, isRepeat: Bool)
        case keyUp(Int64)
        /// 0 是左键。
        case buttonDown(Int64)
        case buttonUp(Int64)
        /// 变过以后还按着的修饰键。
        case modifiers(CGEventFlags)
        /// 移动、滚动、媒体键这些。
        case other
    }

    enum Verdict: Equatable { case pass, block, takeBack }

    /// 收回的两种手势。安全输入开着时键盘的事件到不了这里，所以鼠标也留一条路。
    private enum Strike {
        case escape, click
        /// 三下要在这么久之内。
        var window: UInt64 { self == .escape ? 2_000_000 : 1_000_000 }
    }

    static let modifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]
    private static let escape: Int64 = 53

    /// 开始挡之前就按着、还没松开的修饰键。
    private var heldBefore: CGEventFlags
    /// 按下时挡掉的，松开也挡。不在里面的是开始挡之前就按着的，松开要放过去，不然系统以为它一直按着。
    private var blockedKeys: Set<Int64> = []
    private var blockedButtons: Set<Int64> = []
    private var strikes: [UInt64] = []
    private var lastStrike: Strike?

    init(held: CGEventFlags = []) { heldBefore = held.intersection(Self.modifiers) }

    mutating func judge(_ event: Event, at now: UInt64) -> Verdict {
        switch event {
        case .keyDown(let code, let isRepeat):
            // 开始挡之前就按住不放的，也会一直重复。
            guard !isRepeat else { return .block }
            blockedKeys.insert(code)
            return strike(code == Self.escape ? .escape : nil, at: now)
        case .buttonDown(let button):
            blockedButtons.insert(button)
            return strike(button == 0 ? .click : nil, at: now)
        case .keyUp(let code): return blockedKeys.remove(code) == nil ? .pass : .block
        case .buttonUp(let button): return blockedButtons.remove(button) == nil ? .pass : .block
        case .modifiers(let flags):
            let held = flags.intersection(Self.modifiers)
            guard held != heldBefore, held.isSubset(of: heldBefore) else { return .block }
            heldBefore = held
            return .pass
        case .other: return .block
        }
    }

    /// 要连着来：中间按了别的就从头数。
    private mutating func strike(_ strike: Strike?, at now: UInt64) -> Verdict {
        if strike != lastStrike { strikes = [] }
        lastStrike = strike
        guard let strike else { return .block }
        strikes = strikes.filter { now &- $0 < strike.window } + [now]
        guard strikes.count == 3 else { return .block }
        strikes = []
        return .takeBack
    }
}
