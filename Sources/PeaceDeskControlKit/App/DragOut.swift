import AppKit
import PeaceDeskCore
import PeaceDeskShare

/// 在远程画面里拖着文件，一直拖出了窗口：接着在这台 Mac 上拖，放到访达、桌面或者别的应用里。
///
/// 小的先取过来，拖着的是真的文件，哪个应用都收。大的放下以后才取，只有访达、桌面和少数应用会等。
@MainActor final class DragOut: NSObject, NSDraggingSource {
    /// 鼠标在哪。
    enum Place { case inside, nearEdge, outside }

    /// 要问系统、要系统做的事。测试时换成替身，不能真的拖起来。
    struct System {
        var place: @MainActor (NSEvent, NSView) -> Place
        var isLeftButtonDown: @MainActor () -> Bool
        var begin: @MainActor ([NSDraggingItem], NSEvent, NSView, any NSDraggingSource) -> Void
        /// 已经拖到外面了，小文件还没取完，最多再等多久。
        var patience = Duration.milliseconds(300)
        /// 同一台 Mac 开着几个窗口时，在外面停多久才算拖出来。
        var betweenWindows = Duration.milliseconds(300)
    }

    typealias Fetch = @Sendable (_ paths: [String], _ folder: URL, _ progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferResult

    /// 那台 Mac 上正拖着的。
    private struct Offer {
        let copy: FileCopy
        /// 都叫什么，哪些是文件夹。
        let files: Task<RemoteFolder, Error>
        /// 先取过来的。
        var local: Task<[URL], Error>?
        /// 拖到外面了，正要接过来。
        var taking: Task<Void, Never>?
        /// 接不过来，已经说过了。
        var isRefused = false
    }

    private static let escape: UInt16 = 0x35
    /// 多大以内先取过来，家里的网络上不到一秒。
    private static let small: Int64 = 20_000_000
    private static let most = 1_000

    private let folder: ClipboardFolder
    private let system: System
    private let list: @Sendable (FileCopy) async throws -> RemoteFolder
    private let fetch: Fetch
    private let taken: (UUID) -> Void
    private let released: () -> Void
    private let show: (CopiedFilesStatus?) -> Void
    private let notify: (String) -> Void

    private var isPressed = false
    private var offer: Offer?
    /// 在外面的最后一步。
    private var latest: (event: NSEvent, view: NSView)?
    /// 正在这台 Mac 上拖的是先取过来的，这一份。
    private var given: UUID?
    /// 放下以后系统会一次来要所有的，一个接一个取。
    private var delivery: Task<TransferResult, Error>?
    private var delivered = 0, awaited = 0

    /// - Parameters:
    ///   - folder: 先取过来的放在这里。
    ///   - taken: 接过来了，那台 Mac 上的那次要取消。
    ///   - released: 在这台 Mac 上放下了，或者没拖成。
    ///   - show: 一直显示着的情况，nil 表示没有要说的。
    ///   - notify: 说一声就过去的。
    init(folder: ClipboardFolder, system: System, list: @escaping @Sendable (FileCopy) async throws -> RemoteFolder, fetch: @escaping Fetch,
         taken: @escaping (UUID) -> Void, released: @escaping () -> Void, show: @escaping (CopiedFilesStatus?) -> Void, notify: @escaping (String) -> Void) {
        self.folder = folder
        self.system = system
        self.list = list
        self.fetch = fetch
        self.taken = taken
        self.released = released
        self.show = show
        self.notify = notify
    }

    // MARK: 还在画面里

    /// 键鼠要送过去了，返回真正该送的。松了手、按了 Esc，那边就不拖了。
    func sending(_ event: InputEvent) -> InputEvent {
        switch event {
        case .button(0, let isDown, _, _, _): isPressed = isDown
        case .releaseAll: isPressed = false
        case .key(Self.escape, isDown: true, _, _): break
        default: return event
        }
        let offer = offer
        forget()
        // 拖到了外面，还没接过来就松了手。照送的话，那边会放在画面边上，访达可能就把文件移走了。换成全部抬起，那边会先取消。
        guard case .button(_, isDown: false, _, _, _) = event, let offer, offer.taking != nil else { return event }
        if !offer.isRefused { notify(String(localized: "松手太快，文件没拖出来。拖到窗口外面停一下再放")) }
        return .releaseAll
    }

    /// 那台 Mac 上开始拖这几个文件了。
    func offered(_ copy: FileCopy) {
        // 消息来得慢，可能已经松了手。
        guard isPressed, copy.isPlausible else { return }
        forget()
        offer = Offer(copy: copy, files: Task { [list] in try await list(copy) })
    }

    /// 按着左键移动了一步。
    func dragged(_ event: NSEvent, in view: NSView) {
        guard offer != nil else { return }
        let place = system.place(event, view)
        if place != .inside { fetchAhead() }
        guard place == .outside else {
            offer?.taking?.cancel()
            offer?.taking = nil
            return
        }
        latest = (event, view)
        guard offer?.taking == nil else { return }
        // 几个窗口之间有空隙，快快地过去是要拖到另一块屏上，停一下才是要拖出来。
        let pause = (view as? RemoteScreenView)?.siblings().isEmpty == false ? system.betweenWindows : .zero
        offer?.taking = Task { [weak self] in
            try? await Task.sleep(for: pause)
            if !Task.isCancelled { await self?.take() }
        }
    }

    private func fetchAhead() {
        guard let offer, offer.local == nil, let bytes = offer.copy.bytes, bytes <= Self.small, offer.copy.count <= Self.most else { return }
        self.offer?.local = Task { [fetch, folder] in
            let files = try await offer.files.value, result = try await fetch(files.entries.map(files.path(of:)), folder.folder(for: offer.copy.id)) { _ in }
            // 少了的话不能给，看不出来少了。
            guard result.saved.count == files.entries.count else { throw result.skipped.first?.reason ?? FileProblem(.notFound) }
            return result.saved.map { URL(fileURLWithPath: $0) }
        }
    }

    private func forget() {
        guard let offer else { return }
        (self.offer, latest) = (nil, nil)
        offer.files.cancel()
        offer.taking?.cancel()
        discard(offer)
    }

    private func discard(_ offer: Offer) {
        guard let local = offer.local else { return }
        local.cancel()
        Task { [folder] in
            _ = await local.result
            folder.remove(offer.copy.id)
        }
    }

    // MARK: 接过来

    private func take() async {
        guard let offer else { return }
        let files: RemoteFolder
        do { files = try await offer.files.value } catch { return refuse(offer, String(localized: "没能把文件拖出来：\(error.localizedDescription)")) }
        guard files.entries.count <= Self.most else { return refuse(offer, String(localized: "一次最多拖出来 \(Self.most) 个文件，再多请用文件面板")) }
        let local = await localFiles(of: offer)
        // 等的时候又回到了画面里，或者松了手。
        guard !Task.isCancelled, self.offer?.copy == offer.copy, let latest, system.isLeftButtonDown() else { return }
        (self.offer, self.latest) = (nil, nil)
        if let local {
            given = offer.copy.id
            begin(local.map { ($0 as NSURL, NSWorkspace.shared.icon(forFile: $0.path)) }, latest)
        } else {
            discard(offer)
            let promises = files.entries.compactMap { file in
                promise(file, at: files.path(of: file)).map { ($0, NSWorkspace.shared.icon(for: RemoteFilePromise.type(of: file.name, isFolder: file.isFolder))) }
            }
            guard promises.count == files.entries.count else { return notify(String(localized: "有的文件名在这台 Mac 上不能用，没能拖出来")) }
            begin(promises, latest)
            notify(String(localized: "请放到访达或桌面上，别的应用可能收不到"))
        }
        taken(offer.copy.id)
    }

    private func refuse(_ offer: Offer, _ reason: String) {
        guard !Task.isCancelled, self.offer?.copy == offer.copy, !offer.isRefused else { return }
        self.offer?.isRefused = true
        notify(reason)
    }

    /// 已经先取过来的。没取，或者一时取不完，是 nil。
    private func localFiles(of offer: Offer) async -> [URL]? {
        guard let local = offer.local else { return nil }
        let timeout = Task { [system] in
            try await Task.sleep(for: system.patience)
            local.cancel()
        }
        defer { timeout.cancel() }
        return try? await local.value
    }

    private func begin(_ files: [(writer: any NSPasteboardWriting, icon: NSImage)], _ last: (event: NSEvent, view: NSView)) {
        let point = last.view.convert(last.event.locationInWindow, from: nil)
        system.begin(files.enumerated().map { index, file in
            // 多的叠在一起，看得出不止一个就行。
            let item = NSDraggingItem(pasteboardWriter: file.writer), shift = CGFloat(min(index, 5)) * 4
            item.setDraggingFrame(NSRect(x: point.x - 16 + shift, y: point.y - 16 - shift, width: 32, height: 32), contents: file.icon)
            return item
        }, last.event, last.view, self)
    }

    // MARK: 在这台 Mac 上拖

    /// 只许复制：在同一个磁盘上访达默认是移动，会把缓存里的那份搬走。拖回自己的窗口不收。
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { context == .outsideApplication ? .copy : [] }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        ended(operation)
        released()
    }

    func ended(_ operation: NSDragOperation) {
        guard let given = exchange(&given, with: nil) else { return }
        if operation.isEmpty { folder.remove(given) } else { folder.removeLater(given) }
    }

    // MARK: 放下以后才取

    private func promise(_ file: RemoteFolder.Entry, at path: String) -> NSFilePromiseProvider? {
        RemoteFilePromise.provider(name: file.name, isFolder: file.isFolder) { [weak self] destination in
            guard let self else { throw CancellationError() }
            try await deliver(path, to: destination)
        }
    }

    private func deliver(_ path: String, to destination: URL) async throws {
        awaited += 1
        let delivery = Task { [weak self, fetch, earlier = delivery] in
            _ = await earlier?.result
            return try await RemoteFilePromise.deliver(to: destination) { folder in
                try await fetch([path], folder) { progress in DispatchQueue.main.async { MainActor.assumeIsolated { self?.advance(progress) } } }
            }
        }
        self.delivery = delivery
        defer {
            delivered += 1
            if delivered == awaited {
                (delivered, awaited) = (0, 0)
                show(nil)
            }
        }
        do {
            let result = try await delivery.value
            if let skipped = result.skipped.first { notify(String(localized: "有 \(result.skipped.count) 个文件没取过来：\(skipped.reason.localizedDescription)")) }
        } catch {
            notify(String(localized: "文件没取过来：\(error.localizedDescription)"))
            throw error
        }
    }

    private func advance(_ progress: TransferProgress) {
        guard awaited > 0 else { return }
        show(.fetching(count: awaited, progress: (Double(delivered) + progress.fraction) / Double(awaited)))
    }
}

extension DragOut.System {
    @MainActor static var live: Self {
        Self(place: { DragOut.place(of: $0, in: $1) }, isLeftButtonDown: { NSEvent.pressedMouseButtons & 1 == 1 }, begin: { items, event, view, source in
            view.beginDraggingSession(with: items, event: event, source: source).animatesToStartingPositionsOnCancelOrFail = false
        })
    }
}

extension DragOut {
    /// 出了窗口才算出去。还在窗口里、但底下是别的应用的窗口也算：松手就是放给它。全屏时没有外面，贴着左右两边就算。
    static func place(of event: NSEvent, in view: NSView) -> Place {
        guard let window = view.window else { return .inside }
        let point = window.convertPoint(toScreen: event.locationInWindow), isFullScreen = window.styleMask.contains(.fullScreen)
        // 到了同一台 Mac 的另一个画面上，是在它的两块屏之间拖。
        if let view = view as? RemoteScreenView, view.siblings().contains(where: { $0.showsPicture(at: point) }) { return .inside }
        let isCovered = !isFullScreen && window.frame.contains(point) && NSApp.window(withWindowNumber: NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)) == nil
        return place(of: point, in: window.frame, isFullScreen: isFullScreen, isCovered: isCovered)
    }

    static func place(of point: NSPoint, in window: NSRect, isFullScreen: Bool, isCovered: Bool) -> Place {
        let sides = min(point.x - window.minX, window.maxX - point.x), distance = isFullScreen ? sides : min(sides, point.y - window.minY, window.maxY - point.y)
        // 往画面边上的程序坞里拖，手快一点就会冲出去几点，那不是要拖出来。
        if isCovered || distance < (isFullScreen ? 4 : -8) { return .outside }
        return distance < 80 ? .nearEdge : .inside
    }
}
