import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskShare
import UniformTypeIdentifiers
import XCTest
@testable import PeaceDeskControlKit

/// 文件拖进远程窗口以后存到哪：松手在面板上，存进面板正开着的文件夹；在画面上，存进鼠标底下的文件夹，认不出来就存到「下载 → PeaceDesk」。
@MainActor final class ControllerUIFileDropTests: XCTestCase {
    private let didFiles = Recorder<FileAction>()
    private let files = [URL(fileURLWithPath: "/tmp/甲.txt"), URL(fileURLWithPath: "/tmp/乙")]
    private let documents = "/Users/demo/Documents"
    private let receiving = "松手就存到「书房的 Mac mini」的「下载 → PeaceDesk」"
    private lazy var model = {
        let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini")
        model.phase = .connected
        model.features = [.files]
        model.abilities = [.storesIntoChosenFolder]
        (model.files.path, model.files.parent, model.files.roots) = (documents, "/Users/demo", ["/Users/demo", "/Volumes"])
        model.files.perform = { [didFiles] in didFiles.record($0) }
        model.files.isShown = true
        return model
    }()
    private lazy var controller = RemoteWindowController(model: model, screenView: StandInPicture(), noticeLifetime: { _ in .seconds(1) })
    private lazy var screen = Offscreen(controller.window!)

    override func setUp() async throws { Offscreen.prepare() }

    /// 拖到窗口的这个位置，松手。返回松手前界面上怎么说，和松手后发送了什么。
    private func drop(_ drag: DragStub? = nil, atX x: CGFloat) throws -> (hint: String, did: [FileAction]) {
        let area = try XCTUnwrap(screen.window.contentView), drag = drag ?? DragStub(files)
        defer { drag.draggingPasteboard.releaseGlobally() }
        drag.draggingLocation = NSPoint(x: x, y: 300)
        XCTAssertEqual(area.draggingEntered(drag), .copy)
        XCTAssertEqual(area.draggingUpdated(drag), .copy)
        screen.settle()
        let hint = screen.texts.filter { $0.contains("松手") }.joined()
        XCTAssertTrue(area.performDragOperation(drag))
        area.draggingEnded(drag)
        XCTAssertTrue(screen.wait { !screen.says("松手") })
        return (hint, didFiles.take().filter { if case .send = $0 { true } else { false } })
    }

    private var overPanel: CGFloat { controller.window!.contentView!.bounds.width - 60 }

    func testThePanelStoresIntoTheOpenFolder() throws {
        var (hint, did) = try drop(atX: overPanel)
        XCTAssertEqual(hint, "松手就存到「文稿」")
        XCTAssertEqual(did, [.send(files, into: documents)])
        (hint, did) = try drop(atX: 200)
        XCTAssertEqual(hint, receiving)
        XCTAssertEqual(did, [.send(files)], "旧版的那台 Mac 说不出底下是哪个文件夹")
    }

    /// 说了存到「文稿」，就不能存到别处去。
    func testFallsBackWhenThePanelCannotTakeIt() throws {
        for (why, change) in [
            ("旧版的那台 Mac 只会存到「下载 → PeaceDesk」", { $0.abilities = [] }), ("还没打开过文件夹", { $0.files.path = "" }),
            ("外接盘那一层本身不能存东西", { ($0.files.path, $0.files.parent) = ("/Volumes", nil) })
        ] as [(String, (RemoteSessionModel) -> Void)] {
            let before = (model.abilities, model.files.path, model.files.parent)
            change(model)
            let (hint, did) = try drop(atX: overPanel)
            XCTAssertEqual(hint, receiving, why)
            XCTAssertEqual(did, [.send(files)], why)
            (model.abilities, model.files.path, model.files.parent) = before
        }
        (model.files.path, model.files.parent) = ("/Users/demo", nil)
        XCTAssertEqual(try drop(atX: overPanel).did, [.send(files, into: "/Users/demo")], "主目录可以")
    }

    /// 从面板边上拖到画面上，提示跟着换，不能两边都亮着。
    func testTheHintFollowsTheMouse() throws {
        let area = try XCTUnwrap(screen.window.contentView), drag = DragStub(files)
        defer { drag.draggingPasteboard.releaseGlobally() }
        drag.draggingLocation = NSPoint(x: overPanel, y: 300)
        _ = area.draggingEntered(drag)
        XCTAssertTrue(model.files.isReceivingDrop)
        drag.draggingLocation.x = 200
        _ = area.draggingUpdated(drag)
        XCTAssertFalse(model.files.isReceivingDrop)
        XCTAssertTrue(screen.wait { screen.says(receiving) })
        drag.draggingLocation.x = overPanel
        _ = area.draggingUpdated(drag)
        XCTAssertTrue(screen.wait { !screen.says(receiving) && screen.says("松手就存到") })
        area.draggingExited(drag)
        XCTAssertFalse(model.files.isReceivingDrop)
    }

    /// 面板没打开的时候，整个窗口都是画面。面板不能自己弹出来，进度看工具栏。
    func testAClosedPanelStaysClosed() throws {
        model.files.isShown = false
        let (_, did) = try drop(atX: overPanel)
        XCTAssertEqual(did, [.send(files)])
        XCTAssertFalse(model.files.isShown)
    }

    // MARK: 鼠标底下的文件夹

    /// 画面居中放着，左右各留 100 点黑边。
    private func pictureWindow(_ change: (RemoteSessionModel) -> Void = { _ in }) -> (controller: RemoteWindowController, screen: Offscreen) {
        model.files.isShown = false
        model.abilities.insert(.findsFolderUnderPointer)
        change(model)
        weak var view: NSView?
        let picture = RemoteScreenView(picture: NSView(), pictureRect: { view.map { $0.bounds.insetBy(dx: 100, dy: 0) } ?? .zero }, system: .init(
            isFocused: { _ in false }, isKeyPressed: { _ in false }, pressedButtons: { 0 }, isSecureInputActive: { false }, isMenuOpen: { false }, isCaptureAllowed: { false },
            startCapture: { _ in nil }, localKeyboard: { LocalKeyboard(isCapsLockOn: false, inputSource: nil) }, restoreLocalKeyboard: { _ in }))
        view = picture
        let controller = RemoteWindowController(model: model, screenView: picture, noticeLifetime: { _ in .seconds(1) })
        return (controller, Offscreen(controller.window!))
    }

    func testAsksWhatIsUnderTheMouse() throws {
        let (controller, screen) = pictureWindow(), area = try XCTUnwrap(screen.window.contentView), drag = DragStub(files), size = area.bounds.size
        defer {
            drag.draggingPasteboard.releaseGlobally()
            controller.close()
        }
        _ = didFiles.take()
        let quarter = DropPoint(x: 0.25, y: 0.25)
        drag.draggingLocation = NSPoint(x: 100 + (size.width - 200) * 0.25, y: size.height * 0.75)
        XCTAssertEqual(area.draggingEntered(drag), .copy)
        XCTAssertEqual(area.draggingUpdated(drag), .copy)
        XCTAssertEqual(didFiles.take(), [.aim(at: quarter)], "停着不动不用再问")

        model.files.dropDestination = .asking
        XCTAssertFalse(screen.wait(upTo: 0.2) { screen.says("松手") }, "还没问到就不说")
        model.files.dropDestination = .folder(DropFolder(path: documents, home: "/Users/demo", area: CGRect(x: 0, y: 0, width: 0.5, height: 0.5)))
        XCTAssertTrue(screen.wait { screen.says("松手就存到「文稿」") }, "\(screen.texts)")
        model.files.dropDestination = .receivingFolder
        XCTAssertTrue(screen.wait { screen.says(receiving) }, "\(screen.texts)")

        XCTAssertTrue(area.performDragOperation(drag))
        area.draggingEnded(drag)
        XCTAssertEqual(didFiles.take(), [.drop(files, at: quarter), .aim(at: nil)])
    }

    /// 黑边不是那台 Mac 的画面，没有东西在底下。
    func testTheBlackBarsAreNotThePicture() throws {
        let (controller, screen) = pictureWindow(), area = try XCTUnwrap(screen.window.contentView), drag = DragStub(files)
        defer {
            drag.draggingPasteboard.releaseGlobally()
            controller.close()
        }
        _ = didFiles.take()
        drag.draggingLocation = NSPoint(x: 300, y: 300)
        _ = area.draggingEntered(drag)
        drag.draggingLocation.x = 50
        _ = area.draggingUpdated(drag)
        let asked = didFiles.take()
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(asked.last, .aim(at: nil))
        XCTAssertTrue(area.performDragOperation(drag))
        area.draggingEnded(drag)
        XCTAssertEqual(didFiles.take(), [.send(files)])
    }

    // MARK: 从别的应用里拖来的图片

    /// 和浏览器、「照片」一样，只答应松手以后给一个文件。
    private final class Promising: NSObject, NSFilePromiseProviderDelegate {
        func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { "猫.jpeg" }
        func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping ((any Error)?) -> Void) { completionHandler(CocoaError(.featureUnsupported)) }
    }

    private let source = Promising()

    private func promisedPicture() -> DragStub {
        let drag = DragStub([])
        drag.draggingPasteboard.writeObjects([NSFilePromiseProvider(fileType: UTType.jpeg.identifier, delegate: source)])
        return drag
    }

    /// 拖着一张图片停在这里，看得到提示，然后松手。返回要存到哪。
    private func dropPicture(in screen: Offscreen, at point: NSPoint) throws -> (folder: String?, point: DropPoint?) {
        let area = try XCTUnwrap(screen.window.contentView), drag = promisedPicture()
        defer { drag.draggingPasteboard.releaseGlobally() }
        drag.draggingLocation = point
        XCTAssertEqual(area.draggingEntered(drag), .copy)
        XCTAssertEqual(area.draggingUpdated(drag), .copy)
        XCTAssertTrue(screen.wait { screen.says("松手就存到") })
        _ = didFiles.take()
        XCTAssertTrue(area.performDragOperation(drag))
        area.draggingEnded(drag)
        let sent = didFiles.take().compactMap { if case .sendPictures(let pictures, let folder, let point) = $0 { (kind: pictures.kind, folder: folder, point: point) } else { nil } }
        XCTAssertEqual(sent.map(\.kind), ["图片"])
        return (sent.first?.folder, sent.first?.point)
    }

    /// 还没有文件地址，画面上和面板上也都收，存到哪和拖文件一样。
    func testPicturesFromOtherAppsAreTakenToo() throws {
        let types = try XCTUnwrap(screen.window.contentView).registeredDraggedTypes
        XCTAssertTrue(Set(types).isSuperset(of: [.fileURL, .png, .tiff] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }), "没登记的类型系统不会来问")
        let onPanel = try dropPicture(in: screen, at: NSPoint(x: overPanel, y: 300))
        XCTAssertEqual(onPanel.folder, documents)
        XCTAssertNil(onPanel.point)

        let (controller, screen) = pictureWindow(), size = try XCTUnwrap(screen.window.contentView).bounds.size
        defer { controller.close() }
        let onPicture = try dropPicture(in: screen, at: NSPoint(x: 100 + (size.width - 200) * 0.25, y: size.height * 0.75))
        XCTAssertNil(onPicture.folder)
        XCTAssertEqual(onPicture.point, DropPoint(x: 0.25, y: 0.25))
    }

    /// 文件面板里的也是「答应给一个文件」，拖到旁边的画面上，不能取过来又送回去。
    func testWhatComesFromThatMacIsNotSentBack() throws {
        let area = try XCTUnwrap(screen.window.contentView), drag = promisedPicture()
        defer { drag.draggingPasteboard.releaseGlobally() }
        drag.draggingLocation = NSPoint(x: 200, y: 300)
        drag.draggingSource = NSTableView()
        XCTAssertEqual(area.draggingEntered(drag), [])
        XCTAssertEqual(area.draggingUpdated(drag), [])
        XCTAssertFalse(screen.wait(upTo: 0.2) { screen.says("松手") })
    }

    /// 访达拖来的同时也带着图片，那是图标，或者缩小过的。
    func testFilesWinOverTheirPictures() throws {
        let drag = DragStub([]), item = NSPasteboardItem()
        item.setString(files[0].absoluteString, forType: .fileURL)
        item.setData(Data([1]), forType: .tiff)
        drag.draggingPasteboard.writeObjects([item])
        let (_, did) = try drop(drag, atX: 200)
        XCTAssertEqual(did, [.send([files[0]])])
    }

    func testThePanelSaysItIsStillWaitingForThePicture() {
        model.files.transfers = [.init(name: "图片", direction: .toHost, startsOver: true, waitsFor: "图片")]
        XCTAssertTrue(screen.wait { screen.says("正在拿图片") }, "\(screen.texts)")
        model.files.transfers[0].waitsFor = nil
        XCTAssertTrue(screen.wait { screen.says("正在清点") }, "\(screen.texts)")
    }
}
