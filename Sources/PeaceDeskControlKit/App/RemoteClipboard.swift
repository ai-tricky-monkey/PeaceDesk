import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskShare

/// 一个远程窗口的剪贴板：打开了哪个方向，就和被控端保持一条通道。文件另走文件通道，用起来一样是 ⌘C、⌘V。
@MainActor final class RemoteClipboard {
    private let model: RemoteSessionModel
    private let pasteboard: NSPasteboard.Name
    private let folder: ClipboardFolder
    private let delivered: DeliveredCopies
    private let files: FileClient
    private let open: @Sendable (ChannelOpening.Purpose) async throws -> SecureChannel
    private let send: (InputEvent) -> Void
    private var directions = ClipboardDirections()
    private var sharing: Task<Void, Never>?
    private weak var sync: ClipboardSync?
    private var sendingSpeed = RecentSpeed(), fetchingSpeed = RecentSpeed()

    /// 正等着的文件停下时，人多半在用这台 Mac，说了也看不到。等他回来再说。
    private var owesExplanation = false

    private lazy var localCopy: LocalCopy = makeLocalCopy()
    /// 复制完马上去那台 Mac 上按 ⌘V，要等东西真的到了。
    private(set) lazy var paste: PasteHold = PasteHold(newestCopy: { [unowned self] in newestCopy }, hurry: { [unowned self] in
        sync?.checkSoon()
        sender.hurry()
    }, cancelFiles: { [unowned self] in sender.stop() }, send: send) { [model] in model.notice = $0.notice }
    private lazy var sender: CopiedFilesSender = makeSender()
    private lazy var fetcher: CopiedFilesFetcher = makeFetcher()

    /// 键鼠正送往那台 Mac。这台 Mac 上复制的，只在这时才发过去，包括之前复制的；那台 Mac 上复制的文件反过来，离开以后才取。
    var isInUse = false {
        didSet {
            localCopy.isWanted = isInUse
            if isInUse {
                sync?.checkSoon()
                sender.refresh()
                if owesExplanation { explainWhyFilesStopped() }
            } else {
                paste.giveUp(nil)
                // 断线时也会停下，那不是人离开了。
                if model.phase == .connected { fetcher.start() }
            }
        }
    }

    /// - Parameters:
    ///   - folder: 从那台 Mac 上取来、要放上剪贴板的文件放在这里。
    ///   - delivered: 以前的窗口送到过哪一份。
    ///   - send: 补发按键用，直接送到那台 Mac。
    init(model: RemoteSessionModel, pasteboard: NSPasteboard.Name, folder: ClipboardFolder, delivered: DeliveredCopies, files: FileClient,
         open: @escaping @Sendable (ChannelOpening.Purpose) async throws -> SecureChannel, send: @escaping (InputEvent) -> Void) {
        self.model = model
        self.pasteboard = pasteboard
        self.folder = folder
        self.delivered = delivered
        self.files = files
        self.open = open
        self.send = send
    }

    /// 可以反复调，没变化就什么都不做。方向在开通道时就说定，所以改方向要换一条。
    func share(_ wanted: ClipboardDirections) {
        // 人关掉的，连着文件一起不要了。只看他选了什么：断线时也会走到这里，那时正在传的恢复以后要接着传。
        if !model.sendsClipboard {
            sender.stop()
            paste.giveUp(nil)
        }
        if !model.receivesClipboard { fetcher.forget() }
        guard wanted != directions else { return }
        directions = wanted
        sharing?.cancel()
        sharing = nil
        guard wanted != ClipboardDirections() else { return }
        sharing = Task { [weak self, open] in
            while !Task.isCancelled {
                if let channel = try? await open(.clipboard(toHost: wanted.sendsLocalChanges, toController: wanted.appliesRemoteChanges)) {
                    guard let sync = self?.makeSync(on: channel, wanted) else { return channel.close() }
                    // 断着的时候人走开了，那时取不了，连上以后也不会再「离开」一次。
                    if self?.isInUse == false { self?.fetcher.start() }
                    await sync.run()
                }
                // 通道断了，会话还在，就再开一条。
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func makeSync(on channel: SecureChannel, _ directions: ClipboardDirections) -> ClipboardSync {
        // 旧版的被控端收不了文件，复制的是文件时照旧说一声。新版的不用说，这边会送过去。
        var onLocalCopy: (@Sendable (LocalFiles?) -> FileCopy?)?
        if model.abilities.contains(.copiesFiles) { onLocalCopy = { _ in nil } }
        let sync = ClipboardSync(channel: channel, pasteboard: pasteboard, directions: directions, localCopy: localCopy, onLocalCopy: onLocalCopy) { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        self.sync = sync
        return sync
    }

    /// 会话结束了。占着位置还没取完的要放手，不然粘贴的一方会白等。
    func stopFiles() {
        sender.stop()
        fetcher.forget()
    }

    /// 「取到这台 Mac」。又大又久，所以照文件面板的办法取：看得到进度，能停，断了接着传，好了在「下载」里。
    func fetchCopiedFiles() {
        guard let copy = fetcher.takeWaiting() else { return }
        Task { [files, model] in
            do {
                let picked = try await files.list(copy.path)
                model.files.perform(.fetch(picked.entries.map(picked.path(of:))))
                model.notice = String(localized: "正在取，好了放在「下载」里")
            } catch { model.notice = String(localized: "那台 Mac 上复制的文件没取过来：\(error.localizedDescription)") }
        }
    }

    /// 刚恢复、通道还没开好时也照实说：说成不用送的话，正在传的文件会被停掉，⌘V 贴出来的是那边的旧内容。
    private var newestCopy: (change: Int, status: LocalCopy.Status) {
        let change = NSPasteboard.changeCount(of: pasteboard)
        guard model.sendsClipboard else { return (change, .settled) }
        let status = localCopy.status(at: change)
        // 这条线断了，要人再按一次指纹才接得上，等也等不到。
        return (change, status == .pending && sync == nil && model.waitsForOwner ? .blocked(nil) : status)
    }

    private func makeLocalCopy() -> LocalCopy {
        LocalCopy(isWanted: false, settled: delivered.last(model.id)) { [weak self] in Task { @MainActor in self?.localCopyChanged() } }
    }

    private func localCopyChanged() {
        let copy = newestCopy
        delivered.save(localCopy.status(at: copy.change) == .settled ? copy.change : nil, model.id)
        // 从那台 Mac 上取来的，又被剪贴板管理器重写了一遍。那边本来就有。
        if case .files(let copied) = copy.status, copied.urls.allSatisfy(folder.contains) { return localCopy.arrived(copy.change) }
        paste.refresh()
        sender.refresh()
    }

    private func handle(_ event: ClipboardEvent) {
        switch event {
        case .filesCopiedByPeer, .skippedByPeer:
            // 那边有了更新的，这台 Mac 上那一份不用再送。
            localCopy.arrived(newestCopy.change)
            fetcher.forget()
        case .received: fetcher.forget()
        case .sent, .skipped, .failed: break
        }
        if case .filesCopiedByPeer(let copy) = event {
            fetcher.remember(copy)
            // 复制完马上就走，这时人已经离开了。
            if !isInUse { fetcher.start() }
        }
        if let notice = event.notice { model.notice = notice }
    }

    private func explainWhyFilesStopped() {
        owesExplanation = !isInUse
        if isInUse { model.notice = String(localized: "又复制了别的，刚才的文件没有传完") }
    }

    private func makeSender() -> CopiedFilesSender {
        CopiedFilesSender(paste: paste, newestCopy: { [unowned self] in newestCopy }, seconds: { [unowned self] in seconds(for: $0, at: sendingSpeed) }, send: { [weak self, files] items, progress in
            let begun = ContinuousClock.now, limit = files.throttle.bytesPerSecond, result = try await files.send(items, toClipboard: true, progress: progress)
            self?.sendingSpeed.record(result.byteCount, in: .now - begun, over: self?.model.route?.kind, limit: limit)
            return result
        }, arrived: { [localCopy] in localCopy.arrived($0) }, show: { [model] in model.copiedFiles = $0 }, notify: { [model] in model.notice = $0 },
        gaveWay: { [unowned self] in explainWhyFilesStopped() })
    }

    private func makeFetcher() -> CopiedFilesFetcher {
        CopiedFilesFetcher(pasteboard: pasteboard, folder: folder, seconds: { [unowned self] in seconds(for: $0, at: fetchingSpeed) }, fetch: { [weak self, files] copy, folder, progress in
            let begun = ContinuousClock.now, limit = files.throttle.bytesPerSecond, result = try await files.fetch(copy, into: folder, progress: progress)
            self?.fetchingSpeed.record(result.byteCount, in: .now - begun, over: self?.model.route?.kind, limit: limit)
            return result
        }, show: { [model] in model.copiedFiles = $0 }, notify: { [model] in model.notice = $0 })
    }

    private func seconds(for bytes: Int64, at speed: RecentSpeed) -> Double { speed.seconds(for: bytes, over: model.route?.kind, limit: files.throttle.bytesPerSecond) }
}

/// 这台 Mac 剪贴板上的这一份送到过哪几台 Mac。用剪贴板的变化计数来认。
///
/// 记在窗口外面，退出应用也还在：窗口关了再开、第二天再打开应用，剪贴板可能都没变过。那时再送一遍，会盖掉那边后来复制的。
@MainActor struct DeliveredCopies {
    /// 这一次开机。重启以后变化计数从头数，以前记的不能算。
    let boot: String
    let read: @MainActor () -> [String: Any]
    let write: @MainActor ([String: Any]) -> Void

    /// 记在应用的设置里。
    static var live: Self {
        let key = "deliveredCopies"
        return Self(boot: bootSession, read: { UserDefaults.standard.dictionary(forKey: key) ?? [:] }, write: { UserDefaults.standard.set($0, forKey: key) })
    }

    /// 送到过那台 Mac 的是哪一次变化。
    func last(_ host: DeviceID) -> Int? {
        guard let saved = read()[host.raw.base64EncodedString()] as? [String: Any], saved["boot"] as? String == boot else { return nil }
        return saved["change"] as? Int
    }

    /// - Parameter change: nil 表示眼前这一份还没送到。
    func save(_ change: Int?, _ host: DeviceID) {
        // 剪贴板空着的时候，每看一眼都会走到这里。
        guard change != last(host) else { return }
        var all = read()
        all[host.raw.base64EncodedString()] = change.map { ["boot": boot, "change": $0] as [String: Any] }
        write(all)
    }

    private static var bootSession: String {
        var text = [CChar](repeating: 0, count: 64), size = text.count
        guard sysctlbyname("kern.bootsessionuuid", &text, &size, nil, 0) == 0 else { return UUID().uuidString }
        return String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}

extension ClipboardEvent {
    /// 要告诉人的那几种。标成密码的内容不同步是应该的，说出来反而提醒了旁边的人。
    var notice: String? {
        switch self {
        case .skipped(.tooLarge): String(localized: "剪贴板里的内容超过 20 MB，没有同步")
        case .skipped(.files): String(localized: "复制的是文件，没有送过去。把它拖到画面上，或者用文件面板")
        case .skipped(.accessDenied): String(localized: "系统不让 PeaceDesk 读剪贴板。到「系统设置 → 隐私与安全性 → 从其他App粘贴」里允许 PeaceDesk")
        case .skipped(.timedOut): String(localized: "复制内容的那个应用一直没给出内容，没有同步")
        case .skippedByPeer(.tooLarge): String(localized: "那台 Mac 上复制的内容超过 20 MB，没有同步过来")
        case .skippedByPeer(.files): String(localized: "那台 Mac 上复制的是文件，没有取过来。要拿过来就用文件面板")
        case .skippedByPeer(.accessDenied): String(localized: "那台 Mac 的系统不让 PeaceDeskHost 读剪贴板。到那台 Mac 的「系统设置 → 隐私与安全性 → 从其他App粘贴」里允许 PeaceDeskHost")
        case .skippedByPeer(.timedOut): String(localized: "那台 Mac 上复制内容的那个应用一直没给出内容，没有同步过来")
        case .failed(let error): String(localized: "剪贴板没能同步：\(error.localizedDescription)")
        case .skipped(.concealed), .skippedByPeer(.concealed), .sent, .received, .filesCopiedByPeer: nil
        }
    }
}

extension PasteHold.Failure {
    var notice: String {
        switch self {
        case .late: String(localized: "剪贴板还没送到，再按一次 ⌘V")
        // 标成密码的平时不提。但按了 ⌘V 没有反应，得有个说法。
        case .blocked(.concealed): String(localized: "这次复制的内容不让别的应用留存，没有送到那台 Mac")
        case .blocked(let reason): reason.flatMap { ClipboardEvent.skipped($0).notice } ?? String(localized: "这次复制的内容送不过去，只能在这台 Mac 上粘贴")
        }
    }
}
