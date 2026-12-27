import AppKit
import PeaceDeskCore
import Synchronization

/// 被控端：主控端按着左键的时候，看有没有应用开始拖文件。
///
/// 系统不会来通知。但任何应用开始拖放都要重写拖放剪贴板，它的变化计数就变了；苹果的「屏幕共享」也是这样看出来的。
public final class DragWatch: Sendable {
    private struct Press {
        /// 左键按在哪。
        let start: PointerPosition
        /// 按下之前的变化计数。
        let change: Int
        /// 正拖着文件。
        var isDragging = false
        /// 说给主控端的那几个文件。
        var copy: FileCopy?
    }

    private struct State {
        /// 按下过几次。看的那一头慢一步，要知道是不是还是那一次。
        var presses = 0
        var current: Press?
    }

    private static let escape: UInt16 = 0x35

    private let pasteboard: NSPasteboard.Name
    private let picked: PickedFiles
    private let onDrag: @Sendable (FileCopy) -> Void
    /// 来源应用要是卡住了，读的一方会跟着停很久，所以不能占用别人的队列。
    private let queue = DispatchQueue(label: "peacedesk.drag", qos: .userInitiated)
    private let state = Mutex(State())

    /// - Parameters:
    ///   - picked: 拖着的文件登记在这里，主控端凭编号来取。
    ///   - onDrag: 开始拖文件了。一次按下最多叫一次，在后台线程上。
    public init(pasteboard: NSPasteboard.Name, picked: PickedFiles, onDrag: @escaping @Sendable (FileCopy) -> Void) {
        (self.pasteboard, self.picked, self.onDrag) = (pasteboard, picked, onDrag)
    }

    /// 每个事件注入之前都要告诉它，不会等剪贴板。
    public func willInject(_ event: InputEvent) {
        switch event {
        case .button(0, isDown: true, _, let start, _):
            let change = NSPasteboard.changeCount(of: pasteboard)
            look(state.withLock { state in
                state.presses += 1
                state.current = Press(start: start, change: change)
                return state.presses
            })
        // 放下了，或者人自己按 Esc 取消了，都不会再来取。
        case .button(0, isDown: false, _, _, _), .key(Self.escape, isDown: true, _, _):
            if state.withLock({ exchange(&$0.current, with: nil) })?.copy != nil { picked.forget(.drag) }
        case .button, .key, .scroll, .gesture, .capsLockKey, .releaseAll, .pointerRested: break
        }
    }

    /// 正拖着这几个文件。
    public func isDragging(_ copy: UUID) -> Bool { state.withLock { $0.current?.copy?.id == copy } }

    /// 正拖着文件，而现在要替人取消。返回左键按在哪；没在拖文件时返回 nil。
    ///
    /// 文件还能取：多半是主控端接着在拖。到下一次拖文件才作废。
    public func cancel() -> PointerPosition? {
        state.withLock { state in
            guard let current = state.current, current.isDragging else { return nil }
            state.current = nil
            return current.start
        }
    }

    /// 每 20 毫秒看一眼，直到松手，或者看清楚了拖的是什么。
    /// - Parameters:
    ///   - seen: 上一眼有几项。
    ///   - patience: 开始拖了，最多再看几眼。
    private func look(_ press: Int, seen: Int? = nil, patience: Int = 50) {
        queue.asyncAfter(deadline: .now() + .milliseconds(20)) { [self] in
            guard let before = state.withLock({ $0.presses == press ? $0.current?.change : nil }) else { return }
            guard NSPasteboard.changeCount(of: pasteboard) != before else { return look(press) }
            // 计数先变，东西可能还没写完：连着两眼一样多才读。一直没有的话，拖的是照片、邮件附件这类还没有文件的。
            let reader = ClipboardReader(pasteboard)
            guard reader.count > 0, reader.count == seen else {
                if patience > 0 { look(press, seen: reader.count, patience: patience - 1) }
                return
            }
            report(reader.fileURLs, press)
        }
    }

    private func report(_ files: [URL], _ press: Int) {
        // 读完已经松了手，或者又按了一次，就不提了。
        func update(_ change: (inout Press) -> Void) -> Bool {
            state.withLock { state in
                guard state.presses == press, state.current != nil else { return false }
                change(&state.current!)
                return true
            }
        }
        guard !files.isEmpty, update({ $0.isDragging = true }), let copy = picked.pick(LocalFiles(dragged: files), by: .drag) else { return }
        guard update({ $0.copy = copy }) else { return picked.forget(.drag) }
        onDrag(copy)
    }
}

private extension LocalFiles {
    /// 里面有文件夹就不数了：打开来数，那台 Mac 上可能会弹窗问能不能看，而人多半只是在那边挪个地方。
    init(dragged files: [URL]) {
        self.init(urls: files, bytes: FileTree.totalBytes(of: files, opensFolders: false, within: .milliseconds(200)))
    }
}
