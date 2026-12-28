import PeaceDeskCore
import Foundation

/// 「只打开一个应用」里的一行。
struct AppWindowChoice: Identifiable, Equatable {
    let window: AppWindow
    let label: String
    var id: UInt32 { window.id }

    /// 菜单不能让一个标题撑得很宽。
    private static let longest = 40

    /// 只写应用名。同一个应用开着好几个窗口时，再写上标题才分得清。
    static func all(_ windows: [AppWindow]) -> [AppWindowChoice] {
        let counts = Dictionary(grouping: windows, by: \.app).mapValues(\.count)
        return windows.map { window in
            let app = shortened(window.app.asLabel)
            guard counts[window.app, default: 0] > 1 else { return AppWindowChoice(window: window, label: app) }
            let title = shortened(window.title.asLabel)
            return AppWindowChoice(window: window, label: "\(app) · \(title.isEmpty ? "\(window.width) × \(window.height)" : title)")
        }.sorted { one, other in
            for order in [one.window.app.localizedStandardCompare(other.window.app), one.label.localizedStandardCompare(other.label)] where order != .orderedSame { return order == .orderedAscending }
            return one.id < other.id
        }
    }

    private static func shortened(_ name: String) -> String { name.count > longest ? name.prefix(longest) + "…" : name }
}

extension AppWindow {
    /// 那台 Mac 的菜单栏多高。外接显示器上实测是 30 点，差一点也只是窗口跟着高矮一点。
    private static let menuBar = 30

    /// 给它单独加的那块屏多大：窗口多大就多大，上面留出菜单栏，这台 Mac 上要放得下。
    func screenShape(on local: LocalScreen) -> VirtualDisplayShape {
        /// 每一种大小，那台 Mac 都会记住一块新的屏。凑成 8 的倍数，窗口差几点时还是同一块。
        func fitted(_ length: Int, atLeast least: Int, atMost most: CGFloat) -> Int { max(least, min((length + 7) / 8 * 8, Int(most) / 8 * 8)) }
        return VirtualDisplayShape(width: fitted(width, atLeast: 800, atMost: local.room.width), height: fitted(height + Self.menuBar, atLeast: 600, atMost: local.room.height), scale: local.shape.scale)
    }
}

extension RemoteSessionModel {
    /// 另外加的这一块是给哪个应用用的。空着的一块是 nil。
    func app(on slot: Int?) -> String? { wantedScreens.first { $0.slot == slot }?.app }

    /// 给应用加的那块屏，叫应用的名字。
    func name(of screen: DisplayInfo) -> String { app(on: addedScreens.first { $0.display == screen.id }?.slot) ?? screen.name }

    /// 那台 Mac 能不能把应用的窗口单独搬出来。
    var offersToOpenApps: Bool { offersToAddScreen && abilities.contains(.movesAppWindows) }

    /// 现在为什么不能再单独打开一个。能开是 nil。
    var reasonNotToOpenApp: String? {
        if canAddScreen { return nil }
        return wantedScreens.count < AddedScreen.most ? String(localized: "最多开三个新窗口，先关掉一个") : String(localized: "另建的屏幕最多两块，先关掉一个窗口")
    }
}
