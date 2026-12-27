import CoreGraphics
import PeaceDeskCore

/// 被控端给遮屏小进程的命令，一行一条，见 `VirtualDisplayLines`。
enum ScreenCoverCommand: Codable, Equatable, Sendable {
    /// 被控端还在，每秒一次。小进程要从主线程上回一声。
    case beat
    /// 画面里已经没有这些黑窗口了，可以黑下来，开始挡键鼠。
    case show
    /// 撤掉，退出。锁着屏的话，等锁屏界面画出来再撤。
    case leave(locksFirst: Bool)
}

/// 小进程给被控端的答复。
enum ScreenCoverReply: Codable, Equatable, Sendable {
    case beat
    /// 现在用的是这些窗口，屏幕增减以后会再说一遍。没收到 `show` 之前几乎看不见。
    case placed([CGWindowID])
    case shown
    /// 有人比划着要收回。它自己会先锁屏再撤，然后退出。
    case takenBack
    /// 这台 Mac 正在注销、重启或者关机，系统请它退出，它这就走。
    case loggingOut
    /// 做不下去了。已经黑下来的，也是先锁屏再撤，然后退出。
    case failed(ScreenCoverFailure)
}
