import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Observation
import Synchronization

/// 那台 Mac 的另一块屏，开在自己的窗口里。只有画面走自己的通道，键鼠、光标、声音和剪贴板都是主会话的。
@MainActor @Observable final class ExtraScreen {
    enum Picture {
        /// 还一张都没有。
        case waiting
        case live
        /// 停在最后一张，不是现在的了。
        case stale
    }

    /// 送画面的一条连接：一个控制通道加一个实时通道。断了就整个换掉。
    private final class Feed: Sendable {
        /// 关掉以后，正在解的最后一张还会送到。不能再显示：换了新连接会闪回旧的。
        private final class Gate: Sendable {
            let hasPicture = Atomic(false)
            private let isOpen = Mutex(true)

            func pass(_ picture: ReceivedPicture, to view: PictureView) {
                isOpen.withLock {
                    guard $0 else { return }
                    view.show(picture)
                    hasPicture.store(true, ordering: .relaxed)
                }
            }

            func close() { isOpen.withLock { $0 = false } }
        }

        let channel: SecureChannel
        let startedAt = LinkClock.now()
        /// 最近收到包的时刻，一个都没有时是 0。
        let heardAt = Atomic<UInt64>(0)
        /// 改了要求就从这里送过去，一条接一条。
        let outbox: AsyncStream<StreamRequest>.Continuation
        private let link: RealtimeLink
        private let receiver: VideoReceiver
        private let gate = Gate()
        private let problems = Mutex<[HostProblem]>([])

        init(channel: SecureChannel, link: RealtimeLink, isLocal: Bool, view: PictureView, onPicture: @escaping @Sendable (ReceivedPicture) -> Void) {
            (self.channel, self.link) = (channel, link)
            receiver = VideoReceiver(link: link, isLocal: isLocal) { [gate] in
                gate.pass($0, to: view)
                onPicture($0)
            }
            let (mail, outbox) = AsyncStream<StreamRequest>.makeStream()
            self.outbox = outbox
            Task { [channel] in
                for await request in mail { try? await channel.send(json: request) }
            }
        }

        func start() {
            link.start { [weak self] packet in
                guard let self else { return }
                heardAt.store(packet.receivedAt, ordering: .relaxed)
                receiver.handle(packet)
            }
            Task { [self] in
                while case .message(let data)? = try? await channel.receive() {
                    if case .problems(let list)? = SessionCoding.decode(HostMessage.self, from: data) { problems.withLock { $0 = list } }
                }
                channel.close()
            }
        }

        /// 眼前的画面是这条连接送来的，那边也还拿得到新的。正在恢复的一两秒不算坏。
        var isShowing: Bool { gate.hasPicture.load(ordering: .relaxed) && !channel.isClosed && problems.withLock { $0.allSatisfy { $0 == .pictureRecovering } } }
        var isRecovering: Bool { problems.withLock { $0.contains(.pictureRecovering) } }

        func close() {
            gate.close()
            outbox.finish()
            receiver.stop()
            link.close()
            channel.close()
        }
    }

    /// 断得久了，那台 Mac 会把加出来的屏撤掉再重建，编号就变了。停着的时候才能改。
    var display: UInt32 { didSet { screen.display = display } }
    /// 那块屏的名字。
    var name: String
    var picture = Picture.waiting
    /// 此刻的那一张，停在旧的一张上时没有。正在恢复的一两秒，窗口不变样，画面其实也停着。
    var currentPicture: ReceivedPicture? { picture == .live && feed?.isRecovering != true ? view.latestPicture : nil }
    private(set) var isControlling = false
    /// 显示画面、收键鼠，铺满窗口。
    let screen: RemoteScreenView
    /// 改它就会发给那台 Mac。
    @ObservationIgnored var request: StreamRequest { didSet { if request != oldValue { feed?.outbox.yield(request) } } }

    private let view: PictureView
    private let patience: RemoteSession.Patience
    private let dial: @Sendable (StreamRequest) async throws -> SecureChannel
    private let realtime: @Sendable (SocketAddress) -> SocketAddress?
    private let onPicture: @Sendable (ReceivedPicture) -> Void
    private let onFailure: (ExtraScreen, LinkError?) -> Void

    @ObservationIgnored private var feed: Feed?
    @ObservationIgnored private var supervision: Task<Void, Never>?
    @ObservationIgnored private var opening: Task<Void, Never>?
    /// 多久没收到过包了。按看过几次来数，不看钟：这台 Mac 睡一觉起来，钟一下走了几小时，那不算画面过不来。
    @ObservationIgnored private var quiet = Duration.zero
    /// 拨号时可能弹着指纹框，人过一会儿才按，不能先放弃。
    @ObservationIgnored private var isDialing = false

    /// - Parameters:
    ///   - dial: 开一条看这块屏的通道。
    ///   - realtime: 实时通道发往哪里，见 `RemoteSession.Path`。
    ///   - onPicture: 来了一张新画面。在解码的线程上叫。
    ///   - onFailure: 主会话好好的，这块屏的画面却一直过不来，不再试了。有原因就带上。
    init(display: UInt32, name: String, request: StreamRequest, view: PictureView, system: RemoteScreenView.System, patience: RemoteSession.Patience,
         dial: @escaping @Sendable (StreamRequest) async throws -> SecureChannel, realtime: @escaping @Sendable (SocketAddress) -> SocketAddress?,
         onPicture: @escaping @Sendable (ReceivedPicture) -> Void = { _ in }, onFailure: @escaping (ExtraScreen, LinkError?) -> Void) {
        self.display = display
        self.name = name
        self.request = request
        self.view = view
        self.patience = patience
        self.dial = dial
        self.realtime = realtime
        self.onPicture = onPicture
        self.onFailure = onFailure
        screen = RemoteScreenView(picture: view, pictureRect: { view.convert(view.pictureRect, to: view.superview) }, system: system)
        screen.display = display
        screen.magnifier = PictureMagnifier(picture: view, stage: screen)
        screen.canControl = { [weak self] in self?.picture == .live }
        screen.onControllingChange = { [weak self] in self?.isControlling = $0 }
        view.onPictureRectChange = { [weak screen] _ in if let screen { screen.window?.invalidateCursorRects(for: screen) } }
    }

    // MARK: 跟着主会话走

    /// 主会话连着：一直要画面，断了自己再开。可以反复调。
    func resume() {
        guard supervision == nil else { return }
        quiet = .zero
        supervision = Task { [weak self, patience] in
            while !Task.isCancelled {
                self?.check()
                try? await Task.sleep(for: patience.checkInterval)
            }
        }
    }

    /// 主会话断了，或者窗口要关了。画面停在最后一张。
    func pause() {
        supervision?.cancel()
        opening?.cancel()
        feed?.close()
        (supervision, opening, feed, isDialing) = (nil, nil, nil, false)
        judge(isLive: false)
        screen.magnifier?.forget()
    }

    private func check() {
        quiet += patience.checkInterval
        if let feed {
            let now = LinkClock.now(), heardAt = feed.heardAt.load(ordering: .relaxed), silence = now &- min(now, max(heardAt, feed.startedAt))
            let isHeard = heardAt > 0 && silence < patience.untilReconnecting
            if isHeard { quiet = .zero }
            judge(isLive: isHeard && feed.isShowing)
            if feed.channel.isClosed || silence >= patience.untilRealtimeBlocked {
                feed.close()
                self.feed = nil
            }
        }
        if quiet >= .microseconds(Int64(patience.untilRealtimeBlocked) * 2), !isDialing { return fail(nil) }
        if feed == nil { open() }
    }

    private func judge(isLive: Bool) {
        guard isLive != (picture == .live) else { return }
        picture = isLive ? .live : .stale
        if isLive { screen.takeControlWhenReady() } else { screen.pauseControlling() }
    }

    private func fail(_ error: LinkError?) {
        pause()
        onFailure(self, error)
    }

    // MARK: 开通道

    private func open() {
        guard opening == nil else { return }
        opening = Task { [weak self, patience] in
            do { try await self?.connect() } catch LinkError.identity(let reason) {
                // 弹了指纹框，人没有按。再试一次又会弹出来。
                if !Task.isCancelled { self?.fail(.identity(reason)) }
                return
            } catch {}
            try? await Task.sleep(for: patience.betweenAttempts)
            if !Task.isCancelled { self?.opening = nil }
        }
    }

    private func connect() async throws {
        let asked = request, quietBefore = quiet
        isDialing = true
        // 停过一次的话，这两样已经归下一次拨号了。
        defer { if !Task.isCancelled { isDialing = false } }
        let channel = try await dial(asked)
        // 等人按指纹的时间，不算画面过不来。
        if !Task.isCancelled { quiet = quietBefore }
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            channel.close()
        }
        defer { deadline.cancel() }
        do {
            guard let welcome = try await channel.receive(json: ScreenWelcome.self), let address = channel.remoteAddress(port: welcome.realtimePort), let target = realtime(address),
                  // 等回音的时候，窗口可能关了，主会话也可能断了。
                  !Task.isCancelled else { throw LinkError.closed }
            let new = Feed(channel: channel, link: try RealtimeLink.controller(to: target, secret: welcome.realtimeSecret), isLocal: LocalNetwork.contains(address), view: view, onPicture: onPicture)
            feed = new
            new.start()
            if request != asked { new.outbox.yield(request) }
        } catch {
            channel.close()
            throw error
        }
    }
}
