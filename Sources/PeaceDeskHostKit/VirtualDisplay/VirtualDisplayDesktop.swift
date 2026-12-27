import AppKit

/// 上线后读回来的实际模式。
public struct VirtualDisplayReading: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// 0 表示系统没有说。
    public var refreshRate: Double
    /// 在和别的屏互相镜像，尺寸和亮度都会受那块屏牵制。
    public var isMirrored: Bool

    func matches(_ request: VirtualDisplayRequest) -> Bool {
        let isRateRight = refreshRate == 0 || abs(refreshRate - Double(request.refreshRate.rawValue)) < 1
        return width == request.width && height == request.height && pixelWidth == request.pixelWidth && pixelHeight == request.pixelHeight && isRateRight && !isMirrored
    }
}

extension VirtualDisplayReading {
    init(_ mode: CGDisplayMode, isMirrored: Bool) {
        self.init(width: mode.width, height: mode.height, pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight, refreshRate: mode.refreshRate, isMirrored: isMirrored)
    }
}

/// 父进程看到的桌面。这里只有系统调用，测试时整个换成假的。
struct VirtualDisplayDesktop: Sendable {
    struct Screen: Equatable, Sendable {
        let id: CGDirectDisplayID
        let x: Int32
        let y: Int32
        let isMain: Bool
        let isMirroring: Bool
        /// 人另外加的，见 `AddedScreens`。
        var isAdded = false
    }

    let screens: @Sendable () -> [Screen]
    let reading: @Sendable (CGDirectDisplayID) -> VirtualDisplayReading?
    let selectMode: @Sendable (CGDirectDisplayID, VirtualDisplayRequest) -> Void
    /// 高光最多能比界面白色亮几倍，1 就是没有 HDR。AppKit 还没列出这块屏时是 nil。
    let headroom: @Sendable (CGDirectDisplayID) async -> Double?
    let arrange: @Sendable ([VirtualDisplayPlacement]) -> Bool

    static let live = VirtualDisplayDesktop(
        screens: {
            var ids = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
            guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
            let main = CGMainDisplayID()
            return ids.prefix(Int(count)).compactMap { id in
                // 刚消失的屏也能问到边界，是空的，而且原点正好是 (0, 0)，不能当真（macOS 26.7.1 实测）。
                let bounds = CGDisplayBounds(id)
                guard !bounds.isEmpty, let x = Int32(exactly: bounds.minX), let y = Int32(exactly: bounds.minY) else { return nil }
                return Screen(id: id, x: x, y: y, isMain: id == main, isMirroring: CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay,
                              isAdded: CGDisplayVendorNumber(id) == VirtualDisplayIdentity.vendor && CGDisplayModelNumber(id) >= VirtualDisplayIdentity.firstAddedProduct)
            }
        },
        reading: { id in CGDisplayCopyDisplayMode(id).map { VirtualDisplayReading($0, isMirrored: CGDisplayIsInMirrorSet(id) != 0) } },
        selectMode: { id, request in
            guard let mode = mode(of: id, matching: request) else { return }
            _ = commit(.forSession) { CGConfigureDisplayWithDisplayMode($0, id, mode, nil) == .success }
        },
        headroom: { id in
            await MainActor.run { NSScreen.screens.first { $0.cgDirectDisplayID == id }.map { Double($0.maximumPotentialExtendedDynamicRangeColorComponentValue) } }
        },
        // 用 .forAppOnly 的话，被控端一退出又变回去了。
        arrange: { arrange($0, .forSession) })

    static func mode(of id: CGDirectDisplayID, matching request: VirtualDisplayRequest) -> CGDisplayMode? {
        // 高清模式和同样大小的 1 倍模式算“重复”，不加这个选项只列出一个。
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        return (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode])?.first { VirtualDisplayReading($0, isMirrored: false).matches(request) }
    }

    /// 整体平移，让 `id` 落在原点成为主屏，屏和屏的相对位置不变。镜像中的屏跳过：给它设位置会把它拆出镜像。
    static func placements(makingMain id: CGDirectDisplayID, in screens: [Screen]) -> [VirtualDisplayPlacement]? {
        guard let origin = screens.first(where: { $0.id == id }) else { return nil }
        return screens.filter { !$0.isMirroring }.map { VirtualDisplayPlacement(id: $0.id, x: $0.x &- origin.x, y: $0.y &- origin.y) }
    }

    static func arrange(_ placements: [VirtualDisplayPlacement], _ option: CGConfigureOption) -> Bool {
        commit(option) { configuration in placements.allSatisfy { CGConfigureDisplayOrigin(configuration, $0.id, $0.x, $0.y) == .success } }
    }

    private static func commit(_ option: CGConfigureOption, _ change: (CGDisplayConfigRef?) -> Bool) -> Bool {
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success else { return false }
        guard change(configuration) else {
            CGCancelDisplayConfiguration(configuration)
            return false
        }
        return CGCompleteDisplayConfiguration(configuration, option) == .success
    }
}
