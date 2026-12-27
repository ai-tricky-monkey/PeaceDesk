import AppKit
import CryptoKit
import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Synchronization

/// 两个方向各自的开关，默认都关。
public struct ClipboardDirections: Equatable, Sendable {
    /// 把本机复制的内容发给对方。
    public var sendsLocalChanges: Bool
    /// 把对方复制的内容写进本机剪贴板。
    public var appliesRemoteChanges: Bool

    public init(sendsLocalChanges: Bool = false, appliesRemoteChanges: Bool = false) {
        self.sendsLocalChanges = sendsLocalChanges
        self.appliesRemoteChanges = appliesRemoteChanges
    }
}

/// 只说发生了什么，不带任何内容。
public enum ClipboardEvent: Equatable, Sendable {
    public enum SkipReason: String, Codable, Error, Sendable {
        /// 所有表示加起来超过 20 MB。
        case tooLarge
        /// 被来源程序标成了密码、临时或自动生成的内容。
        case concealed
        /// 复制的是文件，而两边有一边不会用剪贴板带文件。
        case files
        /// 系统不允许本应用直接读剪贴板，要由用户到系统设置里改成允许。
        case accessDenied
        /// 来源程序（或系统的授权提示）迟迟没有给出内容。
        case timedOut
    }

    /// 对方处理完了本机的内容：已经写进它的剪贴板，可以粘贴了。对方关着接收，或者那边又有了更新的内容时，则没有写。
    case sent(bytes: Int)
    /// 对方的内容已经写进本机剪贴板。
    case received(bytes: Int)
    /// 本机复制了新内容，没有发给对方。
    case skipped(SkipReason)
    /// 对方复制了新内容，没能发过来。不会是 `concealed`：标成密码的内容，对方不会说。
    case skippedByPeer(SkipReason)
    /// 对方复制了文件，凭它到文件通道里取。
    case filesCopiedByPeer(FileCopy)
    /// 对方发来的数据不合规矩，通道已关闭。
    case failed(LinkError)
}

/// 一条通道一端的剪贴板同步，两端各有一个。
///
/// macOS 没有剪贴板变化的通知，只能定时看变化计数，变了才读。
public final class ClipboardSync: Sendable {
    /// 只有测试会改，免得干等。
    struct Timing: Sendable {
        /// 隔多久看一次变化计数。
        var poll = 0.3
        /// 发现变化后等多久再碰内容。
        var settle = 0.05
        /// 读取最多等多久。
        var readTimeout = 5.0
        /// 写进对方内容后的这段时间里，同样的内容再次出现，算作剪贴板管理器重写。
        var echo = 2.0
    }

    private struct State {
        var exchange = ClipboardExchange()
        /// 看过的最后一次变化。nil 表示发送的开关关着，或者刚打开、还没记下眼前的内容。
        var seenChange: Int?
        /// 正在送的是哪一次变化。
        var sendingChange: Int?
        var echo: Echo?
    }

    /// 刚写进剪贴板的对方内容，只记摘要。
    private struct Echo {
        var digests: [ClipboardContent.Kind: SHA256Digest]
        var expires: ContinuousClock.Instant
    }

    /// 从本机剪贴板上读出来的。
    private enum LocalContent: Sendable {
        case content(ClipboardContent)
        case files(LocalFiles)
    }

    private let channel: SecureChannel
    private let name: NSPasteboard.Name
    private let queue: DispatchQueue
    private let timing: Timing
    private let accessBehavior: @Sendable (NSPasteboard) -> NSPasteboard.AccessBehavior
    private let onEvent: @Sendable (ClipboardEvent) -> Void
    private let onLocalCopy: (@Sendable (LocalFiles?) -> FileCopy?)?
    private let localCopy: LocalCopy
    /// 打开之前就在剪贴板上的不送，只送之后复制的。
    private let sendsOnlyNewCopies: Bool
    private let state = Mutex(State())
    /// 可能又有东西可发了：本机有了新内容、欠着确认，或者对方的确认到了。
    private let (wakeups, wakeup) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    /// - Parameters:
    ///   - channel: 专给剪贴板用，不能和别的功能共用。
    ///   - localCopy: 给了就由它说现在该不该送，打开之前复制的也送。不给就一直送，但只送打开之后复制的。
    ///   - onLocalCopy: 本机剪贴板换了内容就叫一次，是文件时带着它们。返回的说给对方，它凭这个来取；nil 就不说。
    ///     两边有一边不会用剪贴板带文件时不要给，那样复制的是文件就只说一声没有送过去。
    ///   - onEvent: 在后台线程上回调。
    public convenience init(channel: SecureChannel, pasteboard: NSPasteboard.Name, directions: ClipboardDirections = ClipboardDirections(), localCopy: LocalCopy? = nil,
                            onLocalCopy: (@Sendable (LocalFiles?) -> FileCopy?)? = nil, onEvent: @escaping @Sendable (ClipboardEvent) -> Void) {
        self.init(channel: channel, pasteboard: pasteboard, directions: directions, localCopy: localCopy, timing: Timing(), accessBehavior: { $0.accessBehavior },
                  onLocalCopy: onLocalCopy, onEvent: onEvent)
    }

    init(channel: SecureChannel, pasteboard: NSPasteboard.Name, directions: ClipboardDirections, localCopy: LocalCopy? = nil, timing: Timing,
         accessBehavior: @escaping @Sendable (NSPasteboard) -> NSPasteboard.AccessBehavior, onLocalCopy: (@Sendable (LocalFiles?) -> FileCopy?)? = nil,
         onEvent: @escaping @Sendable (ClipboardEvent) -> Void) {
        self.channel = channel
        name = pasteboard
        queue = Self.queue(for: pasteboard)
        self.localCopy = localCopy ?? LocalCopy(isWanted: true)
        sendsOnlyNewCopies = localCopy == nil
        self.timing = timing
        self.accessBehavior = accessBehavior
        self.onLocalCopy = onLocalCopy
        self.onEvent = onEvent
        setDirections(directions)
    }

    private static let queues = Mutex<[NSPasteboard.Name: DispatchQueue]>([:])

    /// 系统的剪贴板接口都不是线程安全的，而同时连两台、前后两次会话，用的是同一块剪贴板。所以队列跟着剪贴板的名字走，全进程共用。
    static func queue(for name: NSPasteboard.Name) -> DispatchQueue {
        queues.withLock { queues in
            if let queue = queues[name] { return queue }
            // 一份图片有几十 MB，每次用完就释放，不等线程空闲。
            let queue = DispatchQueue(label: "peacedesk.clipboard", qos: .userInitiated, autoreleaseFrequency: .workItem)
            queues[name] = queue
            return queue
        }
    }

    /// 随时可以切换，不会等剪贴板。关掉时正在传的立刻作废。
    public func setDirections(_ directions: ClipboardDirections) {
        let startsSending = state.withLock { state -> Bool in
            let startsSending = directions.sendsLocalChanges && !state.exchange.directions.sendsLocalChanges
            if startsSending || !directions.sendsLocalChanges { (state.seenChange, state.sendingChange) = (nil, nil) }
            state.exchange.setDirections(directions)
            return startsSending
        }
        if startsSending { checkSoon() }
    }

    /// 马上看一眼有没有要送的，不等下一次轮询。不会等剪贴板。
    public func checkSoon() { queue.async { self.checkForLocalCopy() } }

    /// 一直同步到通道关闭、对方违规或任务取消才返回，返回时通道已关闭。只能调用一次。
    public func run() async {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timing.poll, repeating: timing.poll)
        timer.setEventHandler { self.checkForLocalCopy() }
        timer.activate()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.sendFrames() }
            group.addTask { await self.receiveFrames() }
            // 任何一路停下，这条通道就没用了。
            await group.next()
            channel.close()
            group.cancelAll()
        }
        timer.cancel()
        // 可能还有收齐的内容排着队等写入，会话结束后不能再动剪贴板。
        setDirections(ClipboardDirections())
    }

    // MARK: 本机复制的内容

    private var currentChange: Int { NSPasteboard.changeCount(of: name) }

    /// 看一眼有没有新复制的内容，有就交给发送的一方。只在队列上调用。
    ///
    /// 返回 false 表示剪贴板还在变，这一眼没看准。
    @discardableResult
    private func checkForLocalCopy() -> Bool {
        guard state.withLock({ $0.exchange.directions.sendsLocalChanges }) else { return true }
        let change = currentChange
        let (seen, isDue) = state.withLock { state -> (Int, Bool) in
            if state.seenChange == nil, sendsOnlyNewCopies { localCopy.set(.settled, at: change) }
            // 刚打开时，眼前的内容不是刚复制的，不能算得比对方正送来的新。
            let seen = state.seenChange ?? change
            state.seenChange = seen
            return (seen, state.sendingChange != change && localCopy.isDue(at: change))
        }
        guard change != seen || isDue else { return true }
        if change != seen {
            // 来源程序先清空、再写入，中间隔着一小会儿。
            Thread.sleep(forTimeInterval: timing.settle)
            guard currentChange == change else { return false }
            // 先记下再读，读不出来的内容就不会一遍遍重读，也不会反复弹窗。
            guard replaceSeenChange(seen, with: change) else { return true }
            // 上一次复制的文件不能再取了。
            _ = onLocalCopy?(nil)
        }
        let isWanted = localCopy.isWanted
        var content: LocalContent?, reason: ClipboardEvent.SkipReason?
        do throws(ClipboardEvent.SkipReason) {
            try checkAccess()
            let types = ClipboardReader(name).types
            guard !types.isEmpty else {
                // 清空了，还没写进来，也可能不会再写：不算看过，下一轮再看。刚巧又变了时读到的也是空的。
                replaceSeenChange(change, with: change &- 1)
                localCopy.set(.settled, at: change)
                return currentChange == change
            }
            // 不是在这台 Mac 上复制的：别的会话写进来的，或者通用剪贴板从别的设备带来的。后者一读就会触发跨设备传输。
            guard !types.contains(.writtenByPeaceDesk), !types.contains(.fromNearbyDevice) else {
                localCopy.set(.settled, at: change)
                return true
            }
            let isFiles = types.contains(.fileURL) && onLocalCopy != nil
            // 之前那份还有一部分在路上，下一轮再看。
            if isFiles, isWanted, !state.withLock({ $0.sendingChange = nil; return $0.exchange.retireContent() }) { return true }
            // 对方用不着时不读。刚写进对方内容的那一小会儿除外，要认出剪贴板管理器重写的。
            if isWanted || (!isFiles && state.withLock { $0.echo.map { $0.expires > .now } ?? false }) { content = try readLocalCopy(types: types) }
        } catch { reason = error }
        guard currentChange == change else { return false }
        var files: LocalFiles?, copy: FileCopy?
        switch content {
        case .content(let content) where isEcho(content):
            localCopy.set(.settled, at: change)
            return true
        case .files(let read): (files, copy) = (read, onLocalCopy?(read))
        case .content, nil: break
        }
        // 系统还是不让读，上次已经说过了。
        if let reason, localCopy.status(at: change) == .blocked(reason) { return true }
        let isCurrent = state.withLock { state -> Bool in
            // 读的时候开关可能拨过。
            guard state.seenChange == change else { return false }
            let status: LocalCopy.Status = if let files { .files(files) } else if isWanted, content == nil { .blocked(reason) } else { .pending }
            localCopy.set(status, at: change)
            if isWanted, case .content(let content) = content {
                state.exchange.publish(content)
                state.sendingChange = change
            } else {
                state.exchange.keepLocalCopy(skipping: copy == nil ? (isWanted ? reason : nil) : .files, copy: copy)
            }
            return true
        }
        if isCurrent {
            if isWanted, let reason { onEvent(.skipped(reason)) }
            wakeup.yield()
        }
        return true
    }

    /// 只有记录还是 `old` 才改。开关一拨，原来的记录就作废了，这时返回 false。
    @discardableResult
    private func replaceSeenChange(_ old: Int, with new: Int) -> Bool {
        state.withLock {
            guard $0.seenChange == old else { return false }
            $0.seenChange = new
            return true
        }
    }

    /// `.ask` 时读一次弹一次窗，`.alwaysDeny` 时只会读到空的，都不去碰。`.default` 目前能直接读；系统以后真的执行时会弹窗，
    /// 弹窗一出现状态就变成 `.ask`，所以每读一种表示之前都要重新看。
    private func checkAccess() throws(ClipboardEvent.SkipReason) {
        switch NSPasteboard.withExclusiveUse(of: name, accessBehavior) {
        case .ask, .alwaysDeny: throw .accessDenied
        default: break
        }
    }

    /// 没有可同步的内容时返回 nil。
    private func readLocalCopy(types: [NSPasteboard.PasteboardType]) throws(ClipboardEvent.SkipReason) -> LocalContent? {
        guard NSPasteboard.PasteboardType.concealed.isDisjoint(with: types) else { throw .concealed }
        if types.contains(.fileURL) {
            guard onLocalCopy != nil else { throw .files }
            let files = try read { reader, checkAccess throws(ClipboardEvent.SkipReason) in
                try checkAccess()
                let urls = reader.fileURLs
                // 一个都没有，也可能是用户刚在弹窗里选了不允许。
                if urls.isEmpty { try checkAccess() }
                return LocalFiles(urls)
            }
            return files.urls.isEmpty ? nil : .files(files)
        }
        let kinds = ClipboardContent.kinds(in: types)
        guard !kinds.isEmpty else { return nil }
        let content = try read { reader, checkAccess throws(ClipboardEvent.SkipReason) in try ClipboardContent.read(kinds, from: reader, checkAccess: checkAccess) }
        return content.parts.isEmpty ? nil : .content(content)
    }

    /// 内容往往是来源程序承诺过、被要时才给的。它要是卡住了，系统等 120 秒才放手（2026-12-26 实测），
    /// 所以另起一个线程去要，队列只等一会儿就继续，两个方向都不受影响。
    ///
    /// 放弃的那个线程可能正好在队列忙着的时候返回。它用的是自己的引用，返回后也不再碰剪贴板，这种重叠压测了 3 万次没有崩溃。
    /// - Parameter read: 每读一样之前先调用一次给它的检查，抛错之后就不再碰剪贴板。
    private func read<Content: Sendable>(
        _ read: @escaping @Sendable (ClipboardReader, () throws(ClipboardEvent.SkipReason) -> Void) throws(ClipboardEvent.SkipReason) -> Content
    ) throws(ClipboardEvent.SkipReason) -> Content {
        let result = Mutex<Result<Content, ClipboardEvent.SkipReason>>(.failure(.timedOut)), isAbandoned = Atomic(false), isDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            autoreleasepool {
                let read = Result { () throws(ClipboardEvent.SkipReason) in
                    try read(ClipboardReader(name)) { () throws(ClipboardEvent.SkipReason) in
                        if isAbandoned.load(ordering: .relaxed) { throw .timedOut }
                        try checkAccess()
                    }
                }
                result.withLock { $0 = read }
            }
            isDone.signal()
        }
        guard isDone.wait(timeout: .now() + timing.readTimeout) == .success else {
            isAbandoned.store(true, ordering: .relaxed)
            throw .timedOut
        }
        return try result.withLock { $0 }.get()
    }

    /// 剪贴板管理器会把刚写进来的内容重写一遍，有的还只留纯文本，我们的标记随之丢失。没有多出新东西就不发回去。
    private func isEcho(_ content: ClipboardContent) -> Bool {
        guard let echo = state.withLock({ $0.echo }), echo.expires > .now else { return false }
        return content.parts.allSatisfy { echo.digests[$0.kind] == SHA256.hash(data: $0.data) }
    }

    // MARK: 收发

    private func sendFrames() async {
        do {
            for await _ in wakeups {
                while let frame = try state.withLock({ try $0.exchange.nextFrame() }) { try await channel.send(frame) }
            }
        } catch {
            // 断线由接收的一方处理。
        }
    }

    /// 只收不发：两边要是都停在发送上，就谁也收不到对方的数据了。
    private func receiveFrames() async {
        do {
            while let frame = try await channel.receive() {
                let outcome = try state.withLock { state in
                    let outcome = try state.exchange.receive(frame)
                    // 送到了，或者对方又有了更新的，都不用再等。
                    if let change = state.sendingChange, !state.exchange.isSending {
                        state.sendingChange = nil
                        localCopy.arrived(change)
                    }
                    return outcome
                }
                switch outcome {
                case .delivered(let bytes): onEvent(.sent(bytes: bytes))
                case .readyToWrite: queue.async { self.applyRemoteCopy() }
                case .skippedByPeer(let reason): onEvent(.skippedByPeer(reason))
                case .filesCopiedByPeer(let copy): onEvent(.filesCopiedByPeer(copy))
                case nil: break
                }
                wakeup.yield()
            }
        } catch LinkError.malformed(let detail) {
            onEvent(.failed(.malformed(detail)))
        } catch {
            // 断线是正常的结束方式。
        }
    }

    // MARK: 对方复制的内容

    /// 只在队列上调用。
    private func applyRemoteCopy() {
        // 本机刚复制、还没轮到看的内容更新：先让它发过去，对方这一份随之作废。正在变就等它停下来，不能盖掉。
        guard checkForLocalCopy() else { return queue.asyncAfter(deadline: .now() + timing.settle) { self.applyRemoteCopy() } }
        if let content = state.withLock({ $0.exchange.takeReceived() }) { write(content) }
        state.withLock { $0.exchange.finishWriting() }
        wakeup.yield()
    }

    private func write(_ content: ClipboardContent) {
        guard let change = NSPasteboard.withExclusiveUse(of: name, content.write(to:)) else { return }
        let digests = Dictionary(uniqueKeysWithValues: content.parts.map { ($0.kind, SHA256.hash(data: $0.data)) })
        state.withLock {
            if $0.seenChange != nil { $0.seenChange = change }
            $0.echo = Echo(digests: digests, expires: .now + .seconds(timing.echo))
        }
        localCopy.set(.settled, at: change)
        onEvent(.received(bytes: content.byteCount))
    }
}
