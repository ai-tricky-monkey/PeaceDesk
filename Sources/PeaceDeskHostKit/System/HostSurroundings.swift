import AppKit
import PeaceDeskCore
import IOKit.ps
import IOKit.pwr_mgt

/// 拔电源、合盖子、打开别的软件，系统都不会来通知，所以每次刷新都现查。
struct HostSurroundings: Equatable, Sendable {
    struct Power: Equatable, Sendable {
        var isOnAC: Bool
        /// 没有电池的是 nil。
        var batteryPercent: Int?
    }

    /// 没查出来是 nil。
    var power: Power?
    /// 没有盖子的台式机是 nil。
    var isLidClosed: Bool?
    /// 自己建的那块不算。
    var hasExternalDisplay = false
    /// 正在运行的其他远程控制软件。
    var otherRemoteApps: [String] = []
}

extension HostSurroundings {
    @MainActor static func read(displays: any DisplayListing, isBuiltIn: (CGDirectDisplayID) -> Bool = { CGDisplayIsBuiltin($0) != 0 }) -> HostSurroundings {
        HostSurroundings(power: readPower(), isLidClosed: readLid(), hasExternalDisplay: displays.displays().contains { !$0.isVirtual && !isBuiltIn($0.id) },
                         otherRemoteApps: remoteApps(among: NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)))
    }

    /// 只看标识的开头：同一家的主程序和后台那一份，标识的结尾不一样。
    static func remoteApps(among identifiers: [String]) -> [String] {
        let known = [("com.youqu.todesk", "ToDesk"), ("com.oray.sunlogin", String(localized: "向日葵")), ("com.netease.uuremote", String(localized: "UU 远程")), ("com.teamviewer.", "TeamViewer"),
                     ("com.philandro.anydesk", "AnyDesk"), ("com.carriez.rustdesk", "RustDesk")]
        return known.filter { known in identifiers.contains { $0.lowercased().hasPrefix(known.0) } }.map(\.1)
    }

    private static func readPower() -> Power? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let provider = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() else { return nil }
        let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] ?? []
        let battery = sources.compactMap { IOPSGetPowerSourceDescription(snapshot, $0)?.takeUnretainedValue() as? [String: Any] }
            .first { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }
        return Power(isOnAC: provider as String == kIOPSACPowerValue, batteryPercent: battery?[kIOPSCurrentCapacityKey] as? Int)
    }

    private static func readLid() -> Bool? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, kAppleClamshellStateKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
    }
}
