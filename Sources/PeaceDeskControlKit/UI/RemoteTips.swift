import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Observation

/// 看得到画面时，顶上说的一条。
struct RemoteTip: Identifiable {
    enum Kind: Hashable {
        case screenOff, loginWindow, cannotControl, pictureRecovering, sendingFiles, fetchingFiles, lockFailed, ownerNeeded, displayNotBuilt, soundFailed, shortcutsStayLocal, shortcutSteps, secureInput, locked, howToTakeKeyboardBack, clipboardQuestion
        case power(PowerProgress), notice(String), unlock(UnlockTip.Kind)
        /// 每复制一次都是新的一回：人关掉的是上一份的，这一份还没说过。
        case filesNotFetched(UUID)
        /// 人每点一次「遮住」也是。自己重试的不算：人关掉过的，不能一重连又冒出来。
        case screenNotCovered(Int)
    }

    enum Stay {
        /// 不用人动手，读完自己走。
        case whileReading
        /// 要人动手，留到解决，或者人关掉。
        case untilClosed
        /// 关不掉：关了会把旧画面当成现在的，或者一个问题没人答。
        case untilSolved
    }

    var id: Kind
    var symbol: String
    var title: String
    var detail: String?
    var stay = Stay.untilClosed
    /// 前面那条一直留着的话，不等它走：等它够人读完一遍，就插进来说一遍。
    var cutsIn = false
    var buttons: [RemoteStatus.Button] = []
    /// 看得见的样子。
    var looks: [String] { [title, detail ?? ""] + buttons.map(\.title) }
}

/// 看得到画面时说什么：一次一条，要紧的先说，说过的不再说。
@MainActor @Observable final class RemoteTips {
    /// 说话的规矩。测试时整个换掉：等得短一些，也不往这台 Mac 上写东西。
    struct Rules {
        /// 不用人动手的留多久。长的按一秒读 7 个字算，英文是 15 个字母。
        var reading: (String) -> Duration = { .seconds(max(6, $0.count / (Locale.interface.language.languageCode == .chinese ? 7 : 15))) }
        /// 问题消失这么久才算解决了。刚重新连上时，那台 Mac 要过一会儿才把它再报一遍。
        var untilSolved = Duration.seconds(3)
        var untilNetworkChanged = Duration.seconds(3)
        /// 画面断了这么久还没恢复才说。换一次屏幕大小总要断一下，一闪而过的提示只会让人以为出了事。
        var untilRecoveryIsSlow = Duration.seconds(2)
        /// 重开声音以后，这么久还没好就是没用。
        var untilSoundIsBroken = Duration.seconds(10)
        /// 重开以后这么久没再坏，才算上次好了。那台 Mac 要连着失败六次、十几秒才报一次，短了永远等不到第二次。
        var untilSoundIsTrusted = Duration.seconds(60)
        /// 问一句，这么久没人理就先收起来。
        var untilQuestionIsLeft = Duration.seconds(20)
        /// 上面这些怎么等。测试时换成自己拨的钟。
        var wait: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
        /// 第一张画面平时一两秒就到。等了这么久还没来，多半不是慢，是那边给不出来。
        var untilFirstPictureIsOverdue = Duration.seconds(10)
        /// 桌面换大小，这么久还没换好才说。快的一下就过去了，标题栏里不闪这一下。
        var untilResizeIsSaid = Duration.milliseconds(500)
        /// 说了这么久还没等到就不说了：旧版的被控端给的大小可能差一点，永远对不上。
        var untilResizeIsGivenUp = Duration.seconds(10)
        var fades = true
        /// 关掉窗口、退出应用也还记着的次数。
        var times: (String) -> Int = { UserDefaults.standard.integer(forKey: $0) }
        var setTimes: (String, Int) -> Void = { UserDefaults.standard.set($1, forKey: $0) }
        /// 这台 Mac 的。授权在每个版本里叫什么、怎么给，都不一样。
        var systemVersion = ProcessInfo.processInfo.operatingSystemVersion
    }
    static var rules = Rules()

    static let keyboardKey = "timesSaidHowToTakeKeyboardBack", shortcutsKey = "timesClosedShortcutsHint"
    static func clipboardKey(_ id: DeviceID) -> String { "timesClipboardQuestionLeft-\(id)" }

    private(set) var current: RemoteTip?

    @ObservationIgnored private var model: RemoteSessionModel?
    @ObservationIgnored private var follower: ModelFollower?
    /// 说完了的和人关掉的。同一件事解决之前不再说。
    @ObservationIgnored private var said: Set<RemoteTip.Kind> = []
    /// 还留着，但是已经够人读完一遍了。
    @ObservationIgnored private var read: Set<RemoteTip.Kind> = []
    /// 人点了「让它发到那边…」，正照着步骤去给授权。nil 就是没在弄。
    @ObservationIgnored private var allowingShortcuts: InputHint?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var forgetting: [RemoteTip.Kind: Task<Void, Never>] = [:]
    /// 一闪而过的通知，排着队一条条说。
    @ObservationIgnored private var notices: [String] = []
    @ObservationIgnored private var lastNotice: String?
    @ObservationIgnored private var soundRestartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var restartingSound: Task<Void, Never>?
    @ObservationIgnored private var isSoundBroken = false
    @ObservationIgnored private var waitingForPicture: Task<Void, Never>?
    @ObservationIgnored private var isRecoverySlow = false

    func follow(_ model: RemoteSessionModel) {
        self.model = model
        if Self.rules.times(Self.shortcutsKey) > 0 { said.insert(.shortcutsStayLocal) }
        follower = ModelFollower { [weak self] in self?.update() }
    }

    /// 人关掉的，或者问了没人理、自己收起的。
    func close(_ tip: RemoteTip) {
        said.insert(tip.id)
        switch tip.id {
        case .shortcutSteps: allowingShortcuts = nil
        // 不算回答，下次连上再问。问过三次还是不理，就不再打扰。
        case .clipboardQuestion: if let model { count(Self.clipboardKey(model.id)) }
        default: break
        }
        update()
    }

    private func count(_ key: String) { Self.rules.setTimes(key, Self.rules.times(key) + 1) }

    private func update() {
        guard let model else { return }
        // 人已经自己在菜单里打开了，就是答过了。
        if model.asksAboutClipboard, model.sendsClipboard || model.receivesClipboard { model.asksAboutClipboard = false }
        // 断开了，那一次就过去了，下次连上从头问。
        if !model.asksAboutClipboard { forget(.clipboardQuestion) }
        // 键盘回到那边了，才看得出授权给好了没有。
        if model.isControlling, allowingShortcuts != nil { allowingShortcuts = lacksCapture(model) ? model.inputHint : nil }
        watchSound(of: model)
        watchRecovery(of: model)
        queueNotice(of: model)
        let tips = everything(about: model)
        forgetWhatIsSolved(tips, model)
        choose(from: tips)
    }

    private func choose(from tips: [RemoteTip]) {
        let open = tips.filter { !said.contains($0.id) }
        // 一直留着的那条已经读过了，就让一闪而过的插进来说完，再回到它。
        let next = open.first.map { top in read.contains(top.id) ? open.first { $0.stay == .whileReading || $0.cutsIn && !read.contains($0.id) } ?? top : top }
        let isAnother = next?.id != current?.id
        if isAnother || next?.looks != current?.looks { current = next }
        guard isAnother else { return }
        reading?.cancel()
        reading = next.map { tip in
            Task { [weak self, time = Self.rules.reading(tip.title + (tip.detail ?? ""))] in
                await Self.rules.wait(time)
                if !Task.isCancelled { self?.finishReading() }
                guard tip.id == .clipboardQuestion else { return }
                await Self.rules.wait(Self.rules.untilQuestionIsLeft - time)
                if !Task.isCancelled { self?.close(tip) }
            }
        }
    }

    /// 够人读完一遍了。摆着的时候样子可能变过，按现在的算。
    private func finishReading() {
        guard let tip = current else { return }
        switch tip.id {
        case .notice(let text): notices.removeAll { $0 == text }
        case _ where tip.stay != .whileReading:
            read.insert(tip.id)
            if tip.id == .unlock(.question(.remember)) { model?.unlock.perform(.questionWasRead) }
        default:
            said.insert(tip.id)
            if tip.id == .howToTakeKeyboardBack { count(Self.keyboardKey) }
            if tip.id == .shortcutsStayLocal { Self.rules.setTimes(Self.shortcutsKey, 1) }
        }
        update()
    }

    /// 解决了的，下次再出现要重新说。
    private func forgetWhatIsSolved(_ tips: [RemoteTip], _ model: RemoteSessionModel) {
        var present = Set(tips.map(\.id))
        // 没说不等于好了：没再碰上而已，授权还是没给。
        if lacksCapture(model) { present.insert(.shortcutsStayLocal) }
        for id in said.union(read) {
            // 键盘不在那边时，看不出系统快捷键送不送得过去。
            let canTell = model.showsPicture && !model.isMini && (model.isControlling || ![.shortcutsStayLocal, .secureInput].contains(id))
            guard canTell, !present.contains(id) else {
                forgetting.removeValue(forKey: id)?.cancel()
                continue
            }
            // 电源的每点一次都是新的一回，马上就可能又没做成，不能等。
            let patience = if case .power = id { Duration.zero } else { Self.rules.untilSolved }
            guard patience > .zero else {
                forget(id)
                continue
            }
            guard forgetting[id] == nil else { continue }
            forgetting[id] = Task { [weak self] in
                await Self.rules.wait(patience)
                if !Task.isCancelled { self?.forget(id) }
            }
        }
    }

    private func forget(_ id: RemoteTip.Kind) {
        forgetting.removeValue(forKey: id)?.cancel()
        said.remove(id)
        read.remove(id)
        if id == .shortcutsStayLocal { Self.rules.setTimes(Self.shortcutsKey, 0) }
    }

    // MARK: 一闪而过的通知

    /// 按 ⌃⌥⌘S 之后说的。这个设置会存下来，下次连上还是关着，所以要说怎么开回来。
    static func soundSwitched(isOn: Bool) -> String { isOn ? String(localized: "那台 Mac 的声音开了") : String(localized: "那台 Mac 的声音关了，再按 ⌃⌥⌘S 打开") }

    private func queueNotice(of model: RemoteSessionModel) {
        if model.phase != .connected { notices = [] }
        // 关了又打开，上一句就不是真的了。
        notices.removeAll { $0 == Self.soundSwitched(isOn: !model.request.playsSound) }
        // 没有画面时由卡片说。说到一半画面来了，在这里接着说。
        guard let notice = model.notice, model.showsPicture else {
            if model.notice == nil { lastNotice = nil }
            return
        }
        guard notice != lastNotice else { return }
        lastNotice = notice
        if !notices.contains(notice) { notices = notices.suffix(2) + [notice] }
    }

    // MARK: 画面

    private func watchRecovery(of model: RemoteSessionModel) {
        guard model.problems.contains(.pictureRecovering) else {
            waitingForPicture?.cancel()
            (waitingForPicture, isRecoverySlow) = (nil, false)
            return
        }
        guard Self.rules.untilRecoveryIsSlow > .zero else { return isRecoverySlow = true }
        guard !isRecoverySlow, waitingForPicture == nil else { return }
        waitingForPicture = Task { [weak self, time = Self.rules.untilRecoveryIsSlow] in
            await Self.rules.wait(time)
            guard !Task.isCancelled, let self else { return }
            (waitingForPicture, isRecoverySlow) = (nil, true)
            update()
        }
    }

    // MARK: 声音

    /// 坏了先自己重开一次，多半就好了。还不行才说。
    private func watchSound(of model: RemoteSessionModel) {
        // 断开以后，那台 Mac 报过的都是旧的。人自己关了声音，坏没坏都不用管。
        guard model.phase == .connected, model.problems.contains(.soundFailed), model.request.playsSound else {
            restartingSound?.cancel()
            (restartingSound, isSoundBroken) = (nil, false)
            return
        }
        guard !isSoundBroken, restartingSound == nil else { return }
        if let soundRestartedAt, soundRestartedAt.duration(to: .now) < Self.rules.untilSoundIsTrusted {
            isSoundBroken = true
            return
        }
        restartingSound = Task { [weak self, time = Self.rules.untilSoundIsBroken] in
            self?.restartSound()
            await Self.rules.wait(time)
            guard !Task.isCancelled, let self else { return }
            (restartingSound, isSoundBroken) = (nil, true)
            update()
        }
    }

    /// 关一次再开一次，那台 Mac 才会重新采集。
    private func restartSound() {
        soundRestartedAt = .now
        model?.request.playsSound = false
        model?.request.playsSound = true
    }

    // MARK: 系统快捷键

    /// ⌘Tab 这类留在这台 Mac 上，是因为没给授权。安全输入占着的过一会儿就好，不算。
    private func lacksCapture(_ model: RemoteSessionModel) -> Bool { [.shortcutsStayLocal, .onlyChosenAppsAllowed].contains(model.inputHint) }

    /// 去了系统设置，键盘就不在那边了，那时还要照着步骤做。所以步骤另算一条，留到给好了或者人关掉。
    private func startAllowingShortcuts(for model: RemoteSessionModel) {
        allowingShortcuts = model.inputHint
        said.insert(.shortcutsStayLocal)
        Self.rules.setTimes(Self.shortcutsKey, 1)
        model.perform(.openAccessibilitySettings)
        update()
    }

    // MARK: 说什么

    /// 现在成立的全部，要紧的在前。
    private func everything(about model: RemoteSessionModel) -> [RemoteTip] {
        guard model.showsPicture else { return [] }
        func has(_ problem: HostProblem) -> Bool { model.problems.contains(problem) }
        func button(_ title: String, _ action: SessionAction) -> RemoteStatus.Button {
            RemoteStatus.Button(title: title) { [weak self] in
                // 点了就是读过了。没做成的话，马上轮得到说，不然人会以为没点上。
                if let self, let current { read.insert(current.id) }
                model.perform(action)
            }
        }
        let notices = notices.map { RemoteTip(id: .notice($0), symbol: "info.circle", title: $0.asLabel, stay: .whileReading) }
        let recovering = isRecoverySlow
            ? [RemoteTip(id: .pictureRecovering, symbol: "clock.arrow.circlepath", title: String(localized: "画面正在恢复，现在看到的不是最新的"), stay: .untilSolved, buttons: model.isMini ? [] : [button(String(localized: "刷新画面"), .rebuildPicture)])] : []
        // 画面停在关之前，晃鼠标也没反应。不说的话，人会以为没关成，点一下试试，又把它点亮了。
        let screenOff = model.isScreenOff ? [RemoteTip(id: .screenOff, symbol: "display", title: model.isMini ? String(localized: "那台 Mac 的屏幕关了") : String(localized: "屏幕关了，点一下或按任意键点亮"), stay: .untilSolved)] : []
        // 小窗只看不动，不用操作的才说。
        if model.isMini { return screenOff + recovering + notices }

        var tips = screenOff
        if model.screen == .loginWindow {
            tips.append(RemoteTip(id: .loginWindow, symbol: "person.crop.circle", title: String(localized: "停在登录窗口，这里输不进密码"), detail: String(localized: "用系统的「屏幕共享」登录，登录后这里会自己接回来。"), buttons: [button(String(localized: "打开屏幕共享"), .openScreenSharing)]))
        }
        if has(.accessibilityDenied) {
            let isLimited = model.controlsOnlyChosenApps
            tips.append(RemoteTip(id: .cannotControl, symbol: "hand.raised", title: isLimited ? String(localized: "只能控制那台 Mac 上的几个 App") : String(localized: "看得到，但控制不了"),
                                  detail: String(localized: "\(Wording.howToAllowControl(onHost: model.hostSystem, controlsOnlyChosenApps: isLimited))。"), buttons: [button(String(localized: "打开屏幕共享"), .openScreenSharing)]))
        }
        tips += recovering
        // 人刚按了 ⌘V，或者刚切回这台 Mac 要粘贴，正等着。
        if let files = model.copiedFiles { tips.append(Self.tip(about: files) { model.perform(.fetchCopiedFiles) }) }
        if has(.lockFailed), model.screen == .unlocked {
            tips.append(RemoteTip(id: .lockFailed, symbol: "lock.open", title: String(localized: "那台 Mac 没锁上屏"), buttons: [button(String(localized: "现在锁屏"), .lockScreen)]))
        }
        switch model.powerProgress {
        case .waitingForApps: tips.append(RemoteTip(id: .power(.waitingForApps), symbol: "power", title: String(localized: "有应用在问要不要保存，去画面里处理")))
        case .cancelled: tips.append(RemoteTip(id: .power(.cancelled), symbol: "power", title: String(localized: "取消了，那台 Mac 照常开着"), stay: .whileReading))
        case .failed: tips.append(RemoteTip(id: .power(.failed), symbol: "power", title: String(localized: "那台 Mac 没能照做，可以再试一次"), stay: .whileReading))
        // 画面里看得到应用一个个退出，断开以后有卡片。
        case .started, .committed, nil: break
        }
        if let hint = allowingShortcuts {
            tips.append(RemoteTip(id: .shortcutSteps, symbol: "keyboard", title: String(localized: "⌘Tab 这类按键会留在这台 Mac 上"),
                                  detail: Wording.howToAllowShortcuts(on: Self.rules.systemVersion, onlyChosenAppsAllowed: hint == .onlyChosenAppsAllowed),
                                  buttons: [button(String(localized: "去打开"), .openAccessibilitySettings)]))
        }
        // 锁着的话先说怎么进去，那一条里也提了没遮住。
        let notCovered = RemoteTip(aboutCoverOf: model)
        if model.screen != .locked, let notCovered { tips.append(notCovered) }
        // 画面还在传，换设置也还行。同步剪贴板、传文件要另开连接，得按过指纹才开得了。
        if model.waitsForOwner {
            tips.append(RemoteTip(id: .ownerNeeded, symbol: "touchid", title: String(localized: "要再按一次指纹，才能接着同步剪贴板、传文件"), buttons: [button(String(localized: "现在就按"), .reconnect)]))
        }
        // 人自己改回去了，就不用等那边来撤掉这一条。
        if has(.virtualDisplayFailed), model.request.virtualDisplay != nil {
            tips.append(RemoteTip(id: .displayNotBuilt, symbol: "display.trianglebadge.exclamationmark", title: model.request.followsWindow ? String(localized: "没能换成和窗口一样大") : String(localized: "没能换成和这块屏幕一样大"), buttons: [RemoteStatus.Button(title: String(localized: "看原来的")) { model.request.virtualDisplay = nil }]))
        }
        let unlock = UnlockTip(about: model)
        if let unlock { tips.append(RemoteTip(unlock)) }
        if model.screen == .locked, let notCovered { tips.append(notCovered) }
        if unlock == nil, model.screen == .locked, !model.isScreenOff, !has(.accessibilityDenied) {
            // 屏幕关着时，第一个键只用来点亮，所以不说这一句。
            var tip = RemoteTip(id: .locked, symbol: "lock", title: String(localized: "已锁屏，直接输密码"), stay: .whileReading)
            // 有得点就留着：读完就换成别的一句的话，他正要点，会点到别的按钮上。
            if model.hostCanTypePassword, model.unlock.userName != nil, !model.unlock.hasPassword {
                (tip.stay, tip.buttons) = (.untilClosed, [RemoteStatus.Button(title: String(localized: "记住密码…")) { model.unlock.perform(.startRemembering) }])
            }
            tips.append(tip)
        }
        if isSoundBroken {
            tips.append(RemoteTip(id: .soundFailed, symbol: "speaker.slash", title: String(localized: "声音出错了，现在听不到"), buttons: [RemoteStatus.Button(title: String(localized: "再试一次")) { [weak self] in self?.restartSound() }]))
        }
        if model.inputHint == .secureInputActive {
            tips.append(RemoteTip(id: .secureInput, symbol: "keyboard", title: String(localized: "这台 Mac 上有应用在保护键盘输入，⌘Tab 这类按键暂时送不过去"), stay: .whileReading))
        }
        // 系统快捷键留在这边的话，按 ⌘Tab 就出来了，用不着学。
        if model.isControlling, model.inputHint == nil, Self.rules.times(Self.keyboardKey) < 3 {
            tips.append(RemoteTip(id: .howToTakeKeyboardBack, symbol: "keyboard", title: String(localized: "按 ⌃⌥⌘⎋ 把键盘收回来"), stay: .whileReading))
        }
        if model.asksAboutClipboard, Self.rules.times(Self.clipboardKey(model.id)) < 3 {
            tips.append(RemoteTip(id: .clipboardQuestion, symbol: "doc.on.clipboard", title: String(localized: "两台 Mac 共用剪贴板吗？"),
                                  detail: model.abilities.contains(.copiesFiles) ? String(localized: "在一台上复制文字、图片或文件，就能在另一台粘贴。") : String(localized: "在一台上复制文字、图片，就能在另一台粘贴。"),
                                  buttons: [RemoteStatus.Button(title: String(localized: "不用")) { model.answerClipboardQuestion(shares: false) }, RemoteStatus.Button(title: String(localized: "共用")) { model.answerClipboardQuestion(shares: true) }]))
        }
        // 不一连上就劝：不给授权也能用。等他碰上了、切回来，才知道在说什么。
        if model.isControlling, model.leftHoldingCommand, lacksCapture(model) {
            tips.append(RemoteTip(id: .shortcutsStayLocal, symbol: "keyboard", title: String(localized: "⌘Tab 这类按键留在了这台 Mac 上"), stay: .whileReading,
                                  buttons: [RemoteStatus.Button(title: String(localized: "让它发到那边…")) { [weak self] in self?.startAllowingShortcuts(for: model) }]))
        }
        return tips + notices
    }

    /// 剪贴板带着文件过来过去，走到哪了。
    private static func tip(about files: CopiedFilesStatus, fetch: @escaping @MainActor () -> Void) -> RemoteTip {
        func percent(_ progress: Double) -> String { progress.formatted(.percent.precision(.fractionLength(0))) }
        return switch files {
        case .sending(let count, let progress, pastes: true):
            RemoteTip(id: .sendingFiles, symbol: "doc.on.clipboard", title: String(localized: "正在传 \(count) 个文件，好了自动粘贴"), detail: String(localized: "\(percent(progress)) · 按 Esc 取消"))
        case .sending(let count, let progress, pastes: false):
            RemoteTip(id: .sendingFiles, symbol: "doc.on.clipboard", title: String(localized: "正在把 \(count) 个文件传到那台 Mac"), detail: percent(progress))
        case .fetching(let count, let progress):
            RemoteTip(id: .fetchingFiles, symbol: "doc.on.clipboard", title: String(localized: "正在取那台 Mac 上复制的 \(count) 个文件，好了就能粘贴"), detail: percent(progress))
        case .notFetched(let copy):
            RemoteTip(id: .filesNotFetched(copy.id), symbol: "doc.on.clipboard",
                      title: copy.bytes.map { String(localized: "那台 Mac 上复制了 \(copy.count) 个文件（\(Wording.size($0))），没有自动取") } ?? String(localized: "那台 Mac 上复制了 \(copy.count) 个文件，没有自动取"),
                      buttons: [RemoteStatus.Button(title: String(localized: "取到这台 Mac"), press: fetch)])
        }
    }
}
