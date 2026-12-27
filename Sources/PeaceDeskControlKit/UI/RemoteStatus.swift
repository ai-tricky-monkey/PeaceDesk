import PeaceDeskCore
import Foundation
import Observation

/// 远程窗口自己的状态，和连接无关。
@MainActor @Observable final class RemoteWindowState {
    /// 有文件正拖在窗口上。
    var isReceivingDrop = false
    /// 统计里的「详细」展开着。
    var showsStatisticsDetail = false
    /// 全屏时顶上的胶囊正放着，提示要让到它下面。
    var showsCapsule = false
    /// 这几件事会话做不了，要应用帮忙。没给就不显示按钮。
    var openLocalNetworkSettings: (@MainActor () -> Void)?
    var showDevices: (@MainActor () -> Void)?
    var openWebPage: (@MainActor (WebPage) -> Void)?
    @ObservationIgnored var close: @MainActor () -> Void = {}
    /// 在那台 Mac 上建一块屏来看时，和这台 Mac 的屏幕一样大。
    @ObservationIgnored var localScreenShape: () -> VirtualDisplayShape = { VirtualDisplayShape(width: 1920, height: 1080, scale: 2) }
    /// 桌面大小跟着窗口变时，现在该多大。窗口装好以后才接上。
    @ObservationIgnored var windowShape: () -> VirtualDisplayShape? = { nil }
    /// 回不了头的事先问一句。盖在画面上的那一层装好以后才接上。
    @ObservationIgnored var ask: @MainActor (RemoteQuestion) -> Void = { _ in }
    let tips = RemoteTips()
    let firstPicture = FirstPictureWatch()
    let desktopSize = DesktopSizeWatch()
    let network = NetworkWatch()
    /// 放大画面看小字。主菜单里的「屏幕」会把这份状态留到下次打开，不能让关掉的窗口连画面也留着。
    @ObservationIgnored weak var magnifier: PictureMagnifier?
}

extension RemoteSessionModel {
    /// 连着却没有画面的原因。同时有好几个时只说最要紧的，处理完再说下一个。
    var blockingProblem: HostProblem? {
        [HostProblem.screenRecordingDenied, .localNetworkDenied, .noDisplay, .captureFailed, .encoderFailed].first(where: problems.contains)
    }

    /// 看得到那台 Mac 现在的样子。看不到时说卡片，看得到时说提示。
    var showsPicture: Bool { phase == .connected && hasPicture && blockingProblem == nil }
}

/// 没有画面时，居中的一张卡片：发生了什么、现在能做什么。
struct RemoteStatus {
    struct Button: Identifiable {
        /// 多半要点的那个响应回车，放弃的那个响应 Esc。
        enum Role { case recommended, cancel }
        var title: String
        var role: Role?
        var isEnabled = true
        var press: @MainActor () -> Void
        var id: String { title }
    }

    /// 在等的时候，写着已经过了多久。
    enum Waiting: Equatable {
        /// 从这句话出现时算起。
        case sinceShown
        case disconnected(Date)
    }

    /// nil 表示正在找那台 Mac，转圈。
    var symbol: String?
    var title: String
    var detail: String?
    var waiting: Waiting?
    /// 等得太久才加上的一句话和一个按钮。
    var late: (detail: String, button: Button)?
    /// 收进「其他办法…」的。
    var detours: [Button] = []
    /// 卡片上写不下的，打开官网去看。
    var guide: Button?
    /// 最多两个。
    var buttons: [Button]
}

/// 把会话的状态翻译成人话，配上能处理它的按钮。
@MainActor struct RemoteStatusWording {
    let model: RemoteSessionModel
    let window: RemoteWindowState

    /// 标题栏里名字下面的一行，平时空着。
    var subtitle: String {
        guard model.showsPicture, !model.isMini else { return "" }
        if window.desktopSize.isChanging { return "正在换桌面大小…" }
        if !model.isControlling { return "点一下画面继续" }
        if let slowness = window.network.slowness { return "网络有点慢 · \(slowness)" + (model.route.map { " · " + Wording.route($0.kind) } ?? "") }
        return model.features.contains(.clipboard) && (model.sendsClipboard || model.receivesClipboard) ? "剪贴板共用中" : ""
    }

    /// 只要没有画面就有。
    var card: RemoteStatus? {
        switch model.phase {
        case .connecting: connecting
        case .reconnecting(let since): reconnecting(since)
        case .ended(let end): ended(end)
        case .connected: model.blockingProblem.map(blocked) ?? (model.hasPicture ? nil : waitingForPicture)
        }
    }

    // MARK: 从点下连接到看见画面

    private var connecting: RemoteStatus {
        switch model.step {
        case .finding: RemoteStatus(title: "正在找「\(model.hostName.asLabel)」", detail: callProgress ?? earlyReason, waiting: .sinceShown, buttons: [cancel])
        // 等的是人，不用替他数秒。
        case .confirmingOwner: RemoteStatus(symbol: "touchid", title: "等你按指纹", detail: "也可以输这台 Mac 的登录密码。", buttons: [cancel])
        case .opening: RemoteStatus(symbol: "display", title: "正在连接「\(model.hostName.asLabel)」", waiting: .sinceShown, buttons: [cancel])
        case .waitingForPicture: waitingForPicture
        }
    }

    private var waitingForPicture: RemoteStatus {
        if window.firstPicture.isOverdue, let outOfSight { return outOfSight }
        return RemoteStatus(symbol: "display", title: "连上了，等第一帧画面", waiting: .sinceShown, late: model.screen == .unlocked ? ("那台 Mac 的屏幕上可能有授权弹窗。", openScreenSharing()) : nil, buttons: [cancel])
    }

    /// 锁着屏、停在登录窗口，又没有画面，就没法在这里输密码。系统的「屏幕共享」进得去。
    private var outOfSight: RemoteStatus? {
        let buttons = [button("刷新画面", nil, .rebuildPicture), openScreenSharing(.recommended)]
        return switch model.screen {
        case .unlocked: nil
        case .locked: RemoteStatus(symbol: "lock.circle", title: "那台 Mac 锁着屏，看不到画面", detail: "用系统的「屏幕共享」解锁，解开以后这里会自己接上。", buttons: buttons)
        case .loginWindow: RemoteStatus(symbol: "person.crop.circle", title: "那台 Mac 停在登录窗口，看不到画面", detail: "用系统的「屏幕共享」登录，登录后这里会自己接上。", buttons: buttons)
        }
    }

    private func reconnecting(_ since: Date) -> RemoteStatus {
        // 断线的一瞬间人可能还在打字，Esc 不能算作要断开。
        let disconnect = RemoteStatus.Button(title: "断开") { window.close() }, buttons = [disconnect, button("现在重试", .recommended, .reconnect)]
        if model.waitsForOwner {
            return RemoteStatus(symbol: "touchid", title: "要再按一次指纹", detail: "隔了大半天，要再确认一次是你本人。", waiting: .disconnected(since), buttons: [disconnect, reconnect()])
        }
        // 人自己让它重启的，不是出了故障。它起来以后停在登录窗口，PeaceDeskHost 还没运行，叫也叫不起来。
        if model.powerCommand == .restart, model.powerProgress == .committed {
            return RemoteStatus(title: "那台 Mac 重启了，还没连回来", detail: "起来以后，多半要先登录一次才连得上。\n在家的话，可以用「屏幕共享」登录。", waiting: .disconnected(since), detours: detours, buttons: buttons)
        }
        // 用着用着断的会一直试下去，那台 Mac 退出了、断网了，都要从这里找别的办法。
        return RemoteStatus(title: "连接断了，正在重连", detail: callProgress ?? earlyReason ?? "画面停在断开前的样子。", waiting: .disconnected(since),
                            detours: model.unreachableReason == nil ? [] : (canCallHost ? [callHost()] : []) + detours, buttons: buttons)
    }

    /// 还在试的时候就查出了原因，先说一句。没有回音说明不了什么，不说。
    private var earlyReason: String? { [nil, .silent, .privateAddressUnknown].contains(model.unreachableReason) ? nil : unreachable.title + "。" }

    // MARK: 结束的每一种原因

    private func ended(_ end: ConnectionEnd) -> RemoteStatus? {
        let toDevices = window.showDevices.map { [RemoteStatus.Button(title: "去重新配对", role: .recommended, press: $0)] } ?? []
        switch end {
        // 人自己断开的，窗口跟着就关了，不用再告诉他。
        case .disconnected: return nil
        case .unreachable: return unreachable
        // 不响应回车：手快按一下，就把刚睡着的叫醒了。
        case .asleep:
            return RemoteStatus(symbol: "moon.zzz", title: "那台 Mac 睡着了", detail: "多半叫不醒，要有人碰一下它的键盘。\n醒了以后，点「现在重试」。", buttons: [closeWindow, button("现在重试", nil, .reconnect)])
        case .shutDown:
            return RemoteStatus(symbol: "power.circle", title: "那台 Mac 关机了", detail: "要有人按它的电源键才会再开。\n开机登录以后，点「现在重试」。", buttons: [closeWindow, button("现在重试", nil, .reconnect)])
        case .byHost(.takenOver(let name, let address, let time)):
            // 不响应回车：手快按一下就抢回来，两边会互相抢。
            return RemoteStatus(symbol: "arrow.left.arrow.right.circle", title: "现在由「\(name.asLabel)」控制",
                                detail: "\(Wording.moment(time)) \(address.map { "从 \($0.asLabel) " } ?? "")连过来的。\n不认识它，就到那台 Mac 上取消它的配对。",
                                buttons: [closeWindow, reconnect(nil)])
        case .byHost(.unpaired):
            return RemoteStatus(symbol: "person.crop.circle.badge.xmark", title: "那台 Mac 取消了配对", detail: "重新配对一次就能再连，要有人在它前面点一下。", buttons: [closeWindow] + toDevices)
        case .refused:
            return RemoteStatus(symbol: "person.crop.circle.badge.questionmark", title: "那台 Mac 不认识这台 Mac", detail: "多半取消过配对。\n重新配对一次就能再连，要有人在它前面点一下。",
                                buttons: [closeWindow] + toDevices)
        case .byHost(.stoppedAtHost):
            // 那边点「断开」和「断开并停止」，发来的是同一句。
            return RemoteStatus(symbol: "hand.raised.circle", title: "那台 Mac 断开了连接", detail: "有人在它前面点了断开。\n连不回去的话，要在它的菜单栏里恢复接受连接。",
                                buttons: [closeWindow, reconnect()])
        case .byHost(.hostQuit):
            return RemoteStatus(symbol: "power.circle", title: "那台 Mac 上的 PeaceDeskHost 退出了", detail: "要是在重启或更新，等一会儿再连。", detours: detours, buttons: [closeWindow, reconnect()])
        case .byHost(.versionMismatch(let host)):
            return RemoteStatus(symbol: "arrow.down.circle", title: "两台 Mac 上的版本对不上",
                                detail: host < SessionProtocol.version ? "更新那台 Mac 上的 PeaceDeskHost，再来连。" : "更新这台 Mac 上的 PeaceDesk，再来连。", buttons: [closeWindow, reconnect()])
        case .localNetworkDenied:
            // 没给授权之前，再连多少次都连不上，所以主要的按钮是打开设置。
            let settings = window.openLocalNetworkSettings.map { [reconnect(nil), RemoteStatus.Button(title: "去打开", role: .recommended, press: $0)] }
            return RemoteStatus(symbol: "network.slash", title: "这台 Mac 没给「本地网络」授权", detail: "在「系统设置 → 隐私与安全性 → 本地网络」里打开 PeaceDesk，再来连。",
                                buttons: settings ?? [closeWindow, reconnect()])
        case .realtimeBlocked:
            return RemoteStatus(symbol: "network.badge.shield.half.filled", title: "连上了，但画面过不来", detail: "多半是这个网络拦住了，比如公司的防火墙。\n换个网络再连，或者先用「屏幕共享」。",
                                buttons: [openScreenSharing(), reconnect()])
        case .hostLocalNetworkDenied: return denied("「本地网络」", in: "本地网络", symbol: "network.slash", besides: [reconnect(nil)])
        case .notAuthenticated:
            return RemoteStatus(symbol: "touchid", title: "没有确认是你本人", detail: "连接前要按指纹，或者输这台 Mac 的登录密码。", buttons: [closeWindow, reconnect()])
        }
    }

    /// 每种原因要人做的事都不一样，各说各的。
    private var unreachable: RemoteStatus {
        if model.isBackOnline {
            return RemoteStatus(symbol: "checkmark.circle", title: "又找到「\(model.hostName.asLabel)」了", detail: "点「重新连接」接着用，可能要按一次指纹。", buttons: [closeWindow, reconnect()])
        }
        let unlessAtHome = "不在家的话，先打开 Tailscale 一类的应用。", alsoUnlessAtHome = model.mayNeedPrivateNetwork ? "\n" + unlessAtHome : ""
        return switch model.unreachableReason {
        case .offline:
            RemoteStatus(symbol: "wifi.slash", title: "这台 Mac 没有连上网络", detail: "连上 Wi-Fi 或者网线再试。", buttons: [closeWindow, reconnect()])
        case .noPrivateNetwork:
            RemoteStatus(symbol: "network.slash", title: "这台 Mac 没有连着私有网络", detail: "打开 Tailscale 一类的应用再试。", guide: privateNetworkGuide, buttons: [closeWindow, reconnect()])
        case .privateAddressUnknown:
            RemoteStatus(symbol: "questionmark.circle", title: "找不到「\(model.hostName.asLabel)」", detail: "还不知道它在私有网络里的地址。\n在家连上一次就会记住，也可以在「我的 Mac」的「⋯ → 地址…」里填。", guide: privateNetworkGuide, buttons: [closeWindow, reconnect()])
        case .hostNotRunning where canCallHost:
            RemoteStatus(symbol: "power.circle", title: "那台 Mac 开着，但没接受连接", detail: (callProgress ?? "PeaceDeskHost 可能退出了、正在更新，或者有人点过「停止接受连接」。") + alsoUnlessAtHome, detours: [reconnect(nil)] + detours,
                         buttons: [closeWindow, callHost(.recommended)])
        case .hostNotRunning:
            RemoteStatus(symbol: "power.circle", title: "那台 Mac 开着，但没接受连接", detail: (callProgress ?? "PeaceDeskHost 可能退出了，或者有人点过「停止接受连接」。\n用「屏幕共享」进去看看。") + alsoUnlessAtHome,
                         detours: [reconnect(nil), copyUnlockCommand], buttons: [closeWindow, openScreenSharing(.recommended)])
        case .portBlocked:
            RemoteStatus(symbol: "firewall", title: "那台 Mac 开着，但它不让 PeaceDesk 连", detail: "多半是防火墙。在它的「系统设置 → 网络 → 防火墙」里允许 PeaceDeskHost。" + alsoUnlessAtHome, detours: detours, buttons: [closeWindow, reconnect()])
        case .silent, nil:
            RemoteStatus(symbol: "questionmark.circle", title: "找不到「\(model.hostName.asLabel)」", detail: "多半关机了、睡着了，或者那边断网了。\n" + (model.mayNeedPrivateNetwork ? unlessAtHome : "找到它会自己连上。"), detours: detours,
                         buttons: [closeWindow, reconnect()])
        }
    }

    /// 绕过 PeaceDesk 进去的办法。这台 Mac 自己到不了那边的时候，也都走不通。
    private var detours: [RemoteStatus.Button] { [.offline, .noPrivateNetwork, .privateAddressUnknown].contains(model.unreachableReason) ? [] : [openScreenSharing(), copyUnlockCommand] }

    /// 从没装过私有网络的人，看到前面那几句还是不知道从哪里开始。
    private var privateNetworkGuide: RemoteStatus.Button? { window.openWebPage.map { open in RemoteStatus.Button(title: "怎么设置…") { open(.awayFromHome) } } }

    private var copyUnlockCommand: RemoteStatus.Button {
        RemoteStatus.Button(title: "拷贝解锁命令") {
            // 先说再做：会话要是有别的话说，用它的。
            model.notice = "解锁命令已拷贝。那台 Mac 重启后磁盘还锁着时，到「终端」里粘贴运行。"
            model.perform(.copyUnlockCommand)
        }
    }

    /// 叫它要走终端，那台 Mac 没开着「远程登录」就叫不到。叫起来过还是连不上，再叫多少次都一样。
    private var canCallHost: Bool { model.unreachableReason == .hostNotRunning && model.terminal?.isRemoteLoginOn == true && model.hostCall != .started }
    private func callHost(_ role: RemoteStatus.Button.Role? = nil) -> RemoteStatus.Button {
        model.hostCall == .calling ? RemoteStatus.Button(title: "正在叫…", role: role, isEnabled: false) {} : button("把它叫起来", role, .startHostApp)
    }

    /// 叫到哪一步了，留到下一次操作。每个地址最多试一分钟，不一直写着的话，人会以为没点上。
    private var callProgress: String? {
        if model.hostCall == .calling { return "正在把 PeaceDeskHost 叫起来。" }
        // 后来又查出了别的原因，先说那个。
        guard model.unreachableReason == .hostNotRunning else { return nil }
        return switch model.hostCall {
        case .failed(let reason): reason.asLabel
        case .started: "已经叫起来了，还是连不上：多半有人点过「停止接受连接」。\n用「屏幕共享」进去，在它的菜单栏里点「恢复接受连接」。"
        case .calling, nil: nil
        }
    }

    // MARK: 连着，但那边给不出画面

    private func blocked(by problem: HostProblem) -> RemoteStatus {
        let refresh = button("刷新画面", .recommended, .rebuildPicture)
        switch problem {
        case .localNetworkDenied: return denied("「本地网络」", in: "本地网络", symbol: "network.slash")
        // 旧版不会自己建一块来用，要人点一下。
        case .noDisplay where model.hostVersion == nil && model.features.contains(.virtualDisplay) && model.request.virtualDisplay == nil:
            return RemoteStatus(symbol: "display", title: "那台 Mac 没有接显示器", detail: "可以给它建一块，和这台 Mac 的屏幕一样大。",
                                buttons: [RemoteStatus.Button(title: "建一块", role: .recommended) { model.request.virtualDisplay = window.localScreenShape() }])
        case .noDisplay:
            return RemoteStatus(symbol: "display", title: "那台 Mac 没有接显示器", detail: "它想自己建一块来用，没建成。\n打开它的显示器，或者接上一台。", buttons: [refresh])
        case .captureFailed:
            return outOfSight ?? RemoteStatus(symbol: "video.slash.circle", title: "那台 Mac 拿不到屏幕画面", detail: "可能有人在那边点了「停止共享」，刷新画面就好。\n也可能它弹着授权窗口，在等人点「允许」。", buttons: [openScreenSharing(), refresh])
        case .encoderFailed:
            // 刷新画面换不掉卡住的那一个，要换一次连接。
            return RemoteStatus(symbol: "exclamationmark.triangle", title: "那台 Mac 送不出画面", detail: "重新连接一次，不会锁屏。\n还不行，就在「显示」里打开「省流量」再连。",
                                buttons: [openScreenSharing(), reconnect()])
        default: return denied("录屏", in: "录屏与系统录音", symbol: "eye.slash.circle")
        }
    }

    // MARK: 常用的几句

    /// 那台 Mac 少给了一项授权，要到它的系统设置里打开。
    private func denied(_ name: String, in pane: String, symbol: String, besides others: [RemoteStatus.Button] = []) -> RemoteStatus {
        RemoteStatus(symbol: symbol, title: "那台 Mac 没给\(name)授权", detail: "在它的「系统设置 → 隐私与安全性 → \(pane)」里打开 PeaceDeskHost。旁边没人就用「屏幕共享」。",
                     buttons: others + [openScreenSharing(.recommended)])
    }

    private var cancel: RemoteStatus.Button { RemoteStatus.Button(title: "取消", role: .cancel) { window.close() } }
    private var closeWindow: RemoteStatus.Button { RemoteStatus.Button(title: "关闭窗口", role: .cancel) { window.close() } }
    private func reconnect(_ role: RemoteStatus.Button.Role? = .recommended) -> RemoteStatus.Button { button("重新连接", role, .reconnect) }
    private func openScreenSharing(_ role: RemoteStatus.Button.Role? = nil) -> RemoteStatus.Button { button("打开屏幕共享", role, .openScreenSharing) }

    private func button(_ title: String, _ role: RemoteStatus.Button.Role?, _ action: SessionAction) -> RemoteStatus.Button {
        RemoteStatus.Button(title: title, role: role) { model.perform(action) }
    }
}
