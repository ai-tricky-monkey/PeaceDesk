import AppKit
import PeaceDeskCore
import Synchronization

/// 列出能采集的屏，有变化时通知。哪个线程都能用，靠主线程的 RunLoop 收系统通知。
public final class DisplayList: DisplayListing {
    /// 任何线程都能读到的部分。
    struct Screen: Sendable {
        var id: UInt32
        var vendor: UInt32
        var model: UInt32
        var isMain: Bool
        /// 旋转之后的大小。
        var points: CGSize
        /// 每点几个像素。
        var scale: Double
        /// 系统不说时是 0。
        var refreshRate: Double
    }

    /// 只能在主线程读的部分。
    struct Details: Sendable {
        var name: String
        var refreshRate: Double
        var supportsHDR: Bool
    }

    struct System: Sendable {
        var screens: @Sendable () -> [Screen]
        var details: @MainActor @Sendable () -> [UInt32: Details]
        var observeChanges: @Sendable (_ onChange: @escaping @Sendable () -> Void) -> @Sendable () -> Void
    }

    private struct State {
        var details: [UInt32: Details] = [:]
        var onChange: (@Sendable () -> Void)?
        var stopObserving: (@Sendable () -> Void)?
        var isMerging = false
    }

    private let isVirtualVendor: @Sendable (UInt32) -> Bool
    private let system: System
    private let mergeInterval: Double
    private let state = Mutex(State())

    /// - Parameter isVirtualVendor: 按厂商号认出自己建的虚拟屏。
    public convenience init(isVirtualVendor: @escaping @Sendable (UInt32) -> Bool = { _ in false }) {
        self.init(isVirtualVendor: isVirtualVendor, system: .live, mergeInterval: 0.3)
    }

    init(isVirtualVendor: @escaping @Sendable (UInt32) -> Bool, system: System, mergeInterval: Double) {
        self.isVirtualVendor = isVirtualVendor
        self.system = system
        self.mergeInterval = mergeInterval
    }

    deinit { stop() }

    public func displays() -> [DisplayInfo] {
        let screens = system.screens().filter { !$0.isPlaceholder }
        if Thread.isMainThread { MainActor.assumeIsolated { refreshDetails() } }
        let details = state.withLock { $0.details }
        // 主线程可能正忙，这次先用现成的。补上以后当成一次变化，让人再读一遍。
        let missing = screens.map(\.id).filter { details[$0] == nil }
        if !missing.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                refreshDetails()
                let (details, onChange) = state.withLock { ($0.details, $0.onChange) }
                if missing.contains(where: { details[$0] != nil }) { onChange?() }
            }
        }
        return screens.map {
            let detail = details[$0.id], refreshRate = $0.refreshRate > 0 ? $0.refreshRate : detail?.refreshRate ?? 60
            return DisplayInfo(id: $0.id, name: detail?.name ?? String(localized: "显示器 \(String(describing: $0.id))"), width: Int(($0.points.width * $0.scale).rounded()), height: Int(($0.points.height * $0.scale).rounded()),
                               refreshRate: refreshRate, scale: $0.scale, isMain: $0.isMain, isVirtual: isVirtualVendor($0.vendor), supportsHDR: detail?.supportsHDR ?? false)
        }.sorted { $0.isMain && !$1.isMain }
    }

    /// `onChange` 来自主线程，这时读到的已经是新的。
    public func start(onChange: @escaping @Sendable () -> Void) {
        stop()
        let stopObserving = system.observeChanges { [weak self] in self?.somethingChanged() }
        state.withLock {
            $0.onChange = onChange
            $0.stopObserving = stopObserving
        }
    }

    public func stop() {
        let stopObserving = state.withLock {
            defer { $0.stopObserving = nil }
            $0.onChange = nil
            return $0.stopObserving
        }
        stopObserving?()
    }

    /// 插一次显示器，系统会来好几次通知。第一次之后等一小会儿，合成一次。
    private func somethingChanged() {
        let isMerging = state.withLock {
            defer { $0.isMerging = true }
            return $0.isMerging
        }
        guard !isMerging else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + mergeInterval) { [weak self] in
            let onChange = self?.state.withLock {
                $0.isMerging = false
                return $0.onChange
            }
            guard let self, let onChange else { return }
            refreshDetails()
            onChange()
        }
    }

    @MainActor
    private func refreshDetails() {
        let details = system.details()
        state.withLock { $0.details = details }
    }
}

extension DisplayList.Screen {
    /// 屏幕全熄了时系统放的一块假屏（厂商 unkn、型号 virt），采集它只会报错。
    var isPlaceholder: Bool { vendor == 0x756E_6B6E && model == 0x7669_7274 }
}

extension DisplayList.System {
    static let live = Self(screens: {
        // 熄掉的屏不在「活动」的名单里：锁屏熄灭后这里可能是空的。
        var ids = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { id in
            let mode = CGDisplayCopyDisplayMode(id), width = mode?.width ?? 0
            return DisplayList.Screen(id: id, vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id), isMain: id == CGMainDisplayID(), points: CGDisplayBounds(id).size,
                                      scale: mode.map { width > 0 ? Double($0.pixelWidth) / Double(width) : 1 } ?? 1, refreshRate: mode?.refreshRate ?? 0)
        }
    }, details: {
        var details: [UInt32: DisplayList.Details] = [:]
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            details[id.uint32Value] = DisplayList.Details(name: screen.localizedName, refreshRate: Double(screen.maximumFramesPerSecond),
                                                          supportsHDR: screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1)
        }
        return details
    }, observeChanges: ScreenChanges.observeDisplays)
}
