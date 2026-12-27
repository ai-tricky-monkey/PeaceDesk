import CoreMedia
import PeaceDeskCore
import PeaceDeskMedia
import Foundation

// 会话要用到的系统能力。正式运行时是真的，测试时换成替身：不录屏，也不动真的键鼠。

/// 采集哪块屏、多大、多快。
public struct CaptureTarget: Equatable, Sendable {
    /// `CGDirectDisplayID`。
    public var display: UInt32
    /// 超过这个宽度就等比缩小；nil 表示原生像素。
    public var maxWidth: Int?
    public var framesPerSecond: Int
    public var wantsHDR: Bool
    /// 读不到光标形状时改为录进画面。
    public var drawsCursor: Bool

    public init(display: UInt32, maxWidth: Int? = nil, framesPerSecond: Int, wantsHDR: Bool = false, drawsCursor: Bool = false) {
        self.display = display
        self.maxWidth = maxWidth
        self.framesPerSecond = framesPerSecond
        self.wantsHDR = wantsHDR
        self.drawsCursor = drawsCursor
    }
}

public enum CaptureState: Equatable, Sendable {
    /// 画面在正常更新，或者屏幕本来就没有变化。
    case running
    /// 正在重建，之前给出的画面可能已经不对了。
    case recovering
    /// 没有授权之类，自己恢复不了。
    case failed(HostProblem)
    /// 坐在这台 Mac 前的人点了系统的「停止共享」。授权还在，但不能跟人对着干：等主控端的人再要一次。
    case stoppedByPerson
}

/// 采集画面。画面和状态通过创建时给的回调送出。
public protocol ScreenCapturing: Sendable {
    /// 开始采集，或改成新的目标。只认最后一次，重复调用无害。
    func capture(_ target: CaptureTarget)
    /// 不管现在好不好，都丢掉旧画面重新采集。
    func rebuild()
    func stop()
}

/// 只采集系统声音。
public protocol SoundCapturing: Sendable {
    /// `capturedAt` 是 `LinkClock` 的微秒。
    func start(onSamples: @escaping @Sendable (_ samples: CMSampleBuffer, _ capturedAt: UInt64) -> Void, onFailure: @escaping @Sendable () -> Void)
    func stop()
}

public protocol CursorWatching: Sendable {
    /// 开始时先报一次当前的光标，之后变了才报。
    func start(onChange: @escaping @Sendable (CursorState) -> Void)
    func stop()
}

public protocol DisplayListing: Sendable {
    /// 能采集的屏，主屏在前。锁屏熄灭后可能一块都没有。
    func displays() -> [DisplayInfo]
    /// 增减、换分辨率、睡眠唤醒时调用。
    func start(onChange: @escaping @Sendable () -> Void)
    func stop()
}

/// 把主控端的键鼠变成本机的事件。
public protocol InputInjecting: Sendable {
    /// 之后的位置都按这块屏换算。
    func aim(at display: UInt32)
    /// `heldButtons` 不为空就是拖动。
    func movePointer(to position: PointerPosition, heldButtons: [UInt8])
    func inject(_ event: InputEvent)
    /// 取消正在进行的拖放，松开左键，拖着的东西不会放在鼠标所在的地方。
    /// - Parameter start: 左键是在这里按下的。
    func cancelDrag(releasingAt start: PointerPosition)
}
