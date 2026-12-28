#if DEBUG
import AppKit
import Carbon.HIToolbox
import PeaceDeskCore
@testable import PeaceDeskHostKit
import PeaceDeskLink
@testable import PeaceDeskShare
import PeaceDeskTestKit
import Synchronization

/// 演示 Mac 的一块屏：多大，上面的东西摆在哪。单位是点，左上角是原点。
struct DemoScreen: Equatable {
    let id: UInt32, name: String
    /// 第几块，从 1 数起。
    let number: Int
    let size: CGSize, pixels: CGSize
    /// 桌面只摆在一块屏上，别的屏上是一个钟、几个按钮和一个球。
    let isHome: Bool

    init(_ display: DisplayInfo, number: Int, isHome: Bool) {
        (id, name, self.number, self.isHome) = (display.id, display.name, number, isHome)
        pixels = CGSize(width: display.width, height: display.height)
        size = CGSize(width: Double(display.width) / display.scale, height: Double(display.height) / display.scale)
    }

    static func all(_ displays: [DisplayInfo]) -> [DemoScreen] {
        // 主控端要一块和自己一样大的屏时，窗口都挪到那一块上。
        let home = displays.first { $0.id == FakeHostMachine.virtualDisplayID } ?? displays.first(where: \.isMain) ?? displays.first
        return displays.enumerated().map { DemoScreen($1, number: $0 + 1, isHome: $1.id == home?.id) }
    }

    /// 别的屏有大有小，上面的东西跟着放大。
    var unit: CGFloat { size.height / 540 }

    var menuBar: CGRect { CGRect(x: 0, y: 0, width: size.width, height: 28) }
    var note: CGRect { frame(0.035, 0.085, 0.43, 0.47) }
    var page: CGRect { frame(0.49, 0.085, 0.36, 0.70) }
    var board: CGRect { frame(0.035, 0.585, 0.255, 0.27) }
    var panel: CGRect { frame(0.305, 0.585, 0.16, 0.27) }
    var textArea: CGRect { CGRect(x: note.minX + 20, y: note.minY + 50, width: note.width - 40, height: note.height - 64) }
    var pageArea: CGRect { CGRect(x: page.minX, y: page.minY + 38, width: page.width, height: page.height - 38) }
    /// 别的屏上哪里都能画。
    var boardArea: CGRect { isHome ? CGRect(x: board.minX, y: board.minY + 38, width: board.width, height: board.height - 38) : CGRect(origin: .zero, size: size) }
    var countButton: CGRect { isHome ? CGRect(x: panel.minX + 14, y: panel.minY + 50, width: panel.width - 28, height: 30) : sideButton(0) }
    var animationButton: CGRect { isHome ? CGRect(x: panel.minX + 14, y: panel.minY + 88, width: panel.width - 28, height: 30) : sideButton(1) }
    var clearButton: CGRect { isHome ? CGRect(x: board.maxX - 60, y: board.minY + 8, width: 48, height: 22) : sideButton(2) }
    var track: CGRect { isHome ? CGRect(x: panel.minX + 14, y: panel.maxY - 58, width: panel.width - 28, height: 40) : frame(0.25, 0.76, 0.5, 0.085) }
    var passwordField: CGRect { CGRect(x: size.width / 2 - 110, y: size.height * 0.66, width: 220, height: 32) }
    /// 线照画板的大小记（0 到 1），画板换了地方、换了大小，线还在原处。
    func onBoard(_ point: CGPoint) -> CGPoint { CGPoint(x: (point.x - boardArea.minX) / boardArea.width, y: (point.y - boardArea.minY) / boardArea.height) }
    func fromBoard(_ point: CGPoint) -> CGPoint { CGPoint(x: boardArea.minX + point.x * boardArea.width, y: boardArea.minY + point.y * boardArea.height) }
    func icon(_ index: Int) -> CGRect { CGRect(x: size.width - 118, y: 60 + CGFloat(index) * 104, width: 92, height: 88) }

    private func sideButton(_ index: Int) -> CGRect {
        CGRect(x: size.width / 2 + (CGFloat(index) - 1.5) * 142 * unit + 6 * unit, y: size.height * 0.62, width: 130 * unit, height: 34 * unit)
    }

    private func frame(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
        CGRect(x: (x * size.width).rounded(), y: (y * size.height).rounded(), width: (width * size.width).rounded(), height: (height * size.height).rounded())
    }
}

/// 演示 Mac 的假桌面：几个能动手试的窗口，键鼠送到了就有反应。不录屏，也不碰这台 Mac 上任何别的应用。
///
/// 状态只在 `queue` 上读写。
final class DemoDesktop: @unchecked Sendable {
    enum Place: Equatable { case text, board, page, count, animation, clearBoard, file(Int), elsewhere }
    struct Stroke { var points: [CGPoint]; var hue: CGFloat }

    /// 一块屏上留下的。
    struct Marks {
        var strokes: [Stroke] = [], clicks = 0, typed = ""
        /// 球以前一共跑了多久，这次是什么时候跑起来的，微秒。
        var rolled: UInt64 = 0, rollingSince: UInt64?

        mutating func startOrStopBall() {
            let now = LinkClock.now()
            if let since = rollingSince { (rolled, rollingSince) = (rolled + now - since, nil) } else { rollingSince = now }
        }
    }

    /// 不经过这里就会变的。变了才重画，没变就让两头都歇着。
    private struct Sight: Equatable {
        var minute: Int, screen: ScreenState, isAsleep: Bool, typed: Int, inputSource: String, displays: [DisplayInfo]
    }

    static let password = "1234"
    static let externalDisplay: UInt32 = 2

    let queue = DispatchQueue(label: "demo.desktop", qos: .userInteractive)
    let machine: FakeHostMachine
    let clipboard: NSPasteboard.Name, drag: NSPasteboard.Name
    /// 桌面上能拖出去的文件，和收到的文件放在哪。
    let files: [URL], received: URL

    /// 现在几点。出图时固定不变。
    let time: @Sendable () -> Date
    /// 远程最近一次按回车或者点鼠标的时刻，锁屏上的密码就是这样交上去的。
    let confirmedAt = Atomic<UInt64>(0)

    // 只在 `queue` 上用
    private(set) var screens: [DemoScreen], home: DemoScreen
    private var marks: [UInt32: Marks] = [:]
    /// 每块屏变过几次，和所有屏一起变过几次。
    private var changes: [UInt32: Int] = [:], sharedChanges = 0
    private var sight: Sight?
    let storage: NSTextStorage, layout = NSLayoutManager(), container = NSTextContainer(size: .zero)
    private(set) var caret = 0, anchor = 0
    private(set) var scrolled: CGFloat = 0
    private(set) var heard: (text: String, until: Date, display: UInt32)?
    private(set) var typedPassword = "", isPasswordWrong = false
    /// 主控端没说是哪块屏的时候，就是主窗口正在看的这块。
    private var aimed: UInt32 = 1
    private var pointer: (display: UInt32, point: CGPoint) = (1, CGPoint(x: 640, y: 400))
    /// 上一次点在哪块屏上，打的字就到哪块。0 是桌面，它会跟着窗口换到别的屏上。
    private var focused: UInt32 = 0
    /// 「下载」里收到了什么，桌面上每个文件夹里有几样。
    private(set) var receivedNames: [String] = [], counts: [Int: Int] = [:]
    private(set) var draggedFile: Int?
    private var pressed: (place: Place, display: UInt32, point: CGPoint)?
    /// 每块屏画过几张。
    var pictures: [UInt32: Int] = [:]
    private var onCursor: (@Sendable (CursorState) -> Void)?
    private var shownCursor: NSCursor?
    private let keyboard: Data?
    private var deadKeys: UInt32 = 0

    private let textAttributes: [NSAttributedString.Key: Any] = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 5
        return [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor(white: 0.13, alpha: 1), .paragraphStyle: style]
    }()

    /// - Parameter keyboard: 键盘布局，只能在主线程上问，见 `readKeyboard`。
    init(machine: FakeHostMachine, clipboard: NSPasteboard.Name, drag: NSPasteboard.Name, files: [URL], received: URL, keyboard: Data?, time: @escaping @Sendable () -> Date = { .now }) {
        (self.machine, self.clipboard, self.drag, self.files, self.received, self.keyboard, self.time) = (machine, clipboard, drag, files, received, keyboard, time)
        screens = DemoScreen.all(machine.now.displays)
        home = screens[0]
        storage = NSTextStorage(string: String(localized: """
        在这里打字试试，光标会跟着走。

        ⌘A 全选，⌘C 拷贝，⌘V 粘贴。两边共用剪贴板以后，拷贝的东西在你自己的 Mac 上也能粘贴。
        这台演示 Mac 没有输入法，只打得出英文；真的 Mac 用它自己的输入法。


        """), attributes: textAttributes)
        container.lineFragmentPadding = 0
        container.size = CGSize(width: home.textArea.width, height: 100_000)
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        caret = storage.length
        anchor = caret
    }

    @MainActor static func readKeyboard() -> Data? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        return Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
    }

    static let pageLines = 160, pageLineHeight: CGFloat = 26
    var pageLength: CGFloat { CGFloat(Self.pageLines) * Self.pageLineHeight + 32 }

    private func place(at point: CGPoint, on screen: DemoScreen) -> Place {
        if screen.clearButton.contains(point) { return .clearBoard }
        if screen.countButton.contains(point) { return .count }
        if screen.animationButton.contains(point) { return .animation }
        if screen.boardArea.contains(point) { return .board }
        if screen.textArea.insetBy(dx: -20, dy: -8).contains(point) { return .text }
        if screen.pageArea.contains(point) { return .page }
        if let index = files.indices.first(where: { screen.icon($0).contains(point) }) { return .file(index) }
        return .elsewhere
    }

    // MARK: 给采集用的

    func screen(_ id: UInt32) -> DemoScreen? { screens.first { $0.id == id } }

    /// 桌面跟着窗口一起挪，记在编号 0 上。
    func marks(on screen: DemoScreen) -> Marks { marks[screen.isHome ? 0 : screen.id, default: Marks()] }

    private func mark(_ screen: DemoScreen, _ change: (inout Marks) -> Void) {
        change(&marks[screen.isHome ? 0 : screen.id, default: Marks()])
        changed(on: screen.id)
    }

    /// 这块屏变过几次，和上次一样就不用重画。
    func version(of display: UInt32) -> Int { sharedChanges + changes[display, default: 0] }

    /// 球正在跑，一直要画。
    func isMoving(on screen: DemoScreen) -> Bool { marks(on: screen).rollingSince != nil && machine.now.screen == .unlocked }

    private func changed(on display: UInt32) { changes[display, default: 0] += 1 }
    private func changedEverywhere() { sharedChanges += 1 }

    /// 每一帧之前看一眼：时钟、锁屏、替人打密码、插拔屏幕，都不经过这里。
    func look() {
        dispatchPrecondition(condition: .onQueue(queue))
        let now = machine.now
        let sight = Sight(minute: Int(time().timeIntervalSinceReferenceDate / 60), screen: now.screen, isAsleep: now.isDisplayAsleep, typed: now.passwordField.count,
                          inputSource: now.inputSource, displays: now.displays)
        if sight != self.sight {
            if sight.displays != self.sight?.displays { arrange(DemoScreen.all(now.displays)) }
            self.sight = sight
            changedEverywhere()
        }
        if let heard, heard.until < .now {
            self.heard = nil
            changed(on: heard.display)
        }
    }

    private func arrange(_ screens: [DemoScreen]) {
        self.screens = screens
        if let home = screens.first(where: \.isHome) { self.home = home }
        container.size = CGSize(width: home.textArea.width, height: 100_000)
        // 撤掉的屏再插回来，是重新开始。
        for id in marks.keys where id != 0 && screen(id) == nil { marks[id] = nil }
        if let pressed, screen(pressed.display) == nil { letGo() }
    }

    /// 每秒看一眼收到了什么，桌面上的文件夹里多了什么。
    func lookAtFolders() {
        func names(in folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted() }
        let received = names(in: received)
        let counts = Dictionary(uniqueKeysWithValues: files.indices.filter { files[$0].hasDirectoryPath }.map { ($0, names(in: files[$0]).count) })
        queue.async { [self] in
            guard received != receivedNames || counts != self.counts else { return }
            (receivedNames, self.counts) = (received, counts)
            changed(on: home.id)
        }
    }

    func watchCursor(_ onChange: (@Sendable (CursorState) -> Void)?) {
        queue.async { [self] in
            onCursor = onChange
            shownCursor = nil
            showCursor()
        }
    }

    private func showCursor() {
        let cursor: NSCursor = if machine.now.screen != .unlocked { .arrow } else {
            switch screen(pointer.display).map({ place(at: pointer.point, on: $0) }) ?? .elsewhere {
            case .text: .iBeam
            case .board: .crosshair
            case .count, .animation, .clearBoard: .pointingHand
            case .file: draggedFile == nil ? .arrow : .closedHand
            case .page, .elsewhere: .arrow
            }
        }
        guard cursor != shownCursor, let onCursor, let image = cursor.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        shownCursor = cursor
        let hotSpot = cursor.hotSpot
        if let shape = CursorShape(drawing: image, size: cursor.image.size, hotSpot: hotSpot) { onCursor(.shape(shape)) }
    }

    /// 拖着文件停在哪个文件夹上，和它占着这块屏的哪一块。没停在文件夹上就是 nil。
    func folder(under point: DropPoint) async -> (folder: URL, area: CGRect)? {
        await withCheckedContinuation { answer in
            queue.async { [self] in
                look()
                guard let screen = screen(aimed), screen.isHome, machine.now.screen == .unlocked else { return answer.resume(returning: nil) }
                let place = CGPoint(x: CGFloat(point.x) * screen.size.width, y: CGFloat(point.y) * screen.size.height)
                answer.resume(returning: files.indices.first { files[$0].hasDirectoryPath && screen.icon($0).contains(place) }.map {
                    let icon = screen.icon($0)
                    return (files[$0], CGRect(x: icon.minX / screen.size.width, y: icon.minY / screen.size.height, width: icon.width / screen.size.width, height: icon.height / screen.size.height))
                })
            }
        }
    }

    // MARK: 键鼠

    func aim(at display: UInt32) { queue.async { self.aimed = display } }

    /// - Returns: 那块屏已经不在了就是 false。
    private func point(at position: PointerPosition) -> Bool {
        guard let screen = screen(position.display == 0 ? aimed : position.display) else { return false }
        pointer = (screen.id, CGPoint(x: CGFloat(position.x) * screen.size.width, y: CGFloat(position.y) * screen.size.height))
        return true
    }

    func move(to position: PointerPosition) {
        queue.async { [self] in
            look()
            guard point(at: position) else { return }
            if let pressed { dragged(from: pressed) }
            showCursor()
        }
    }

    func take(_ event: InputEvent) {
        queue.async { [self] in
            look()
            // 熄了屏，碰一下就亮，这一下不算数。
            if machine.now.isDisplayAsleep {
                machine.arrange { $0.isDisplayAsleep = false }
                return changedEverywhere()
            }
            switch event {
            case .key(let code, isDown: true, _, let flags):
                if [kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(code)) { confirmedAt.store(LinkClock.now(), ordering: .relaxed) }
                press(code, flags)
            case .button(let button, let isDown, let clickCount, let position, _):
                if isDown { confirmedAt.store(LinkClock.now(), ordering: .relaxed) }
                guard point(at: position) else { return letGo() }
                if button == 0 { if isDown { pressDown(clickCount) } else { letGo() } } else if isDown { hear(String(localized: "收到了鼠标右键"), on: pointer.display) }
            case .scroll(let delta, let position, _): scroll(delta, at: position)
            case .gesture(let gesture, _, _): if gesture.phase == .began { hear(gesture.kind == .magnify ? String(localized: "收到了捏合") : gesture.kind == .rotate ? String(localized: "收到了旋转") : String(localized: "收到了双指轻点两下")) }
            case .capsLockKey(isDown: true): hear(String(localized: "收到大写锁定键"))
            case .releaseAll: letGo()
            case .key, .capsLockKey, .pointerRested: break
            }
            showCursor()
        }
    }

    func cancelDrag() { queue.async { self.letGo() } }

    /// 没说在哪块屏上，就是打字的那块。
    private func hear(_ text: String, on display: UInt32? = nil) {
        let display = display ?? (screen(focused) ?? home).id
        if let heard, heard.display != display { changed(on: heard.display) }
        heard = (text, .now + 1.6, display)
        changed(on: display)
    }

    private func pressDown(_ clickCount: UInt8) {
        guard machine.now.screen == .unlocked, let screen = screen(pointer.display) else { return }
        let point = pointer.point, place = place(at: point, on: screen)
        pressed = (place, screen.id, point)
        focused = screen.isHome ? 0 : screen.id
        switch place {
        case .text:
            caret = index(at: point)
            anchor = caret
            if clickCount == 2 {
                let word = storage.doubleClick(at: min(caret, max(0, storage.length - 1)))
                (anchor, caret) = (word.location, NSMaxRange(word))
            } else if clickCount > 2 { (anchor, caret) = (0, storage.length) }
        case .board: mark(screen) { $0.strokes.append(Stroke(points: [screen.onBoard(point)], hue: CGFloat($0.strokes.count % 7) / 7)) }
        case .clearBoard: mark(screen) { ($0.strokes, $0.typed) = ([], "") }
        case .count: mark(screen) { $0.clicks += 1 }
        case .animation: mark(screen) { $0.startOrStopBall() }
        case .file, .page, .elsewhere: break
        }
        changed(on: screen.id)
    }

    private func dragged(from start: (place: Place, display: UInt32, point: CGPoint)) {
        // 按着拖到了另一块屏上：文件跟着走，画的线和选的字停在边上。
        guard let screen = screen(start.display) else { return }
        let isSameScreen = pointer.display == start.display
        switch start.place {
        case .text: if isSameScreen { caret = index(at: pointer.point) }
        case .board: if isSameScreen { mark(screen) { [point = screen.onBoard(pointer.point)] in if !$0.strokes.isEmpty { $0.strokes[$0.strokes.count - 1].points.append(point) } } }
        case .file(let index):
            if draggedFile == nil, !isSameScreen || hypot(pointer.point.x - start.point.x, pointer.point.y - start.point.y) > 4 {
                draggedFile = index
                // 和真的访达一样：一开始拖就写拖放剪贴板，被控端就是从这里看出来的。
                NSPasteboard.withExclusiveUse(of: drag) {
                    $0.clearContents()
                    $0.writeObjects([files[index] as NSURL])
                }
            }
        case .page, .count, .animation, .clearBoard, .elsewhere: return
        }
        changed(on: screen.id)
    }

    private func letGo() {
        guard let pressed else { return }
        (self.pressed, draggedFile) = (nil, nil)
        changed(on: pressed.display)
    }

    private func scroll(_ delta: ScrollDelta, at position: PointerPosition) {
        guard point(at: position), machine.now.screen == .unlocked, pointer.display == home.id, home.page.contains(pointer.point) else { return }
        let new = min(max(0, scrolled - CGFloat(delta.y) * (delta.isPrecise ? 1 : 18)), max(0, pageLength - home.pageArea.height))
        guard new != scrolled else { return }
        scrolled = new
        changed(on: home.id)
    }

    private func index(at point: CGPoint) -> Int {
        var fraction: CGFloat = 0
        let place = CGPoint(x: point.x - home.textArea.minX, y: point.y - home.textArea.minY)
        let index = layout.characterIndex(for: place, in: container, fractionOfDistanceBetweenInsertionPoints: &fraction)
        return min(storage.length, index + (fraction > 0.5 ? 1 : 0))
    }

    var selection: NSRange { NSRange(location: min(caret, anchor), length: abs(caret - anchor)) }

    private func replaceSelection(with text: String) {
        let range = selection
        storage.replaceCharacters(in: range, with: NSAttributedString(string: text, attributes: textAttributes))
        caret = range.location + (text as NSString).length
        anchor = caret
    }

    private func press(_ code: UInt16, _ flags: ModifierFlags) {
        let isShifted = flags.contains(.shift)
        if machine.now.screen != .unlocked { return typeOnLockScreen(code, flags) }
        if let side = screen(focused) { return type(code, flags, on: side) }
        if flags.contains(.command) || flags.contains(.control) {
            switch (Int(code), flags.contains(.command)) {
            case (kVK_ANSI_A, true): (anchor, caret) = (0, storage.length)
            case (kVK_ANSI_C, true), (kVK_ANSI_X, true):
                let text = (storage.string as NSString).substring(with: selection)
                guard !text.isEmpty else { return hear(String(localized: "先选中一段字，再按 ⌘C")) }
                NSPasteboard.withExclusiveUse(of: clipboard) {
                    $0.clearContents()
                    $0.setString(text, forType: .string)
                }
                if Int(code) == kVK_ANSI_X { replaceSelection(with: "") }
                hear(String(localized: "演示 Mac 拷贝了 \(text.count) 个字"))
            case (kVK_ANSI_V, true): paste()
            default: hear(String(localized: "收到 \(Self.name(of: code, flags, characters(code, [])))"))
            }
            return changed(on: home.id)
        }
        switch Int(code) {
        case kVK_Delete:
            if selection.length == 0, caret > 0 { anchor = (storage.string as NSString).rangeOfComposedCharacterSequence(at: caret - 1).location }
            replaceSelection(with: "")
        case kVK_ForwardDelete:
            if selection.length == 0, caret < storage.length { anchor = NSMaxRange((storage.string as NSString).rangeOfComposedCharacterSequence(at: caret)) }
            replaceSelection(with: "")
        case kVK_Return, kVK_ANSI_KeypadEnter: replaceSelection(with: "\n")
        case kVK_Tab: replaceSelection(with: "\t")
        case kVK_LeftArrow: moveCaret(to: selection.length > 0 && !isShifted ? selection.location : caret - 1, extends: isShifted)
        case kVK_RightArrow: moveCaret(to: selection.length > 0 && !isShifted ? NSMaxRange(selection) : caret + 1, extends: isShifted)
        case kVK_UpArrow, kVK_DownArrow:
            let place = caretRect
            moveCaret(to: index(at: CGPoint(x: place.minX, y: Int(code) == kVK_UpArrow ? place.minY - 6 : place.maxY + 8)), extends: isShifted)
        case kVK_Escape: hear(String(localized: "收到 ⎋"))
        default:
            let text = characters(code, flags)
            guard Self.isWriting(text) else { return hear(String(localized: "收到 \(Self.name(of: code, flags, ""))")) }
            replaceSelection(with: text)
        }
        changed(on: home.id)
    }

    /// 别的屏上没有备忘录，打的字排成一行。
    private func type(_ code: UInt16, _ flags: ModifierFlags, on screen: DemoScreen) {
        let text = characters(code, flags)
        if Int(code) == kVK_Delete { return mark(screen) { $0.typed = String($0.typed.dropLast()) } }
        guard flags.isDisjoint(with: [.command, .control]), Self.isWriting(text) else { return hear(String(localized: "收到 \(Self.name(of: code, flags, characters(code, [])))")) }
        mark(screen) { $0.typed = String(($0.typed + text).suffix(40)) }
    }

    /// 是字，不是方向键、功能键那些。
    private static func isWriting(_ text: String) -> Bool { !text.isEmpty && text.unicodeScalars.allSatisfy { $0.value >= 32 && !(0xF700...0xF8FF ~= $0.value) } }

    private func moveCaret(to index: Int, extends: Bool) {
        caret = min(max(0, index), storage.length)
        if !extends { anchor = caret }
    }

    /// 粘贴文字；剪贴板里是文件时说一声收到了什么。
    private func paste() {
        let (text, files) = NSPasteboard.withExclusiveUse(of: clipboard) { board in
            (board.string(forType: .string), board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
        }
        if !files.isEmpty { replaceSelection(with: files.map { String(localized: "［文件：\($0.lastPathComponent)］") }.joined(separator: " ")) }
        else if let text { replaceSelection(with: text) }
        else { hear(String(localized: "演示 Mac 的剪贴板是空的")) }
    }

    private func typeOnLockScreen(_ code: UInt16, _ flags: ModifierFlags) {
        switch Int(code) {
        case kVK_Return, kVK_ANSI_KeypadEnter:
            isPasswordWrong = typedPassword != Self.password
            typedPassword = ""
            if !isPasswordWrong { machine.setScreen(.unlocked) }
        case kVK_Delete: typedPassword = String(typedPassword.dropLast())
        case kVK_Escape: typedPassword = ""
        default: typedPassword += characters(code, flags)
        }
        changedEverywhere()
    }

    /// 插入点在屏幕上的位置。
    var caretRect: CGRect {
        let textArea = home.textArea
        layout.ensureLayout(for: container)
        if caret >= storage.length || layout.numberOfGlyphs == 0 {
            let extra = layout.extraLineFragmentRect
            if extra.height > 0 { return CGRect(x: textArea.minX, y: textArea.minY + extra.minY, width: 2, height: 19) }
            let used = layout.usedRect(for: container)
            guard layout.numberOfGlyphs > 0 else { return CGRect(x: textArea.minX, y: textArea.minY + used.minY, width: 2, height: 19) }
            let glyph = layout.numberOfGlyphs - 1, line = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
            return CGRect(x: textArea.minX + line.maxX, y: textArea.minY + line.minY, width: 2, height: 19)
        }
        let glyph = layout.glyphIndexForCharacter(at: caret), line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return CGRect(x: textArea.minX + line.minX + layout.location(forGlyphAt: glyph).x, y: textArea.minY + line.minY, width: 2, height: 19)
    }

    private func characters(_ code: UInt16, _ flags: ModifierFlags) -> String {
        guard let keyboard else { return "" }
        var modifiers: UInt32 = 0
        if flags.contains(.shift) { modifiers |= UInt32(shiftKey >> 8) }
        if flags.contains(.option) { modifiers |= UInt32(optionKey >> 8) }
        if flags.contains(.capsLock) { modifiers |= UInt32(alphaLock >> 8) }
        var length = 0, characters = [UniChar](repeating: 0, count: 4)
        let status = keyboard.withUnsafeBytes {
            UCKeyTranslate($0.baseAddress!.assumingMemoryBound(to: UCKeyboardLayout.self), code, UInt16(kUCKeyActionDown), modifiers, UInt32(LMGetKbdType()), 0, &deadKeys, 4, &length, &characters)
        }
        return status == noErr ? String(utf16CodeUnits: characters, count: length) : ""
    }

    private static func name(of code: UInt16, _ flags: ModifierFlags, _ character: String) -> String {
        let names = [kVK_Tab: "⇥", kVK_Space: String(localized: "空格"), kVK_Return: "↩", kVK_Escape: "⎋", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Delete: "⌫",
                     kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_Home: "↖", kVK_End: "↘", kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F11: "F11", kVK_F12: "F12"]
        let modifiers = [(ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")].filter { flags.contains($0.0) }.map(\.1).joined()
        return modifiers + (names[Int(code)] ?? (character.isEmpty ? String(localized: "键码 \(code)") : character.uppercased()))
    }
}
#endif
