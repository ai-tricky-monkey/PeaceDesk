import AppKit
@testable import PeaceDeskControlKit
@testable import PeaceDeskMedia
@testable import PeaceDeskShare
import Foundation
import Synchronization

/// 这台 Mac 的替身：不出声，不碰真的剪贴板和下载目录，窗口不显示也算在前面。
@MainActor final class StandInDevices {
    let speaker = StandInSpeaker()
    let clipboard = TestClipboard()
    let display = StandInDisplay()
    /// 送到过每台 Mac 的是哪一份，窗口关了也还在。
    private var delivered: [String: Any] = [:]
    /// 这台 Mac 的那块屏，和它停稳要等多久。
    var localScreen = LocalScreen(), screenSettling = Duration.milliseconds(50)
    /// 终端的套接字也在里面，路径长了系统不收。
    let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-\(UUID().uuidString.prefix(8))")
    private(set) var revealed: [[URL]] = []
    /// 按着左键的鼠标在哪，和拖出来过的东西。不真的拖。
    var dragPlace = DragOut.Place.inside
    private(set) var draggedOut: [[Any]] = []

    var devices: RemoteDesktop.Devices {
        let speaker = speaker, display = display, drag = DragOut.System.standIn(place: { self.dragPlace }) { self.draggedOut.append($0) }
        return .init(screen: .standIn, makePicture: { try PictureView(layer: display.layer, onPresented: $0) }, localScreen: { [unowned self] _ in localScreen },
                     screenSettling: screenSettling, makePlayer: { try AudioStreamPlayer { _ in try speaker.open() } }, pasteboard: clipboard.name,
                     clipboardFiles: ClipboardFolder(root: folder.appending(path: "Clipboard"), pasteboard: clipboard.name),
                     deliveredCopies: DeliveredCopies(boot: "这一次", read: { [unowned self] in delivered }, write: { [unowned self] in delivered = $0 }), drag: drag,
                     downloads: folder, reveal: { self.revealed.append($0) })
    }

    func remove() {
        display.stop()
        clipboard.remove()
        try? FileManager.default.removeItem(at: folder)
    }
}

/// 一直在刷新的假屏幕：画好的画面马上就算上了屏。
@MainActor final class StandInDisplay {
    let layer = FakeScreen()
    private let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "peacedesk.test.display"))
    private final class Switch: Sendable { let isHeld = Atomic(false) }
    private let hold = Switch()

    /// 停着不刷新，画好了也上不了屏。
    var isHeld: Bool {
        get { hold.isHeld.load(ordering: .relaxed) }
        set { hold.isHeld.store(newValue, ordering: .relaxed) }
    }

    init() {
        timer.schedule(deadline: .now(), repeating: .milliseconds(5))
        timer.setEventHandler { @Sendable [layer, hold] in if !hold.isHeld.load(ordering: .relaxed) { layer.refresh() } }
        timer.activate()
    }

    func stop() { timer.cancel() }
}

/// 只数开了几次，不出声。
final class StandInSpeaker: Sendable {
    private struct State { var isBroken = false, openNow = 0 }
    private let state = Mutex(State())

    private final class Opened: Sendable {
        let onClose: @Sendable () -> Void
        init(onClose: @escaping @Sendable () -> Void) { self.onClose = onClose }
        deinit { onClose() }
    }

    var openNow: Int { state.withLock { $0.openNow } }
    var isBroken: Bool {
        get { state.withLock { $0.isBroken } }
        set { state.withLock { $0.isBroken = newValue } }
    }

    func open() throws -> AnyObject {
        try state.withLock {
            guard !$0.isBroken else { throw AudioStreamError.speaker(-1) }
            $0.openNow += 1
        }
        return Opened { [self] in state.withLock { $0.openNow -= 1 } }
    }
}

/// 一块私有的剪贴板。系统的接口不能同时从两个线程用，所以和同步走同一条队列。
final class TestClipboard: Sendable {
    let name = NSPasteboard.Name("peacedesk-test-\(UUID().uuidString)")

    private func use<Value>(_ body: (NSPasteboard) -> Value) -> Value { ClipboardSync.queue(for: name).sync { NSPasteboard.withExclusiveUse(of: name, body) } }

    var text: String? {
        get { use { $0.string(forType: .string) } }
        set {
            use {
                $0.clearContents()
                if let newValue { $0.setString(newValue, forType: .string) }
            }
        }
    }

    /// 正占着位置、没取完的不能这样读，用 `pasteElsewhere`。
    var files: [URL] {
        get { ClipboardSync.queue(for: name).sync { ClipboardReader(name).fileURLs } }
        set {
            use {
                $0.clearContents()
                $0.writeObjects(newValue.map { $0 as NSURL })
            }
        }
    }

    /// 在另一个程序里粘贴，和访达一样。还占着位置的，只有别的程序来要，系统才到主线程上叫。
    func pasteElsewhere() async throws -> [URL] {
        let script = """
            ObjC.import('AppKit')
            function run(names) {
                const items = $.NSPasteboard.pasteboardWithName(names[0]).pasteboardItems, files = []
                for (let i = 0; i < items.count; i++) files.push(ObjC.unwrap(items.objectAtIndex(i).stringForType('public.file-url')) || '')
                return files.join('\\n')
            }
            """
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", "-e", script, name.rawValue]
        process.standardOutput = output
        try process.run()
        let data = await withCheckedContinuation { done in DispatchQueue.global().async { done.resume(returning: output.fileHandleForReading.readDataToEndOfFile()) } }
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { URL(string: String($0)) }
    }

    func remove() { use { $0.releaseGlobally() } }
}

extension DragOut.System {
    @MainActor static func standIn(place: @escaping @MainActor () -> DragOut.Place = { .inside }, begin: @escaping @MainActor ([Any]) -> Void = { _ in }) -> Self {
        .init(place: { _, _ in place() }, isLeftButtonDown: { true }, begin: { items, _, _, _ in begin(items.map(\.item)) }, patience: .seconds(10))
    }
}

extension RemoteScreenView.System {
    /// 不截获，也不碰本机的键盘。
    @MainActor static var standIn: Self {
        .init(isFocused: { _ in true }, isKeyPressed: { _ in false }, pressedButtons: { 0 }, isSecureInputActive: { false }, isCaptureAllowed: { false }, startCapture: { _ in nil },
              localKeyboard: { LocalKeyboard(isCapsLockOn: false, inputSource: nil) }, restoreLocalKeyboard: { _ in })
    }
}
