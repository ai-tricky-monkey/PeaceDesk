import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskShare
import PeaceDeskTestKit
import ImageIO
import IOKit.pwr_mgt
import UniformTypeIdentifiers
import XCTest
@testable import PeaceDeskControlKit

/// 从浏览器、「照片」里拖图片过去。别的应用什么时候给、给不给得出来，都由测试说了算；被控端在 127.0.0.1 上，收下来的放在自己的临时文件夹里。
@MainActor final class DraggedPicturesTests: XCTestCase {
    /// 别的应用答应给的一个文件。真的那种只有正在拖的时候才给得出来。
    private final class Promise: NSFilePromiseReceiver {
        private let name: String, type: UTType
        private(set) var folder: URL?
        private var answer: (@Sendable (URL, (any Error)?) -> Void)?

        init(_ name: String, _ type: UTType = .jpeg) {
            (self.name, self.type) = (name, type)
            super.init()
        }
        required init?(pasteboardPropertyList propertyList: Any, ofType type: NSPasteboard.PasteboardType) { nil }

        override var fileTypes: [String] { [type.identifier] }
        override var fileNames: [String] { [] }

        override func receivePromisedFiles(atDestination destinationDir: URL, options: [AnyHashable: Any] = [:], operationQueue: OperationQueue, reader: @escaping (URL, (any Error)?) -> Void) {
            nonisolated(unsafe) let reader = reader
            folder = destinationDir
            answer = { file, problem in operationQueue.addOperation { reader(file, problem) } }
        }

        /// 写好了，说一声。文件夹已经没有了就写不进去，和真的一样报错。
        func deliver() throws {
            let file = try XCTUnwrap(folder).appending(path: name)
            do {
                try Data(name.utf8).write(to: file)
                answer?(file, nil)
            } catch { answer?(file, error) }
        }

        func fail(_ problem: any Error = CocoaError(.userCancelled)) throws { answer?(try XCTUnwrap(folder).appending(path: name), problem) }
    }

    @MainActor private struct Rig {
        let desktop: RemoteDesktop, home: URL, local: StandInDevices
        var files: FilePanelModel { desktop.model.files }
        var transfer: FilePanelModel.Transfer? { files.transfers.first }
        /// 这台 Mac 上还留着几批没删掉的。
        var leftovers: [String] { (try? FileManager.default.contentsOfDirectory(atPath: local.folder.appending(path: "DraggedPictures").path)) ?? [] }
        func arrived(in folder: String = "Downloads/PeaceDesk") -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: home.path + "/" + folder)) ?? []).sorted() }
    }

    private var stops: [() async -> Void] = []

    override func setUp() async throws { Offscreen.prepare() }

    override func tearDown() async throws {
        for stop in stops.reversed() { await stop() }
        stops = []
    }

    /// 那台 Mac 的画面左半边是「文稿」文件夹，右半边什么都不是。
    private func start() async throws -> Rig {
        let home = FileManager.default.temporaryDirectory.appending(path: "peacedesk-home-\(UUID().uuidString)"), documents = home.appending(path: "文稿")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let server = FileServer(roots: [home], dropFolder: home.appending(path: "Downloads/PeaceDesk"), folderUnderPointer: { $0.x < 0.5 ? (documents, CGRect(x: 0, y: 0, width: 0.5, height: 1)) : nil },
                                reveal: { _ in })
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine(), local = StandInDevices()
        machine.arrange { $0.serveFiles = { await server.serve($0) } }
        let host = try await LoopbackHost.start(trusting: [me], machine: machine), network = try TestNetwork(to: host, as: me)
        let desktop = try RemoteDesktop(host: SavedHost(peer: host.peer), path: network.path, devices: local.devices, onAction: { _ in }, onPhase: { _ in })
        stops.append {
            await desktop.close()
            network.stop()
            await host.stop()
            local.remove()
            try? FileManager.default.removeItem(at: home)
        }
        desktop.session.start()
        await expect("连上") { desktop.model.phase == .connected }
        return Rig(desktop: desktop, home: home, local: local)
    }

    /// 等的时候说得出在等什么，到齐了一起送，这台 Mac 上不留。
    func testPromisedPicturesAreCollectedThenSent() async throws {
        let rig = try await start(), promises = [Promise("猫.jpeg"), Promise("狗.jpeg")]
        rig.files.perform(.sendPictures(DraggedPictures(promises: promises)))
        XCTAssertEqual(rig.transfer?.name, "图片 等 2 项")
        XCTAssertEqual(rig.transfer?.waitsFor, "图片")
        XCTAssertEqual(rig.files.progress, 0, "工具栏上看得到")
        XCTAssertEqual(promises[0].folder, promises[1].folder, "系统要求一次拖动的都放进同一个文件夹")
        try promises[1].deliver()
        await pause(50)
        XCTAssertEqual(rig.transfer?.waitsFor, "图片")
        XCTAssertEqual(rig.arrived(), [])
        try promises[0].deliver()
        await expect("存好了") { rig.transfer?.state == .finished }
        XCTAssertEqual(rig.transfer?.name, "狗.jpeg 等 2 项")
        XCTAssertNil(rig.transfer?.waitsFor)
        XCTAssertEqual(rig.transfer?.skipped, [])
        XCTAssertEqual(rig.arrived(), ["狗.jpeg", "猫.jpeg"])
        XCTAssertEqual(try String(contentsOf: rig.home.appending(path: "Downloads/PeaceDesk/猫.jpeg"), encoding: .utf8), "猫.jpeg")
        XCTAssertFalse(rig.files.isShown, "传成了不打扰人")
        await expect("临时的删掉了") { rig.leftovers.isEmpty }
    }

    func testPicturesGoWhereTheyAreDropped() async throws {
        let rig = try await start(), onPicture = Promise("画面.png", .png), onPanel = Promise("面板.png", .png)
        rig.files.perform(.sendPictures(DraggedPictures(promises: [onPicture]), at: DropPoint(x: 0.2, y: 0.5)))
        try onPicture.deliver()
        await expect("存进鼠标底下的文件夹") { rig.arrived(in: "文稿") == ["画面.png"] }
        rig.files.perform(.sendPictures(DraggedPictures(promises: [onPanel]), into: rig.home.path + "/文稿"))
        try onPanel.deliver()
        await expect("存进面板开着的文件夹") { rig.arrived(in: "文稿") == ["画面.png", "面板.png"] }
    }

    // MARK: 等

    /// 「照片」要先从 iCloud 下载原件，一段视频十几分钟也有可能；合上盖子又要停一阵。那个应用还开着就一直等，人不想等了可以点取消。
    func testPicturesAreWaitedForAsLongAsTheyTake() async throws {
        let rig = try await start(), quick = Promise("快的.png", .png), slow = Promise("慢的.png", .png)
        rig.desktop.files.patienceForPictures = .milliseconds(50)
        rig.files.perform(.sendPictures(DraggedPictures(promises: [quick, slow])))
        try quick.deliver()
        await pause(200)
        XCTAssertEqual(rig.transfer?.waitsFor, "图片", "还在等")
        XCTAssertEqual(rig.transfer?.state, .running(bytesPerSecond: 0))
        try slow.deliver()
        await expect("传完了") { rig.transfer?.hasEnded == true }
        XCTAssertEqual(rig.transfer?.state, .finished)
        XCTAssertEqual(rig.transfer?.skipped, [])
        XCTAssertEqual(rig.arrived(), ["快的.png", "慢的.png"])
    }

    /// 一个随时可以让它退出的进程，当作给图片的那个应用。这边没了它自己也会退出。
    private func startApp() throws -> Process {
        let app = Process()
        app.executableURL = URL(filePath: "/bin/cat")
        app.standardInput = Pipe()
        try app.run()
        stops.append { app.terminate() }
        return app
    }

    /// 给图片的应用退出了，再也不会有回音，不能让人干等。到了的照样送。
    func testWaitingEndsOnceTheAppGivingThePicturesHasQuit() async throws {
        let rig = try await start(), app = try startApp(), came = Promise("来了的.png", .png), silent = Promise("没来的.png", .png)
        rig.desktop.files.patienceForPictures = .milliseconds(50)
        rig.files.perform(.sendPictures(DraggedPictures(promises: [came, silent], giver: app.processIdentifier)))
        try came.deliver()
        await pause(200)
        XCTAssertEqual(rig.transfer?.waitsFor, "图片", "它还开着，就接着等")
        app.terminate()
        await expect("不等了") { rig.transfer?.hasEnded == true }
        XCTAssertEqual(rig.transfer?.state, .finished)
        XCTAssertEqual(rig.transfer?.skipped, ["图片：原来的应用没有给出来"])
        XCTAssertEqual(rig.arrived(), ["来了的.png"])

        rig.files.perform(.sendPictures(DraggedPictures(promises: [Promise("合同.pdf", .pdf)], giver: app.processIdentifier)))
        XCTAssertEqual(rig.transfer?.waitsFor, "文件", "邮件附件不一定是图片")
        await expect("松手时已经退出的也一样") { rig.transfer?.state == .failed(reason: "没能拿到文件") }
        await expect("临时的删掉了") { rig.leftovers.isEmpty }
    }

    /// 等的时候人多半走开了，这台 Mac 自己睡着就下载不下来。送完、取消以后不再拦着。
    func testThisMacStaysAwakeWhileWaiting() async throws {
        let rig = try await start(), picture = Promise("图片.png", .png)
        await expect("还没有谁拦着") { !keepsThisMacAwake }
        rig.files.perform(.sendPictures(DraggedPictures(promises: [picture])))
        await expect("不让它自己睡着") { keepsThisMacAwake }
        try picture.deliver()
        await expect("传完了") { rig.transfer?.state == .finished }
        await expect("可以睡了") { !keepsThisMacAwake }

        rig.files.perform(.sendPictures(DraggedPictures(promises: [Promise("又一张.png", .png)])))
        await expect("又不让它睡") { keepsThisMacAwake }
        rig.files.perform(.cancel(try XCTUnwrap(rig.transfer).id))
        await expect("取消了就可以睡了") { !keepsThisMacAwake }
    }

    /// 这个进程正不正拦着系统自己睡着。只是去看一眼。
    private var keepsThisMacAwake: Bool {
        var all: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&all) == kIOReturnSuccess, let mine = (all?.takeRetainedValue() as? [NSNumber: [[String: Any]]])?[NSNumber(value: getpid())] else { return false }
        return mine.contains { $0[kIOPMAssertionTypeKey] as? String == kIOPMAssertionTypePreventUserIdleSystemSleep }
    }

    // MARK: 没拿到、没传成

    /// 给不出来要说一句。
    func testPicturesThatNeverComeAreReported() async throws {
        let rig = try await start(), broken = Promise("坏的.png", .png)
        rig.files.perform(.sendPictures(DraggedPictures(promises: [broken])))
        try broken.fail()
        await expect("说一句") { rig.transfer?.state == .failed(reason: "没能拿到图片") }
        XCTAssertTrue(rig.files.isShown)
        await expect("临时的删掉了") { rig.leftovers.isEmpty }
        XCTAssertEqual(rig.arrived(), [])
    }

    func testTheOnesThatDidComeAreStillSent() async throws {
        let rig = try await start(), good = Promise("好的.png", .png), broken = Promise("坏的.png", .png)
        rig.files.perform(.sendPictures(DraggedPictures(promises: [good, broken])))
        try good.deliver()
        try broken.fail()
        await expect("传完了") { rig.transfer?.state == .finished }
        XCTAssertEqual(rig.arrived(), ["好的.png"])
        XCTAssertEqual(rig.transfer?.skipped, ["图片：原来的应用没有给出来"])
        XCTAssertTrue(rig.files.isShown, "少了一张，要让人看到")
    }

    /// 这台 Mac 放不下了要照实说，不然人以为是原来的应用的毛病，一遍遍重拖。
    func testAFullDiskIsNamedAsTheReason() async throws {
        let rig = try await start(), wrapped = NSError(domain: "别的应用自己的说法", code: 1, userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC)])
        for problem in [CocoaError(.fileWriteOutOfSpace), POSIXError(.ENOSPC), wrapped] as [any Error] {
            let picture = Promise("图片.png", .png)
            rig.files.perform(.sendPictures(DraggedPictures(promises: [picture])))
            try picture.fail(problem)
            await expect("说清楚原因") { rig.transfer?.hasEnded == true }
            XCTAssertEqual(rig.transfer?.state, .failed(reason: "这台 Mac 的磁盘空间不足"), "\(problem)")
        }

        let small = Promise("小的.png", .png), large = Promise("大的.png", .png), unwanted = Promise("那边取消了的.png", .png)
        rig.files.perform(.sendPictures(DraggedPictures(promises: [small, large, unwanted])))
        try small.deliver()
        try large.fail(CocoaError(.fileWriteOutOfSpace))
        try unwanted.fail()
        await expect("传完了") { rig.transfer?.state == .finished }
        XCTAssertEqual(rig.transfer?.skipped.sorted(), ["图片：原来的应用没有给出来", "图片：这台 Mac 的磁盘空间不足"])
    }

    /// 临时放图片的地方都建不出来，也是同一句，不说那个人没见过的文件夹。
    func testAFolderThatCannotBeMadeIsNotMentioned() async throws {
        let rig = try await start()
        try FileManager.default.createDirectory(at: rig.local.folder, withIntermediateDirectories: true)
        for name in ["Clipboard", "DraggedPictures"] { try Data().write(to: rig.local.folder.appending(path: name)) }
        rig.files.perform(.sendPictures(DraggedPictures(promises: [Promise("图片.png", .png)])))
        await expect("说一句") { rig.transfer?.hasEnded == true }
        XCTAssertEqual(rig.transfer?.state, .failed(reason: "没能拿到图片"))
    }

    /// 那边不收其中一项时，要说清楚是哪一项、为什么。临时放在哪人没见过，那时也已经删掉了。
    func testARefusedPictureIsNamedWithoutItsTemporaryFolder() async throws {
        let rig = try await start(), good = Promise("好的.png", .png), hidden = Promise(".隐藏.png", .png)
        rig.files.perform(.sendPictures(DraggedPictures(promises: [good, hidden]), into: rig.home.path + "/文稿"))
        try good.deliver()
        try hidden.deliver()
        await expect("传完了") { rig.transfer?.state == .finished }
        XCTAssertEqual(rig.arrived(in: "文稿"), ["好的.png"])
        XCTAssertEqual(rig.transfer?.skipped, [".隐藏.png：名字不能用（以点开头的只能存到「下载 → PeaceDesk」）"])
    }

    // MARK: 停下

    /// 取消以后不再等。那个应用不知道，照样会写完，也不能留在这台 Mac 上。
    func testCancellingLeavesNothingBehind() async throws {
        let rig = try await start(), early = Promise("早.png", .png), late = Promise("晚.png", .png)
        rig.files.perform(.sendPictures(DraggedPictures(promises: [early, late])))
        try early.deliver()
        await expect("收下一个了") { rig.leftovers.count == 1 }
        rig.files.perform(.cancel(try XCTUnwrap(rig.transfer).id))
        XCTAssertEqual(rig.transfer?.state, .cancelled)
        await expect("临时的删掉了") { rig.leftovers.isEmpty }
        // 有的应用会自己把文件夹建回来。
        try FileManager.default.createDirectory(at: try XCTUnwrap(late.folder), withIntermediateDirectories: true)
        try late.deliver()
        await expect("迟到的也删掉") { rig.leftovers.isEmpty }
        XCTAssertEqual(rig.arrived(), [])

        // 关窗口也一样。
        rig.files.perform(.sendPictures(DraggedPictures(promises: [Promise("又一个.png", .png)])))
        XCTAssertEqual(rig.leftovers.count, 1)
        await rig.desktop.close()
        await expect("关了窗口也不留") { rig.leftovers.isEmpty }
    }

    // MARK: 只带着图片数据的

    private func image(_ type: UTType, width: [Int]) throws -> Data {
        let data = NSMutableData(), file = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, width.count, nil))
        for width in width {
            let canvas = try XCTUnwrap(CGContext(data: nil, width: width, height: 10, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            canvas.setFillColor(red: 1, green: 0.5, blue: 0, alpha: 1)
            canvas.fill(CGRect(x: 0, y: 0, width: width, height: 10))
            CGImageDestinationAddImage(file, try XCTUnwrap(canvas.makeImage()), nil)
        }
        XCTAssertTrue(CGImageDestinationFinalize(file))
        return data as Data
    }

    private func pasteboard(_ items: [[NSPasteboard.PasteboardType: Data]]) -> NSPasteboard {
        let pasteboard = NSPasteboard.withUniqueName()
        addTeardownBlock { [name = pasteboard.name] in NSPasteboard(name: name).releaseGlobally() }
        pasteboard.writeObjects(items.map { types in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: type) }
            return item
        })
        return pasteboard
    }

    /// 没有名字的叫「图片」，几张也不重名。原来是什么格式就存成什么，应用临时转的 TIFF 存成 PNG。
    func testPictureDataBecomesFiles() async throws {
        let rig = try await start(), jpeg = try image(.jpeg, width: [30])
        let pasteboard = pasteboard([[.init(UTType.jpeg.identifier): jpeg, .tiff: try image(.tiff, width: [15])], [.tiff: try image(.tiff, width: [20, 40])]])
        rig.files.perform(.sendPictures(try XCTUnwrap(DraggedPictures(on: pasteboard))))
        await expect("存好了") { rig.transfer?.state == .finished }
        let names = rig.arrived(), folder = rig.home.appending(path: "Downloads/PeaceDesk")
        XCTAssertEqual(names, ["图片 2.png", "图片.jpeg"])
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: "图片.jpeg")), jpeg)
        let png = try XCTUnwrap(CGImageSourceCreateWithURL(folder.appending(path: "图片 2.png") as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(png) as String?, UTType.png.identifier)
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(png, 0, nil)?.width, 40, "有大小两份时取大的")
        await expect("临时的删掉了") { rig.leftovers.isEmpty }
    }

    /// 拖文字、拖网址不收，哪怕应用顺手附了一张图。
    func testOnlyPicturesAreTaken() throws {
        let tiff = try image(.tiff, width: [10]), address = NSPasteboard.PasteboardType(UTType.url.identifier), text = Data("文字".utf8), link = Data("https://example.com/a.png".utf8)
        XCTAssertNotNil(DraggedPictures(on: pasteboard([[.tiff: tiff]])))
        XCTAssertNotNil(DraggedPictures(on: pasteboard([[.tiff: tiff, address: link]])), "网页上的图片也带着网址")
        for (why, items) in [("文字", [[.string: text]]), ("附了图的文字", [[.string: text, .tiff: tiff]]), ("网址", [[address: link]]), ("空的", [])] as [(String, [[NSPasteboard.PasteboardType: Data]])] {
            XCTAssertFalse(DraggedPictures.areOn(pasteboard(items)), why)
            XCTAssertNil(DraggedPictures(on: pasteboard(items)), why)
        }
    }
}
