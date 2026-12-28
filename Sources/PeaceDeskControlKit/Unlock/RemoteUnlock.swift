import AppKit
import PeaceDeskCore
import LocalAuthentication
import SwiftUI

/// 替人解锁那台 Mac：取出存着的密码发过去，看它怎么说。每个远程窗口一个。
///
/// 密码只在两种时候发出去：人点了按钮；或者人刚点了连接，为连接按的那次指纹还算数。自己重连上来的，绝不弹指纹，也绝不解锁。
@MainActor final class RemoteUnlock {
    struct Patience {
        /// 那台 Mac 等密码框、打字、等解开，最慢十五秒多。
        var untilNoAnswer = Duration.seconds(20)
        /// 连上以后这么久之内看到它锁着，才算是连接的一部分。
        var untilArrived = Duration.seconds(3)
        /// 说好了一连上就遮屏的，最多等它遮这么久。屏幕熄着的话，点亮、出第一帧都要等。
        var untilCovered = Duration.seconds(15)
        /// 锁着不到这么久就开了的，来不及是人输的密码。
        var untilTyped = Duration.seconds(1)
        /// 说解开了，屏幕的消息最晚这么久也该到了。
        var untilShown = Duration.seconds(3)
    }

    private let session: RemoteSessionModel
    private let passwords: SavedPasswords
    private let patience: Patience
    private let send: (ControllerMessage) -> Void
    private weak var window: NSWindow?
    private var sheet: NSViewController?
    private var record: SavedPasswords.Record
    private var follower: ModelFollower?
    /// 正在做的那一件：解锁，或者记密码。
    private var task: Task<Void, Never>?
    /// 上次看到的样子。断着的时候是 nil。
    private var screen: ScreenState?
    private var connectedAt: ContinuousClock.Instant?
    private var lockedAt: ContinuousClock.Instant?
    /// 人点了连接。只管到这一次连上，断了、锁了、用过了都不再算数。
    private var connectingSince: ContinuousClock.Instant?
    /// 那台 Mac 一次锁屏只替人打一遍，再发别的过去，回的还是上一遍的结果。断了重连也一样，看到它解开了才重新算。
    private var isSpent = false

    private var model: UnlockModel { session.unlock }
    private var canUnlock: Bool { screen == .locked && session.hostCanTypePassword }

    /// 人刚点了连接，窗口刚建好时建。
    /// - Parameters:
    ///   - window: 小窗开在它上面。测试时没有。
    ///   - send: 发给那台 Mac。
    init(session: RemoteSessionModel, passwords: SavedPasswords, window: NSWindow?, patience: Patience = Patience(), send: @escaping (ControllerMessage) -> Void) {
        (self.session, self.passwords, self.window, self.patience, self.send) = (session, passwords, window, patience, send)
        record = passwords.record(of: session.id)
        connectingSince = .now
        session.unlock.perform = { [weak self] in self?.perform($0) }
        follower = ModelFollower { [weak self] in self?.follow() }
    }

    /// 关窗口之前调：收起小窗和指纹框，还没做完的都不算数。
    func close() {
        follower = nil
        stop()
        closeSheet()
    }

    // MARK: 人做了什么

    /// 会话的动作里，有几个会改变该不该替他解锁。
    func personDid(_ action: SessionAction) {
        switch action {
        // 连着的时候点，只是换一次新的会话，不是来连它的。
        case .reconnect where session.phase != .connected: connectingSince = .now
        // 他自己锁上的，别马上又解开。
        case .lockScreen, .power: connectingSince = nil
        default: break
        }
    }

    private func perform(_ action: UnlockAction) {
        switch action {
        case .unlock: unlock()
        case .startRemembering: openSheet()
        case .remember(let password): remember(password)
        case .stopRemembering:
            stop()
            closeSheet()
        case .forget: forget()
        case .declineQuestion:
            // 不用更新，就是存着的还对，接着用它。
            if model.question == .update { change { $0.wasRejected = false } }
            noteThatRememberingWasAsked()
            model.question = nil
        case .questionWasRead: noteThatRememberingWasAsked()
        }
    }

    // MARK: 跟着会话走

    private func follow() {
        let before = screen
        screen = session.phase == .connected ? session.screen : nil
        refresh()
        if case .ended(let end) = session.phase { ended(end) }
        if screen != before { screenChanged(from: before) }
        unlockOnArrival()
    }

    /// 账号要等那台 Mac 说。密码是哪个账号的就给哪个账号用。
    private func refresh() {
        let userName = RemoteShell.usableUserName(session.terminal?.userName), hasPassword = record.password != nil && userName != nil && record.userName == userName
        if model.userName != userName { model.userName = userName }
        if model.hasPassword != hasPassword { model.hasPassword = hasPassword }
        if model.wasRejected != (hasPassword && record.wasRejected) { model.wasRejected.toggle() }
    }

    private func ended(_ end: ConnectionEnd) {
        connectingSince = nil
        if model.entry != nil { closeSheet() }
        // 那台 Mac 取消了配对，这份密码再也用不上了。
        if end == .byHost(.unpaired) {
            try? passwords.forget(session.id)
            (record, model.question) = (.init(), nil)
            refresh()
        }
    }

    private func screenChanged(from before: ScreenState?) {
        if screen == .unlocked { isSpent = false }
        // 已经发出去的收不回来，等它说完。指纹框还开着的，那台 Mac 不锁着了就不用按了。
        if screen == nil || model.stage != .unlocking && model.entry != .checking { stop() }
        if screen == nil {
            (connectedAt, connectingSince) = (nil, nil)
        } else if before == nil {
            connectedAt = .now
        }
        if before == .locked, screen == .unlocked, task == nil, session.isControlling, let lockedAt, .now - lockedAt >= patience.untilTyped { personUnlocked() }
        lockedAt = screen == .locked ? .now : nil
    }

    /// 只看锁屏开了、键盘又正在那边，绝不看他按了哪些键。
    private func personUnlocked() {
        guard session.abilities.contains(.unlock), model.userName != nil else { return }
        if model.wasRejected { return model.question = .update }
        guard record.password == nil, !record.wasAsked else { return }
        change { $0.unlocksByHand += 1 }
        if record.unlocksByHand >= 3 { model.question = .remember }
    }

    /// 要不要记住只问一次，答不答都不再问。可要他真的看到了才算：排在别的提示后面、窗口就关了的，下次还得问。
    private func noteThatRememberingWasAsked() {
        if model.question == .remember, !record.wasAsked { change { $0.wasAsked = true } }
    }

    // MARK: 用存着的密码解锁

    /// 刚按指纹连上，那台 Mac 正锁着：同一次指纹把锁也解了。用不上就只把按钮留给他，绝不再弹一次框。
    private func unlockOnArrival() {
        guard let connectingSince, let connectedAt else { return }
        // 一连上就要遮屏的，遮好了再解锁，不然桌面会闪出来一下。遮上要一会儿，只要刚连上时就锁着，等的工夫不算。没遮成就不替他解，按钮还在。
        let coversFirst = session.screenCover.isAutomatic == true, wasLocked = lockedAt.map { $0 - connectedAt < patience.untilArrived } ?? false
        let limit = coversFirst && wasLocked ? patience.untilCovered : patience.untilArrived
        guard .now - connectedAt < limit else { return self.connectingSince = nil }
        guard !coversFirst || session.screenCover.isOn, canUnlock, model.hasPassword, let earlier = passwords.confirmation(since: connectingSince) else { return }
        self.connectingSince = nil
        unlock(with: earlier)
    }

    private func unlock(with earlier: OwnerConfirmation? = nil) {
        guard task == nil, canUnlock, model.hasPassword, !model.wasRejected, let sealed = record.password, let userName = record.userName else { return }
        // 打到一半停过的，那边不会再打，别让他白按一次指纹。
        guard !isSpent else { return model.stage = .failed(.interrupted) }
        // 不用等人的，直接说正在解锁，免得按钮闪一下。
        if earlier != nil { model.stage = .unlocking }
        start { [self] in
            let password: HostPassword
            do {
                password = try await passwords.open(sealed, of: userName, on: session.id, reason: String(localized: "解锁「\(session.hostName.asLabel)」"), earlier: earlier)
            } catch {
                // 连接时的那次指纹用不上，就把按钮留给他。
                if !Task.isCancelled { model.stage = earlier != nil || Self.isDeclined(error) ? .idle : .failed(.unreadable) }
                return
            }
            guard !Task.isCancelled else { return }
            // 按指纹的工夫，那台 Mac 可能已经不锁着了。
            guard canUnlock else { return model.stage = .idle }
            model.stage = .unlocking
            let result = await tryUnlocking(with: password)
            guard !Task.isCancelled else { return }
            switch result {
            case .unlocked:
                if !record.isProven { change { $0.isProven = true } }
                await waitUntil(within: patience.untilShown) { screen != .locked }
                if !Task.isCancelled { model.stage = .idle }
            case .notLocked: model.stage = .idle
            case .notReady: model.stage = .failed(.notReady)
            case .interrupted: model.stage = .failed(.interrupted)
            case .rejected:
                model.stage = .failed(record.isProven ? .rejected : .neverWorked)
                // 只停用，不扔掉：人先在密码框里打过几个字的话，对的密码也会变成不对。
                change { $0.wasRejected = true }
            case nil: model.stage = .failed(.noAnswer)
            }
        }
    }

    /// 指纹框弹出来了，人没有按。他自己知道，不用告诉他。
    private static func isDeclined(_ error: Error) -> Bool {
        guard let error = error as? LAError else { return false }
        return [.userCancel, .userFallback, .systemCancel, .appCancel, .authenticationFailed].contains(error.code)
    }

    /// 发过去，等那台 Mac 说结果。一直没说就是 nil。
    private func tryUnlocking(with password: HostPassword) async -> UnlockResult? {
        session.unlockResult = nil
        send(password.message)
        await waitUntil(within: patience.untilNoAnswer) { session.unlockResult != nil }
        // 有人在那台 Mac 前面解开了，也会是打到一半停下。那样这次锁屏已经过去了。
        if session.screen == .locked, [.rejected, .interrupted].contains(session.unlockResult) { isSpent = true }
        return session.unlockResult
    }

    private func waitUntil(within limit: Duration, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + limit
        while !Task.isCancelled, !condition(), .now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// 一次只做一件，由调用的一方先看有没有。被停下的那件不再碰任何东西。
    private func start(_ work: @escaping @MainActor () async -> Void) {
        task = Task {
            guard !Task.isCancelled else { return }
            await work()
            if !Task.isCancelled { task = nil }
        }
    }

    private func stop() {
        task?.cancel()
        task = nil
        model.stage = .idle
        if model.entry != nil { model.entry = newEntry }
    }

    // MARK: 记住和忘掉

    private var newEntry: UnlockModel.Entry { isSpent ? .stopped(String(localized: "这次锁屏已经替你输过一遍了。先在画面里自己输一次，解开以后再来记。")) : .typing() }

    private func openSheet() {
        guard model.entry == nil, model.userName != nil else { return }
        noteThatRememberingWasAsked()
        model.question = nil
        model.entry = newEntry
        guard let stage = window?.contentViewController else { return }
        let sheet = NSHostingController(rootView: RememberPasswordSheet(session: session))
        stage.presentAsSheet(sheet)
        self.sheet = sheet
    }

    private func closeSheet() {
        model.entry = nil
        if let sheet { window?.contentViewController?.dismiss(sheet) }
        sheet = nil
    }

    /// 锁着就当场用它解锁一次，对了才存。没锁着就先存下，等哪次解锁成功了才算数。
    private func remember(_ password: HostPassword) {
        guard task == nil, screen != nil, case .typing = model.entry, let userName = model.userName else { return }
        let checksFirst = canUnlock
        model.entry = .checking
        start { [self] in
            var isProven = false
            if checksFirst {
                let result = await tryUnlocking(with: password)
                guard !Task.isCancelled else { return }
                switch result {
                case .unlocked: isProven = true
                case .notLocked: break
                case .notReady: return model.entry = .typing(problem: String(localized: "密码框没出来，一个字都没打。再点一次「记住」。"))
                case .interrupted: return model.entry = .stopped(String(localized: "打到一半停下了，没有存。在画面里把密码框清空，自己输一次，解开以后再来记。"))
                case .rejected: return model.entry = .stopped(String(localized: "没解开，密码可能打错了，没有存。先在画面里自己输一次，解开以后再来记。"))
                case nil: return model.entry = .typing(problem: String(localized: "那台 Mac 没说对不对，没有存。再点一次「记住」。"))
                }
            }
            do {
                let sealed = try await passwords.seal(password, of: userName, on: session.id)
                // 等的时候可能取消了配对，那时文件已经删了，不能又写回来。
                guard !Task.isCancelled else { return }
                let new = SavedPasswords.Record(userName: userName, password: sealed, isProven: isProven, wasAsked: true)
                try passwords.save(new, of: session.id)
                record = new
                refresh()
                closeSheet()
            } catch {
                if !Task.isCancelled { model.entry = .typing(problem: String(localized: "没能存下来：\(error.localizedDescription)")) }
            }
        }
    }

    private func forget() {
        stop()
        do { try passwords.save(.init(wasAsked: true), of: session.id) } catch { return session.notice = String(localized: "没能删掉存着的密码：\(error.localizedDescription)") }
        record = passwords.record(of: session.id)
        refresh()
    }

    /// 记不下来也不要紧，最坏是以后多问一次。
    private func change(_ body: (inout SavedPasswords.Record) -> Void) {
        body(&record)
        try? passwords.save(record, of: session.id)
        refresh()
    }
}
