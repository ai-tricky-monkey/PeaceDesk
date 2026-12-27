import CoreGraphics
import PeaceDeskCore

// 苹果没有公开手势事件怎么造，这些数都是私有的。类型、字段和阶段见 WebKit 测试工具的 `CoreGraphicsTestSPI.h`，
// 是哪种手势见苹果开源的 IOHIDFamily 里的 `IOHIDEventTypes.h`。系统哪天改了，`GestureEventTests` 会先红。

private extension CGEventType {
    /// `kCGSEventGesture`
    static let gesture = Self(rawValue: 29)!
}

private extension CGEventField {
    /// `kCGEventGestureHIDType`
    static let gestureKind = Self(rawValue: 110)!
    /// `kCGEventGestureZoomValue`
    static let magnification = Self(rawValue: 113)!
    /// `kCGEventGestureRotationValue`
    static let rotation = Self(rawValue: 114)!
    /// `kCGEventGesturePhase`
    static let gesturePhase = Self(rawValue: 132)!
}

private extension TrackpadGesture.Kind {
    var systemValue: Int64 {
        switch self {
        case .magnify: 8 // kIOHIDEventTypeZoom
        case .rotate: 5 // kIOHIDEventTypeRotation
        case .smartMagnify: 22 // kIOHIDEventTypeZoomToggle
        }
    }
}

extension CGEvent {
    /// 位置和修饰键还要另外写。
    static func gesture(_ gesture: TrackpadGesture, from source: CGEventSource?) -> CGEvent? {
        guard let event = CGEvent(source: source) else { return nil }
        event.type = .gesture
        event.setIntegerValueField(.gestureKind, value: gesture.kind.systemValue)
        switch gesture.kind {
        case .magnify: event.setDoubleValueField(.magnification, value: Double(gesture.amount))
        case .rotate: event.setDoubleValueField(.rotation, value: Double(gesture.amount))
        // 触控板自己发的也没有阶段。
        case .smartMagnify: return event
        }
        event.setIntegerValueField(.gesturePhase, value: Int64(gesture.phase.rawValue))
        return event
    }
}
