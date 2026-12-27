import AppKit
import PeaceDeskCore
import PeaceDeskMedia
import PeaceDeskShare
import Metal
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 双指捏了这么多。系统没有公开怎么造。
final class Pinch: NSEvent {
    private let amount: CGFloat, place: NSPoint

    /// - Parameter place: 窗口坐标，原点在左下角。
    init(_ amount: CGFloat, at place: NSPoint) {
        (self.amount, self.place) = (amount, place)
        super.init()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override var magnification: CGFloat { amount }
    override var locationInWindow: NSPoint { place }
}

/// 一个能放大着看的窗口：真的画面视图，假的屏幕。窗口从不显示，事件直接交给视图。
@MainActor final class Glass {
    static let prefix: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]

    let rig: PictureViewRig, screen: RemoteScreenView, magnifier: PictureMagnifier
    private(set) var inputs: [InputEvent] = [], moves: [(x: Float, y: Float)] = [], prefixes: [Bool] = []
    /// 看得见的窗口，上面的在前。
    var visible: [NSWindow] = []
    var isFocused = true
    var view: PictureView { rig.view }
    var scale: Double { view.zoom.scale }
    var scrolls: [ScrollDelta] { inputs.compactMap { if case .scroll(let delta, _, _) = $0 { delta } else { nil } } }

    /// - Parameters:
    ///   - scale: 一个点有几个像素。
    ///   - picture: 不给就是和窗口一样大的一张。
    init(_ window: CGSize = CGSize(width: 480, height: 320), scale: CGFloat = 1, picture: ReceivedPicture? = nil, isControlling: Bool = true) throws {
        Offscreen.prepare()
        rig = try PictureViewRig(size: window)
        weak var glass: Glass?
        var system = RemoteScreenView.System.standIn
        system.visibleWindows = { glass?.visible ?? [] }
        system.topWindow = { _ in glass?.rig.window }
        system.isFocused = { _ in glass?.isFocused ?? false }
        let view = rig.view
        screen = RemoteScreenView(picture: view, pictureRect: { view.convert(view.pictureRect, to: view.superview) }, system: system)
        magnifier = PictureMagnifier(picture: view, stage: screen)
        glass = self
        screen.magnifier = magnifier
        rig.window.scale = scale
        rig.window.contentView = screen
        rig.post(NSWindow.didChangeScreenNotification)
        screen.onInput = { [weak self] in self?.inputs.append($0) }
        screen.onPointerMove = { [weak self] in self?.moves.append(($0, $1)) }
        screen.onPrefixChange = { [weak self] in self?.prefixes.append($0) }
        view.show(try picture ?? PictureViewRig.flat(Int(window.width * scale), Int(window.height * scale)))
        XCTAssertTrue(eventually { !view.pictureRect.isEmpty })
        screen.isControlling = isControlling
        clear()
    }

    func clear() { (inputs, moves, prefixes) = ([], [], []) }

    /// 窗口坐标，原点在左下角。
    func mouse(_ type: NSEvent.EventType, at place: NSPoint) {
        let event = NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        switch type {
        case .leftMouseDown: screen.mouseDown(with: event)
        case .leftMouseDragged: screen.mouseDragged(with: event)
        case .leftMouseUp: screen.mouseUp(with: event)
        default: screen.mouseMoved(with: event)
        }
    }

    /// 滚了一下。`up` 是系统给的数，「自然滚动」开着时手指往上是负的。
    func scroll(_ up: Int32, _ phase: CGScrollPhase? = .changed, momentum: CGMomentumScrollPhase = .none, units: CGScrollEventUnit = .pixel, isNatural: Bool = false,
                holding flags: CGEventFlags = prefix, at place: NSPoint = NSPoint(x: 240, y: 160), on view: NSView? = nil) {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 1, wheel1: up, wheel2: 0, wheel3: 0)!
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
        // 位移有没有照「自然滚动」反过来，没有公开的名字。
        event.setIntegerValueField(CGEventField(rawValue: 137)!, value: isNatural ? 1 : 0)
        event.flags = flags
        // 没有窗口的 CGEvent 转过来，位置是翻转后的屏幕坐标，所以先翻一次。
        event.location = CGPoint(x: place.x, y: CGDisplayBounds(CGMainDisplayID()).height - place.y)
        let seen = NSEvent(cgEvent: event)!
        XCTAssertEqual(seen.locationInWindow, place)
        XCTAssertEqual(seen.isDirectionInvertedFromDevice, isNatural)
        (view ?? screen).scrollWheel(with: seen)
    }

    func magnify(to scale: Double, at place: NSPoint) {
        magnifier.pinch(Pinch(scale / self.scale - 1, at: place))
        XCTAssertEqual(self.scale, scale, accuracy: 1e-9)
    }

    /// 放进真的远程窗口里。位置不记下来。
    func window(of model: RemoteSessionModel) -> RemoteWindowController {
        var layout = RemoteWindowLayout.System()
        layout.usableAreas = { _ in [NSRect(x: 100, y: 50, width: 1_500, height: 900)] }
        layout.isFocused = { _ in true }
        layout.wasFullScreen = { _ in false }
        layout.rememberFullScreen = { _, _ in }
        layout.miniPlace = { _ in nil }
        layout.rememberMiniPlace = { _, _ in }
        return RemoteWindowController(model: model, screenView: screen, noticeLifetime: { _ in .seconds(4) }, system: .init(layout: layout))
    }

    /// 走到不再动为止，不等真的时间。返回每一步之后画面在哪。
    @discardableResult func finishMoving(in seconds: TimeInterval = 1 / 120) -> [CGRect] {
        var places: [CGRect] = []
        while magnifier.timer != nil, places.count < 5_000 {
            magnifier.step(seconds)
            places.append(view.pictureRect)
        }
        XCTAssertNil(magnifier.timer, "停不下来")
        return places
    }

    // MARK: 黑白格

    /// 16 像素见方的格子，深浅相间。黑边是全黑的，和深的那种分得开。
    static func board(_ width: Int, _ height: Int) throws -> ReceivedPicture {
        let picture = try PictureViewRig.flat(width, height), pixels = picture.frame.pixels
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)!, stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        for y in 0..<height { for x in 0..<width { base.storeBytes(of: (x / 16 + y / 16) % 2 == 0 ? 235 : 60, toByteOffset: y * stride + x, as: UInt8.self) } }
        return picture
    }

    /// 窗口里的一点，和屏幕上那里画的是浅的还是深的。黑边是 nil。
    struct Spot { var place: NSPoint, isLight: Bool? }

    /// 屏幕上的每个像素，一行接一行。
    func shown() throws -> (pixels: [UInt32], width: Int, height: Int) {
        rig.settle()
        let shown = try XCTUnwrap(rig.screen.shown), width = shown.width, height = shown.height
        var pixels = [UInt32](repeating: 0, count: width * height), before = pixels
        // 机器忙时 GPU 可能还没画完，等到连着两次读出来一样、正中也有东西为止。
        XCTAssertTrue(eventually {
            before = pixels
            shown.getBytes(&pixels, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            return pixels == before && pixels[height / 2 * width + width / 2] & 0xFFFFFF != 0
        }, "没有画出来")
        return (pixels, width, height)
    }

    /// 屏幕上横一条、竖一条，每个像素看一眼。正好压在两格交界上、说不清是哪一格的不算。
    func look() throws -> [Spot] {
        let (pixels, width, height) = try shown(), scale = rig.window.scale, row = height / 3, column = width * 2 / 5
        return ((0..<width).map { ($0, row) } + (0..<height).map { (column, $0) }).compactMap { x, y in
            let light = Int(pixels[y * width + x] >> 8 & 255), place = NSPoint(x: (CGFloat(x) + 0.5) / scale, y: view.bounds.height - (CGFloat(y) + 0.5) / scale)
            return light == 0 ? Spot(place: place, isLight: nil) : abs(light - 153) > 12 ? Spot(place: place, isLight: light > 153) : nil
        }
    }

    /// 画面的这个位置是浅的还是深的。
    func isLight(_ x: Float, _ y: Float) -> Bool {
        let size = view.latestPicture!.frame.pixels, width = CVPixelBufferGetWidth(size), height = CVPixelBufferGetHeight(size)
        return (min(width - 1, Int(Double(x) * Double(width))) / 16 + min(height - 1, Int(Double(y) * Double(height))) / 16) % 2 == 0
    }
}

/// 放大画面看小字。
@MainActor final class PictureMagnifierTests: XCTestCase {
    /// 窗口、一个点几个像素、画面、放大几倍、对着哪里。有正好填满的，有留着黑边的，也有小窗那么小的。
    private static let views: [(window: CGSize, scale: CGFloat, picture: (Int, Int), magnification: Double, place: NSPoint)] = [
        (CGSize(width: 480, height: 320), 1, (480, 320), 1, NSPoint(x: 100, y: 100)), (CGSize(width: 480, height: 320), 1, (480, 320), 2, NSPoint(x: 100, y: 250)),
        (CGSize(width: 480, height: 320), 2, (1_440, 960), 3.7, NSPoint(x: 479, y: 1)), (CGSize(width: 401, height: 300), 2, (640, 400), 1.3, NSPoint(x: 200, y: 150)),
        (CGSize(width: 333, height: 517), 1, (640, 400), 2.2, NSPoint(x: 20, y: 258)), (CGSize(width: 480, height: 270), 2, (1_920, 1_080), 8, NSPoint(x: 333, y: 77)),
    ]

    override func setUp() async throws { Offscreen.prepare() }

    // MARK: 换算，一处一个

    /// 点的就是看到的那一格，一个像素都不能偏。
    func testTheMouseIsOnWhatItLooksLike() throws {
        for (window, scale, picture, magnification, place) in Self.views {
            let glass = try Glass(window, scale: scale, picture: Glass.board(picture.0, picture.1)), name = "\(window) 放大 \(magnification) 倍"
            if magnification > 1 { glass.magnify(to: magnification, at: place) }
            let spots = try glass.look()
            XCTAssertGreaterThan(spots.count, 200, name)
            for spot in spots {
                guard let isLight = spot.isLight else { continue }
                glass.mouse(.mouseMoved, at: spot.place)
                let (x, y) = try XCTUnwrap(glass.moves.last)
                guard glass.isLight(x, y) != isLight else { continue }
                return XCTFail("\(name)，\(spot.place) 看上去是\(isLight ? "浅" : "深")的，送过去的是 \(x) \(y)")
            }
        }
    }

    func testFilesLandOnWhatIsSeen() throws {
        for (window, scale, picture, magnification, place) in Self.views {
            let glass = try Glass(window, scale: scale, picture: Glass.board(picture.0, picture.1)), name = "\(window) 放大 \(magnification) 倍"
            if magnification > 1 { glass.magnify(to: magnification, at: place) }
            for spot in try glass.look() {
                let found = glass.screen.picturePosition(at: spot.place).map { glass.isLight($0.x, $0.y) }
                guard found != spot.isLight else { continue }
                return XCTFail("\(name)，松手的 \(spot.place) 看上去是 \(String(describing: spot.isLight))，算出来是 \(String(describing: found))")
            }
        }
    }

    /// 放大以后画面伸到窗口外面。拖到窗口外面，停在看得见的边上，不能一下跑到看不见的地方去。
    func testDraggingPastTheEdgeStopsAtTheLastThingSeen() throws {
        let glass = try Glass()
        glass.magnify(to: 4, at: NSPoint(x: 240, y: 160))
        glass.mouse(.leftMouseDown, at: NSPoint(x: 240, y: 160))
        glass.mouse(.leftMouseDragged, at: NSPoint(x: 900, y: 160))
        XCTAssertEqual(Double(try XCTUnwrap(glass.moves.last).x), 0.625, accuracy: 0.001, "看得见的是正中的四分之一")
        glass.mouse(.leftMouseDragged, at: NSPoint(x: -300, y: 900))
        XCTAssertEqual(Double(try XCTUnwrap(glass.moves.last).x), 0.375, accuracy: 0.001)
        XCTAssertEqual(Double(try XCTUnwrap(glass.moves.last).y), 0.375, accuracy: 0.001)
        // 看到了头，才是那块屏的边：差一点就碰不到藏起来的程序坞。
        for _ in 0..<200 { glass.view.moveVisiblePart(by: CGSize(width: 50, height: 50)) }
        glass.mouse(.leftMouseDragged, at: NSPoint(x: 900, y: -40))
        XCTAssertEqual(glass.moves.last?.x, 1)
        XCTAssertEqual(glass.moves.last?.y, 1)
    }

    /// 正在控制时捏合归那台 Mac，这边不跟着放大。它捏的是手指底下看到的那一处。
    func testPinchingWhileControllingGoesToWhatIsSeen() throws {
        for (window, scale, picture, magnification, place) in Self.views {
            let glass = try Glass(window, scale: scale, picture: Glass.board(picture.0, picture.1)), name = "\(window) 放大 \(magnification) 倍"
            if magnification > 1 { glass.magnify(to: magnification, at: place) }
            for spot in try glass.look() {
                guard let isLight = spot.isLight else { continue }
                try glass.screen.perform(.pinch(.changed, 0.5), at: spot.place)
                guard case .gesture(_, let at, _)? = glass.inputs.last else { return XCTFail("\(name)，\(spot.place) 没有送过去") }
                guard glass.isLight(at.x, at.y) != isLight else { continue }
                return XCTFail("\(name)，\(spot.place) 看上去是\(isLight ? "浅" : "深")的，送过去的是 \(at.x) \(at.y)")
            }
            XCTAssertEqual(glass.scale, magnification, accuracy: 1e-9)
        }
    }

    /// 同一台 Mac 的两块屏各开着一个窗口，按住鼠标从一个拖到另一个。
    func testDraggingOntoAnotherMagnifiedScreenLandsOnWhatIsSeen() throws {
        let first = try Glass(), second = try Glass(picture: Glass.board(1_440, 960))
        second.magnify(to: 5, at: NSPoint(x: 400, y: 30))
        first.rig.window.setFrameOrigin(NSPoint(x: 100, y: 100))
        second.rig.window.setFrameOrigin(NSPoint(x: 700, y: 130))
        first.screen.siblings = { [screen = second.screen] in [screen] }
        first.visible = [first.rig.window, second.rig.window]
        second.screen.display = 7
        let spots = try second.look()
        first.mouse(.leftMouseDown, at: NSPoint(x: 240, y: 160))
        for spot in spots {
            first.mouse(.leftMouseDragged, at: NSPoint(x: spot.place.x + 600, y: spot.place.y + 30))
            XCTAssertEqual(first.screen.pointerDisplay, 7)
            let (x, y) = try XCTUnwrap(first.moves.last)
            guard second.isLight(x, y) != spot.isLight else { continue }
            return XCTFail("\(spot.place) 送过去的是 \(x) \(y)")
        }
        // 那边放大着的画面伸到了窗口外面，那里没有画面。
        XCTAssertTrue(second.view.pictureRect.minX < -600)
        XCTAssertFalse(second.screen.showsPicture(at: NSPoint(x: 640, y: 200)))
        XCTAssertFalse(second.screen.showsPicture(at: NSPoint(x: 900, y: 460)))
        XCTAssertTrue(second.screen.showsPicture(at: NSPoint(x: 900, y: 440)))
    }

    /// 拖着文件停在上面时，框住的是看到的那个文件夹。只露出来一截的，只框那一截。
    func testTheFolderUnderAFileIsFramedWhereItIsSeen() throws {
        for (magnification, place, area) in [(1, NSPoint.zero, CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.2)), (3, NSPoint(x: 560, y: 350), CGRect(x: 0.45, y: 0.4, width: 0.1, height: 0.1)),
                                             (3, NSPoint(x: 560, y: 350), CGRect(x: 0.2, y: 0.4, width: 0.2, height: 0.1))] {
            let glass = try Glass(picture: PictureViewRig.flat(1_512, 982), isControlling: false), controller = glass.window(of: model), screen = Offscreen(controller.window!)
            if magnification > 1 { glass.magnify(to: Double(magnification), at: place) }
            XCTAssertTrue(screen.wait(upTo: 30) { glass.screen.subviews.count == 1 }, "写着几倍的先走开")
            let picture = glass.view.pictureRect, frame = controller.window!.contentView!.superview!.bounds, name = "\(magnification) 倍，\(area)"
            let seen = CGRect(x: picture.minX + area.minX * picture.width, y: picture.minY + area.minY * picture.height, width: area.width * picture.width, height: area.height * picture.height)
                .intersection(glass.view.bounds)
            func look() throws -> NSBitmapImageRep { NSBitmapImageRep(cgImage: try XCTUnwrap(screen.render())) }
            let before = try look()
            var after = before
            /// 画面视图里的这一点和拖过来之前不一样了。
            func hasChanged(_ x: CGFloat, _ y: CGFloat) -> Bool {
                let place = glass.view.convert(NSPoint(x: x, y: y), to: nil), at = (Int(place.x * 2), Int((frame.height - place.y) * 2))
                guard let old = before.colorAt(x: at.0, y: at.1), let new = after.colorAt(x: at.0, y: at.1) else { return false }
                return abs(old.blueComponent - new.blueComponent) > 0.1
            }
            model.files.dropDestination = .folder(DropFolder(path: "/Users/demo/Documents", home: "/Users/demo", area: area))
            controller.state.isReceivingDrop = true
            let edges = [(seen.minX, seen.midY, 1.0, 0.0), (seen.maxX, seen.midY, -1, 0), (seen.midX, seen.minY, 0, 1), (seen.midX, seen.maxY, 0, -1)]
            XCTAssertTrue(screen.wait(upTo: 30) {
                after = (try? look()) ?? before
                return edges.allSatisfy { hasChanged($0 + $2 * 1.5, $1 + $3 * 1.5) }
            }, "\(name)：框没有画在看到的地方")
            for (x, y, inwards, down) in edges where glass.view.bounds.insetBy(dx: 2, dy: 2).contains(CGPoint(x: x, y: y)) {
                XCTAssertFalse(hasChanged(x - inwards * 1.5, y - down * 1.5), "\(name)：框画到外面去了")
            }
            controller.state.isReceivingDrop = false
            controller.close()
        }
    }

    /// 往外拖文件看的是出没出窗口，和放大几倍无关。
    func testFilesAreDraggedOutAtTheEdgeOfTheWindow() throws {
        let glass = try Glass(), other = try Glass()
        glass.rig.window.setFrameOrigin(NSPoint(x: 100, y: 100))
        other.rig.window.setFrameOrigin(NSPoint(x: 700, y: 130))
        glass.screen.siblings = { [screen = other.screen] in [screen] }
        func places() -> [DragOut.Place] {
            [NSPoint(x: 240, y: 160), NSPoint(x: 450, y: 160), NSPoint(x: 520, y: 160), NSPoint(x: 700, y: 100), NSPoint(x: 240, y: 400)].map {
                let event = NSEvent.mouseEvent(with: .leftMouseDragged, location: $0, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                return DragOut.place(of: event, in: glass.screen)
            }
        }
        let before = places()
        XCTAssertEqual(before.suffix(3), [.outside, .inside, .outside], "两个窗口之间、另一个窗口里、窗口上面")
        for one in [glass, other] { one.magnify(to: 6, at: NSPoint(x: 240, y: 160)) }
        XCTAssertEqual(places(), before)
    }

    /// 那台 Mac 的鼠标指针照这台 Mac 上的大小画，和没放大时一样。
    func testThePointerKeepsItsSizeAndHotSpot() throws {
        let glass = try Glass(), image = NSImage(size: NSSize(width: 24, height: 32), flipped: false) { $0.fill(); return true }
        let png = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation))?.representation(using: .png, properties: [:]))
        glass.screen.cursor = .shape(CursorShape(png: png, width: 24, height: 32, hotSpotX: 5, hotSpotY: 7))
        let before = glass.screen.pictureCursor
        glass.magnify(to: 8, at: NSPoint(x: 10, y: 10))
        XCTAssertTrue(glass.screen.pictureCursor === before)
        XCTAssertEqual(before.image.size, NSSize(width: 24, height: 32))
        XCTAssertEqual(before.hotSpot, NSPoint(x: 5, y: 7))
    }

    // MARK: 按住 ⌃⌥⌘ 滚动

    func testScrollingWithThePrefixMagnifiesWhatIsUnderTheMouse() throws {
        let glass = try Glass(), place = NSPoint(x: 100, y: 250)
        glass.mouse(.mouseMoved, at: place)
        let before = try XCTUnwrap(glass.moves.last)
        glass.clear()
        glass.scroll(0, .began, at: place)
        for step in 1...20 {
            glass.scroll(10, at: place)
            XCTAssertEqual(glass.scale, exp(0.05 * Double(step)), accuracy: 1e-9, "跟手，不跳格")
        }
        XCTAssertTrue(glass.magnifier.isMagnified)
        XCTAssertTrue(glass.inputs.isEmpty, "一点都不能送给那台")
        let after = try XCTUnwrap(glass.moves.last)
        XCTAssertEqual(after.x, before.x, accuracy: 0.002)
        XCTAssertEqual(after.y, before.y, accuracy: 0.002)
        for _ in 1...40 { glass.scroll(-10, at: place) }
        XCTAssertEqual(glass.scale, 1)
        XCTAssertFalse(glass.magnifier.isMagnified)
        XCTAssertEqual(glass.view.pictureRect, CGRect(x: 0, y: 0, width: 480, height: 320))
    }

    /// 只看不控制的时候也能放大，那边什么都收不到。
    func testMagnifyingWorksWithoutControlling() throws {
        let glass = try Glass(isControlling: false)
        glass.mouse(.mouseMoved, at: NSPoint(x: 100, y: 250))
        glass.scroll(100, .began, at: NSPoint(x: 100, y: 250))
        XCTAssertGreaterThan(glass.scale, 1.5)
        XCTAssertTrue(glass.inputs.isEmpty && glass.moves.isEmpty)
    }

    /// 多按了 ⇧ 就不归 PeaceDesk：那边照常收到滚动，这边不放大。
    func testScrollingWithAllFourModifiersBelongsToThatMac() throws {
        let glass = try Glass(), all = Glass.prefix.union(.maskShift)
        glass.scroll(0, .began, holding: all)
        glass.scroll(100, holding: all)
        glass.scroll(0, .ended, holding: all)
        glass.scroll(1, nil, units: .line, holding: all)
        glass.finishMoving()
        XCTAssertEqual(glass.scale, 1)
        XCTAssertEqual(glass.scrolls.map(\.phase), [1, 2, 4, 0])
        glass.scroll(100, holding: Glass.prefix.union(.maskAlphaShift))
        XCTAssertGreaterThan(glass.scale, 1.5, "锁着大写不碍事")
    }

    /// 截获吞掉了修饰键，后面的事件里就没有它们。
    func testThePrefixCountsEvenWhenTheEventsNoLongerCarryIt() throws {
        let glass = try Glass(), keyboard = FakeKeyboard()
        for key in [FakeKeyboard.control, FakeKeyboard.option, FakeKeyboard.command] { glass.screen.flagsChanged(with: NSEvent(cgEvent: keyboard.press(key))!) }
        XCTAssertEqual(glass.prefixes, [true])
        glass.clear()
        glass.scroll(100, .began, holding: [])
        XCTAssertGreaterThan(glass.scale, 1.5)
        XCTAssertTrue(glass.scrolls.isEmpty)
        XCTAssertEqual(glass.prefixes, [false], "全屏时叫出来的胶囊要让开")
        XCTAssertTrue(glass.inputs.isEmpty, "按着的键等手松开再说")
    }

    /// 键盘在同一台的另一个窗口里，⌃⌥⌘ 是在那边按下的：滚鼠标底下的这个照样是放大，不能滚到那台 Mac 上去。
    func testThePrefixHeldInAnotherWindowCountsToo() throws {
        let (front, glass) = try twoWindows(), keyboard = FakeKeyboard()
        for key in [FakeKeyboard.control, FakeKeyboard.option, FakeKeyboard.command] { front.screen.flagsChanged(with: NSEvent(cgEvent: keyboard.press(key))!) }
        front.clear()
        glass.scroll(100, .began, holding: [])
        XCTAssertGreaterThan(glass.scale, 1.5)
        XCTAssertTrue(glass.inputs.isEmpty && glass.moves.isEmpty && front.inputs.isEmpty)
        XCTAssertEqual(front.prefixes, [false])

        // 靠着边挪的时候，鼠标指着的一直在变，那台 Mac 也要知道。
        glass.mouse(.mouseMoved, at: NSPoint(x: 479, y: 160))
        glass.clear()
        glass.finishMoving()
        XCTAssertGreaterThan(glass.moves.count, 10)
        XCTAssertEqual(glass.moves.last?.x, 1)
        XCTAssertTrue(glass.inputs.isEmpty)
    }

    /// 同一台的两个窗口，键盘在前一个里。
    private func twoWindows() throws -> (front: Glass, behind: Glass) {
        let front = try Glass(), behind = try Glass(isControlling: false)
        behind.isFocused = false
        front.screen.siblings = { [screen = behind.screen] in [screen] }
        behind.screen.siblings = { [screen = front.screen] in [screen] }
        return (front, behind)
    }

    /// 键盘收回来了：后面那个窗口里放大着的画面，不能趁鼠标还停在边上接着挪。鼠标再从它上面路过，也不挪。
    func testAWindowBehindStaysStill() throws {
        let (front, glass) = try twoWindows(), edge = NSPoint(x: 479, y: 160)
        glass.magnify(to: 4, at: NSPoint(x: 240, y: 160))
        glass.mouse(.mouseMoved, at: edge)
        XCTAssertNotNil(glass.magnifier.timer)
        front.screen.isControlling = false
        let picture = glass.view.pictureRect
        glass.finishMoving()
        XCTAssertEqual(glass.view.pictureRect, picture)
        glass.mouse(.mouseMoved, at: edge)
        glass.finishMoving()
        XCTAssertEqual(glass.view.pictureRect, picture)
        // 点一下，窗口到了前面，就照平常的来。
        glass.isFocused = true
        glass.mouse(.leftMouseDown, at: edge)
        glass.mouse(.mouseMoved, at: edge)
        glass.finishMoving()
        XCTAssertNotEqual(glass.view.pictureRect, picture)
    }

    /// 手指往上总是放大。「自然滚动」开着时，系统给的数是反的。
    func testFingersUpMagnifiesWhicheverWayThingsScroll() throws {
        for (delta, isNatural) in [(60, false), (-60, true)] as [(Int32, Bool)] {
            let glass = try Glass()
            glass.scroll(delta, .began, isNatural: isNatural)
            XCTAssertEqual(glass.scale, exp(0.3), accuracy: 1e-9)
            glass.scroll(-delta, isNatural: isNatural)
            XCTAssertEqual(glass.scale, 1)
        }
    }

    /// 先松开了按键、手指还在滑：剩下的一段和惯性都留在这边，不能滚到那台 Mac 上去。
    func testLettingGoMidwayLeavesNothingForTheOtherMac() throws {
        let glass = try Glass()
        glass.scroll(0, .began)
        glass.scroll(100)
        let scale = glass.scale
        glass.scroll(50, holding: [])
        glass.scroll(0, .ended, holding: [])
        glass.scroll(80, nil, momentum: .begin, holding: [])
        glass.scroll(60, nil, momentum: .continuous, holding: Glass.prefix)
        glass.scroll(0, nil, momentum: .end, holding: [])
        XCTAssertEqual(glass.scale, scale, "惯性不接着放大")
        XCTAssertTrue(glass.inputs.isEmpty)
        glass.scroll(0, .began, holding: [])
        glass.scroll(-8, holding: [])
        XCTAssertEqual(glass.scrolls.map(\.phase), [1, 2], "下一次滑动照常送过去")
        XCTAssertEqual(glass.scale, scale)
    }

    /// 正滚着那边的页面，半路按下 ⌃⌥⌘：那边的滚动要收尾，不然它以为手指还在上面。
    func testPressingMidwayEndsTheScrollOnTheOtherMac() throws {
        let glass = try Glass()
        glass.scroll(0, .began, holding: [])
        glass.scroll(-8, holding: [])
        glass.scroll(50)
        glass.scroll(50)
        glass.scroll(0, .ended, holding: [])
        XCTAssertEqual(glass.scrolls.map(\.phase), [1, 2, 4])
        XCTAssertEqual(glass.scale, exp(0.5), accuracy: 1e-9)
        // 松手以后还在惯性里的，按下也不放大：手已经不在上面了。
        let next = try Glass()
        next.scroll(-8, .began, holding: [])
        next.scroll(0, .ended, holding: [])
        next.scroll(-6, nil, momentum: .begin, holding: [])
        next.scroll(-3, nil, momentum: .continuous)
        next.scroll(0, nil, momentum: .end)
        XCTAssertEqual(next.scrolls.map(\.momentumPhase), [0, 0, 1, 2, 3])
        XCTAssertEqual(next.scale, 1)
    }

    /// 鼠标滚轮一格就是一大步，要分几十毫秒补上，不能一下跳过去。
    func testTheWheelIsEasedIn() throws {
        let glass = try Glass()
        glass.scroll(1, nil, units: .line, at: NSPoint(x: 0, y: 0))
        XCTAssertEqual(glass.scale, 1, "还没开始动")
        var last = glass.view.pictureRect.width, largest = 0.0
        for place in glass.finishMoving() {
            XCTAssertGreaterThanOrEqual(place.width, last)
            largest = max(largest, place.width - last)
            last = place.width
        }
        XCTAssertEqual(glass.scale, exp(0.1), accuracy: 1e-9)
        XCTAssertLessThan(largest, 480 * 0.105 * 0.45, "没有哪一步跳过一小半")
        XCTAssertEqual(glass.view.pictureRect.minX, 0, "鼠标底下的左下角不动")
        XCTAssertEqual(glass.view.pictureRect.maxY, 320, accuracy: 0.001)
        // 滚得快时一次报十几格。
        glass.scroll(-40, nil, units: .line)
        glass.finishMoving()
        XCTAssertEqual(glass.scale, 1)
        glass.scroll(40, nil, units: .line)
        glass.finishMoving()
        XCTAssertEqual(glass.scale, exp(0.3), accuracy: 1e-9)
        XCTAssertTrue(glass.inputs.isEmpty)
        glass.scroll(1, nil, units: .line, holding: [])
        XCTAssertEqual(glass.scrolls.count, 1, "没按着就照常送过去")
    }

    /// 真的计时器也走得到头，走完就停，不一直占着处理器。
    func testMovementRunsByItselfAndStops() throws {
        let glass = try Glass()
        glass.magnifier.enlarge()
        glass.magnifier.enlarge()
        XCTAssertTrue(eventually(within: 20) { glass.magnifier.timer == nil })
        XCTAssertEqual(glass.scale, 2, accuracy: 1e-9, "菜单里点两下正好一倍")
        XCTAssertEqual(glass.view.pictureRect, CGRect(x: -240, y: -160, width: 960, height: 640), "对着正中")
        glass.magnifier.shrink()
        glass.magnifier.shrink()
        XCTAssertTrue(eventually(within: 20) { glass.magnifier.timer == nil })
        XCTAssertFalse(glass.magnifier.isMagnified)
    }

    // MARK: 往边上挪

    func testTheRestComesIntoViewNearTheEdge() throws {
        let glass = try Glass()
        glass.magnify(to: 3, at: NSPoint(x: 240, y: 160))
        glass.mouse(.mouseMoved, at: NSPoint(x: 240, y: 250))
        XCTAssertNil(glass.magnifier.timer, "离边还远")
        glass.mouse(.mouseMoved, at: NSPoint(x: 479, y: 160))
        glass.clear()
        let places = glass.finishMoving()
        XCTAssertEqual(places.last, CGRect(x: -960, y: -320, width: 1_440, height: 960), "一直到右边，上下不动")
        XCTAssertEqual(places.map(\.minX), places.map(\.minX).sorted(by: >), "一直往一个方向")
        XCTAssertEqual(Double(places.count) / 120, 1.2, accuracy: 0.2, "挪过一个窗口大约一秒")
        // 鼠标没动，它指着的却已经是别的地方，要告诉那台 Mac。
        XCTAssertGreaterThan(glass.moves.count, 50)
        XCTAssertEqual(glass.moves.last?.x, 1, "到头以后就是那块屏的边")
        XCTAssertEqual(glass.moves.map(\.x), glass.moves.map(\.x).sorted())
        // 斜着靠在角上，两个方向一起挪。
        glass.mouse(.mouseMoved, at: NSPoint(x: 0, y: 320))
        XCTAssertEqual(glass.finishMoving().last?.origin, .zero)
        XCTAssertEqual(glass.moves.last?.x, 0)
        XCTAssertEqual(glass.moves.last?.y, 0)
    }

    /// 离边越近挪得越快。只是路过，几乎不动。
    func testPassingByTheEdgeBarelyMoves() throws {
        func moved(at x: CGFloat, seconds: Double) throws -> CGFloat {
            let glass = try Glass()
            glass.magnify(to: 4, at: NSPoint(x: 240, y: 160))
            glass.mouse(.mouseMoved, at: NSPoint(x: x, y: 160))
            let before = glass.view.pictureRect.minX
            for _ in 0..<Int(seconds * 120) { glass.magnifier.step(1 / 120) }
            glass.mouse(.mouseMoved, at: NSPoint(x: 240, y: 160))
            let after = glass.view.pictureRect.minX
            glass.magnifier.step(1)
            XCTAssertEqual(glass.view.pictureRect.minX, after, "离开边就停")
            XCTAssertNil(glass.magnifier.timer)
            return before - after
        }
        XCTAssertLessThan(try moved(at: 479, seconds: 0.06), 5)
        XCTAssertGreaterThan(try moved(at: 479, seconds: 0.6), 150)
        XCTAssertLessThan(try moved(at: 445, seconds: 0.6), 30)
        XCTAssertEqual(try moved(at: 425, seconds: 0.6), 0)
        XCTAssertLessThan(try moved(at: 1, seconds: 0.6), -150)
    }

    /// 按着鼠标拖到了外面，接着挪：选一大段字、拖一个窗口过去时要用。松手、停下控制就不挪了。
    func testDraggingOutsideKeepsMovingUntilTheButtonIsReleased() throws {
        let glass = try Glass()
        glass.magnify(to: 4, at: NSPoint(x: 240, y: 160))
        glass.mouse(.leftMouseDown, at: NSPoint(x: 240, y: 160))
        glass.mouse(.leftMouseDragged, at: NSPoint(x: 700, y: 160))
        let start = glass.view.pictureRect.minX
        for _ in 0..<60 { glass.magnifier.step(1 / 120) }
        let released = glass.view.pictureRect.minX
        XCTAssertLessThan(released, start - 100)
        XCTAssertGreaterThan(glass.moves.count, 40, "拖着的东西跟着走")
        glass.mouse(.leftMouseUp, at: NSPoint(x: 700, y: 160))
        glass.magnifier.step(1)
        XCTAssertEqual(glass.view.pictureRect.minX, released)
        XCTAssertNil(glass.magnifier.timer)

        for stop in [{ glass.screen.isControlling = false }, { glass.rig.post(NSWindow.didResignKeyNotification) }] {
            glass.screen.isControlling = true
            glass.mouse(.mouseMoved, at: NSPoint(x: 1, y: 160))
            glass.magnifier.step(1 / 120)
            XCTAssertNotNil(glass.magnifier.timer)
            stop()
            let stopped = glass.view.pictureRect
            glass.magnifier.step(1)
            XCTAssertEqual(glass.view.pictureRect, stopped, "以后收不到鼠标的移动了，不能一直挪下去")
            XCTAssertNil(glass.magnifier.timer)
        }
    }

    /// 对着边上的一个字放大，鼠标没动就不能把它挪走。
    func testMagnifyingAtTheEdgeDoesNotDriftAway() throws {
        let glass = try Glass(), place = NSPoint(x: 476, y: 160)
        glass.mouse(.mouseMoved, at: place)
        for _ in 0..<20 { glass.scroll(20, at: place) }
        XCTAssertNil(glass.magnifier.timer)
        XCTAssertEqual(Double(try XCTUnwrap(glass.moves.last).x), 476.0 / 480, accuracy: 0.002)
    }

    // MARK: 回到原样

    func testTheShortcutShowsTheWholePictureAgain() throws {
        let glass = try Glass(), keyboard = FakeKeyboard()
        var shortcuts: [PeaceDeskShortcut] = []
        glass.screen.onShortcut = { shortcuts.append($0) }
        glass.magnify(to: 5, at: NSPoint(x: 10, y: 10))
        for event in [FakeKeyboard.control, FakeKeyboard.option, FakeKeyboard.command].map(keyboard.press) { glass.screen.flagsChanged(with: NSEvent(cgEvent: event)!) }
        glass.clear()
        XCTAssertTrue(glass.screen.performKeyEquivalent(with: NSEvent(cgEvent: keyboard.press(0x1D))!))
        XCTAssertEqual(shortcuts, [.showWholePicture])
        XCTAssertTrue(glass.inputs.isEmpty, "0 不能送给那台")

        glass.mouse(.mouseMoved, at: NSPoint(x: 120, y: 80))
        glass.magnifier.showWhole()
        XCTAssertEqual(glass.scale, 1)
        XCTAssertFalse(glass.magnifier.isMagnified)
        XCTAssertEqual(glass.moves.last?.x, 0.25, "鼠标底下换了地方，那边的也要跟着")
        XCTAssertEqual(glass.moves.last?.y, 0.75)
    }

    /// 还差一点没放大到、正往边上挪的时候回去，不能又自己放大起来。
    func testNothingIsLeftOverAfterGoingBack() throws {
        let glass = try Glass()
        glass.magnifier.enlarge()
        glass.magnifier.step(1 / 60)
        XCTAssertTrue(glass.magnifier.isMagnified)
        glass.magnifier.forget()
        glass.finishMoving()
        XCTAssertEqual(glass.scale, 1)
        glass.magnify(to: 4, at: NSPoint(x: 240, y: 160))
        glass.mouse(.mouseMoved, at: NSPoint(x: 479, y: 160))
        glass.magnifier.showWhole()
        glass.finishMoving()
        XCTAssertEqual(glass.view.pictureRect, CGRect(x: 0, y: 0, width: 480, height: 320))
    }

    // MARK: 写着几倍

    func testTheMagnificationIsShownForAMoment() throws {
        let glass = try Glass(), screen = Offscreen(glass.rig.window)
        glass.magnify(to: 2, at: NSPoint(x: 240, y: 160))
        screen.settle()
        XCTAssertTrue(screen.says("200%"), "\(screen.texts)")
        let words = try XCTUnwrap(screen.elements.first { ($0.label + $0.value).contains("200%") }?.frame)
        XCTAssertTrue(words.minX > 380 && words.maxX < 480 && words.minY > 0 && words.maxY < 60, "写在右下角：\(words)")
        glass.magnify(to: 3.456, at: NSPoint(x: 240, y: 160))
        screen.settle()
        XCTAssertTrue(screen.says("346%") && !screen.says("200%"), "\(screen.texts)")
        XCTAssertTrue(glass.screen.hitTest(NSPoint(x: 440, y: 30)) === glass.screen, "点在上面也归画面")
        XCTAssertTrue(screen.wait(upTo: 30) { glass.screen.subviews.count == 1 }, "停手一会儿就整个拿掉")
        glass.magnifier.showWhole()
        screen.settle()
        XCTAssertTrue(screen.says("100%"))
        // 换屏、断线时自己回去的不说。
        XCTAssertTrue(screen.wait(upTo: 30) { glass.screen.subviews.count == 1 })
        glass.view.magnify(by: 2, around: .zero)
        glass.magnifier.forget()
        XCTAssertEqual(glass.screen.subviews.count, 1)
    }

    /// 画面没了还按着滚动、按 ⌃⌥⌘0，不能在黑屏上写「100%」。
    func testNothingHappensWithoutAPicture() throws {
        let glass = try Glass()
        glass.view.clear()
        glass.scroll(100, .began)
        glass.magnifier.pinch(Pinch(1, at: .zero))
        glass.magnifier.showWhole()
        glass.magnifier.enlarge()
        glass.finishMoving()
        XCTAssertEqual(glass.scale, 1)
        XCTAssertFalse(glass.magnifier.isMagnified)
        XCTAssertEqual(glass.screen.subviews.count, 1)
        XCTAssertTrue(glass.scrolls.isEmpty)
    }

    // MARK: 窗口和菜单

    private lazy var model = {
        let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini")
        (model.phase, model.hasPicture, model.displays, model.showing) = (.connected, true, [.sample(1, "内建显示器", isMain: true)], 1)
        return model
    }()

    /// 小窗里点击到不了画面，捏合、滚动和鼠标的移动由盖着它的那一层转交。
    func testAMiniWindowIsMagnifiedByPinching() throws {
        let glass = try Glass(isControlling: false), controller = glass.window(of: model), content = try XCTUnwrap(controller.window?.contentView)
        controller.perform(.toggleMini)
        let middle = NSPoint(x: content.bounds.midX, y: content.bounds.midY), cover = try XCTUnwrap(content.hitTest(middle) as? MiniCover)
        let place = NSPoint(x: 100, y: 80), before = try XCTUnwrap(glass.screen.picturePosition(at: place))
        cover.magnify(with: Pinch(0.5, at: place))
        cover.magnify(with: Pinch(0.5, at: place))
        XCTAssertEqual(glass.scale, 2.25, accuracy: 1e-9)
        let after = try XCTUnwrap(glass.screen.picturePosition(at: place))
        XCTAssertEqual(after.x, before.x, accuracy: 0.002, "手指底下的不动")
        XCTAssertEqual(after.y, before.y, accuracy: 0.002)

        // 鼠标到了边上，其余的部分挪过来；移走就停。
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 80), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
        }
        let start = glass.view.pictureRect.minX
        cover.mouseMoved(with: mouse(.mouseMoved, content.bounds.width - 1))
        for _ in 0..<30 { glass.magnifier.step(1 / 120) }
        let moved = glass.view.pictureRect.minX
        XCTAssertLessThan(moved, start - 10)
        cover.mouseExited(with: mouse(.mouseMoved, content.bounds.width + 20))
        glass.magnifier.step(1)
        XCTAssertEqual(glass.view.pictureRect.minX, moved)
        XCTAssertNil(glass.magnifier.timer)
        XCTAssertTrue(glass.inputs.isEmpty && glass.moves.isEmpty, "小窗只看不动")

        // 回到大窗口，看的还是那里；还能按 ⌃⌥⌘0 回去。
        controller.perform(.toggleMini)
        XCTAssertEqual(glass.scale, 2.25, accuracy: 1e-9)
        controller.perform(.showWholePicture)
        XCTAssertEqual(glass.scale, 1)
        controller.close()
    }

    /// 小窗里按住 ⌃⌥⌘ 滚动也放大，同样要正好三个键。
    func testAMiniWindowIsMagnifiedByScrolling() throws {
        let glass = try Glass(isControlling: false), controller = glass.window(of: model), content = try XCTUnwrap(controller.window?.contentView)
        controller.perform(.toggleMini)
        let cover = try XCTUnwrap(content.hitTest(NSPoint(x: content.bounds.midX, y: content.bounds.midY)) as? MiniCover)
        glass.scroll(100, .began, holding: Glass.prefix.union(.maskShift), on: cover)
        XCTAssertEqual(glass.scale, 1)
        glass.scroll(100, .began, on: cover)
        XCTAssertGreaterThan(glass.scale, 1.5)
        XCTAssertTrue(glass.inputs.isEmpty, "小窗只看不动")
        controller.close()
    }

    /// 捏得再急也不会翻过来。
    func testAWildPinchIsHarmless() throws {
        let glass = try Glass()
        for amount in [-5, -1, 0, 50] as [CGFloat] { glass.magnifier.pinch(Pinch(amount, at: NSPoint(x: 100, y: 100))) }
        XCTAssertEqual(glass.scale, 8)
        XCTAssertFalse(glass.view.pictureRect.isEmpty)
    }

    func testTheMenusOfferMagnifyingAndGoingBack() throws {
        let glass = try Glass(isControlling: false), controller = glass.window(of: model), item = NSMenuItem()
        item.representedObject = PeaceDeskShortcut.showWholePicture
        XCTAssertFalse(controller.validateMenuItem(item), "没放大时变灰")
        func open() -> NSMenu {
            let menu = NSHostingMenu(rootView: DisplayMenu(model: model, window: controller.state))
            menu.update()
            return menu
        }
        func canChoose(in menu: NSMenu) -> [Bool] { menu.items.filter { ["放大画面", "缩小画面", "画面回到原来大小"].contains($0.title) }.map(\.isEnabled) }
        var menu = open()
        XCTAssertEqual(canChoose(in: menu), [true, false, false])
        XCTAssertEqual(menu.item(withTitle: "放大画面")?.badge?.stringValue, "试验", "还没在两台真机上试过")
        XCTAssertFalse(zip(menu.items, menu.items.dropFirst()).contains { $0.isSeparatorItem && $1.isSeparatorItem }, "两条横线叠在一起")
        glass.magnifier.enlarge()
        glass.finishMoving()
        XCTAssertTrue(controller.validateMenuItem(item))
        menu = open()
        XCTAssertEqual(canChoose(in: menu), [true, true, true])
        menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == "画面回到原来大小" }))
        XCTAssertFalse(glass.magnifier.isMagnified)
        XCTAssertFalse(controller.validateMenuItem(item))
        controller.close()
    }
}
