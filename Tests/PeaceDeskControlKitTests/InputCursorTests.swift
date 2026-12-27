import AppKit
import PeaceDeskCore
@testable import PeaceDeskControlKit
import UniformTypeIdentifiers
import XCTest

@MainActor
final class InputCursorTests: XCTestCase {
    /// 没有应用对象时系统光标是空的，一碰就崩。只创建，不激活。
    override func setUp() async throws { _ = NSApplication.shared }

    private func png(width: Int, height: Int, type: UTType = .png) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    private func cursor(_ data: Data, width: Double = 24, height: Double = 32, hotSpotX: Double = 5, hotSpotY: Double = 7) -> NSCursor {
        .remote(.shape(CursorShape(png: data, width: width, height: height, hotSpotX: hotSpotX, hotSpotY: hotSpotY)))
    }

    func testShapesKeepTheirPointSizeAndFullResolution() throws {
        let cursor = cursor(png(width: 48, height: 64))
        XCTAssertEqual(cursor.image.size, NSSize(width: 24, height: 32))
        XCTAssertEqual(cursor.hotSpot, NSPoint(x: 5, y: 7))
        let bitmap = try XCTUnwrap(cursor.image.representations.first)
        XCTAssertEqual([bitmap.pixelsWide, bitmap.pixelsHigh], [48, 64], "2 倍位图不能缩小，否则视网膜屏上发虚")
    }

    func testHiddenAndDrawnInPictureShowNothingHere() throws {
        for state in [CursorState.hidden, .drawnInPicture] {
            let cursor = NSCursor.remote(state)
            let image = try XCTUnwrap(cursor.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            let bitmap = NSBitmapImageRep(cgImage: image)
            for x in 0..<bitmap.pixelsWide { for y in 0..<bitmap.pixelsHigh { XCTAssertEqual(bitmap.colorAt(x: x, y: y)?.alphaComponent, 0) } }
        }
    }

    func testBadShapesFallBackToTheArrow() {
        XCTAssertEqual(NSCursor.remote(nil), .arrow)
        let good = png(width: 48, height: 64)
        XCTAssertNotEqual(cursor(good), .arrow)
        XCTAssertEqual(cursor(Data()), .arrow)
        XCTAssertEqual(cursor(Data([0x89, 0x50, 0x4E, 0x47])), .arrow)
        XCTAssertEqual(cursor(good.prefix(60)), .arrow, "只有个开头")
        XCTAssertEqual(cursor(png(width: 48, height: 64, type: .tiff)), .arrow, "只认 PNG")
        XCTAssertEqual(cursor(png(width: 5000, height: 10)), .arrow, "像素太多")
        XCTAssertEqual(cursor(good + Data(count: 8 << 20)), .arrow, "数据太大")
        for size in [0, -24, 5000, .nan, .infinity] as [Double] {
            XCTAssertEqual(cursor(good, width: size), .arrow)
            XCTAssertEqual(cursor(good, height: size), .arrow)
        }
    }

    func testHotSpotStaysInsideTheImage() {
        let good = png(width: 48, height: 64)
        XCTAssertEqual(cursor(good, hotSpotX: -3, hotSpotY: 999).hotSpot, NSPoint(x: 0, y: 32))
        XCTAssertEqual(cursor(good, hotSpotX: .nan, hotSpotY: .infinity).hotSpot, NSPoint(x: 0, y: 0))
    }

    func testThePictureShowsTheOtherMacsCursorOnlyWhileControlling() {
        let view = RemoteScreenView(picture: NSView(), pictureRect: { CGRect(x: 0, y: 0, width: 100, height: 100) })
        XCTAssertEqual(view.pictureCursor, .arrow)
        view.cursor = .shape(CursorShape(png: png(width: 48, height: 64), width: 24, height: 32, hotSpotX: 0, hotSpotY: 0))
        XCTAssertEqual(view.pictureCursor.image.size, NSSize(width: 24, height: 32))
        view.cursor = nil
        XCTAssertEqual(view.pictureCursor, .arrow)
    }
}
