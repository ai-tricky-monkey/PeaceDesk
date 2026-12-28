import AppKit
import PeaceDeskCore

extension ControllerMenu {
    /// 右键点程序坞的图标时，系统列的窗口下面再接上这些。
    static func makeDockMenu(model: ControllerModel, showDevices: @escaping @MainActor () -> Void) -> NSMenu {
        let menu = NSMenu(), recent = model.hosts.sorted { ($0.lastConnectedAt ?? .distantPast) > ($1.lastConnectedAt ?? .distantPast) }.prefix(8)
        menu.items = recent.map { host in
            // 开着窗口的，「连接」只是把它带到前面。
            ClosureItem(host.name.asLabel.shortened(to: 40), isOn: { model.sessions[host.id]?.phase == .connected }) { model.perform(.connect(host.id)) }
        }
        if !recent.isEmpty { menu.addItem(.separator()) }
        menu.addItem(ClosureItem(String(localized: "我的 Mac"), run: showDevices))
        return menu
    }
}

extension String {
    /// 菜单和窗口顶上的一条都放不下太长的名字。
    func shortened(to count: Int) -> String { self.count > count ? prefix(count) + "…" : self }
}
