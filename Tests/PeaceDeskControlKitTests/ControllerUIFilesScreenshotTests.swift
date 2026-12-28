import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskShare
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 文件面板的每个状态存一张图，给人看。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
@MainActor final class ControllerUIFilesScreenshotTests: XCTestCase {
    private typealias Item = FilePanelModel.Item
    private typealias Transfer = FilePanelModel.Transfer

    override func setUp() async throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        Offscreen.prepare()
    }

    private func makeSession() -> RemoteSessionModel {
        let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini")
        model.phase = .connected
        model.hasPicture = true
        model.route = ConnectionRoute(kind: .privateNetwork, address: "100.64.0.12")
        model.features = [.sound, .clipboard, .files, .virtualDisplay]
        model.abilities = [.revealsFiles, .storesIntoChosenFolder]
        model.displays = [.sample(1, "内建显示器", isMain: true)]
        model.showing = 1
        model.files.isShown = true
        model.files.roots = ["/Users/demo", "/Volumes"]
        show(["合同/", "照片/", "季度报告.pdf", "录屏.mov", "一份名字特别特别长长到一行放不下的会议纪要最终版修改稿.docx", "清单.txt", "设计稿.sketch"], in: "/Users/demo/Documents", of: model)
        return model
    }

    /// 以斜杠结尾的是文件夹。
    private func show(_ names: [String], in folder: String, of model: RemoteSessionModel) {
        model.files.path = folder
        model.files.parent = folder == "/Users/demo" ? nil : (folder as NSString).deletingLastPathComponent
        model.files.items = names.enumerated().map { index, name in
            let isFolder = name.hasSuffix("/"), name = isFolder ? String(name.dropLast()) : name
            return Item(id: folder + "/" + name, name: name, isFolder: isFolder, bytes: isFolder ? 0 : [4_812_000, 1_284_000_000, 88_000, 900][index % 4], modifiedAt: .now.addingTimeInterval(-3_600 * Double(1 + index * 27)))
        }
    }

    private func showHome(of model: RemoteSessionModel) {
        show(["Applications/", "Desktop/", "Documents/", "Downloads/", "Movies/", "Music/", "Pictures/", "Public/", "code/", "Documents 旧/"], in: "/Users/demo", of: model)
    }

    private let running = Transfer(name: "录屏.mov", direction: .fromHost, doneBytes: 412_000_000, totalBytes: 1_284_000_000, state: .running(bytesPerSecond: 8_620_000), secondsLeft: 101)
    private let yielding = Transfer(name: "一份名字特别特别长长到一行放不下的会议纪要最终版修改稿.docx 等 12 项", direction: .toHost, doneBytes: 120_000_000, totalBytes: 2_800_000_000,
                                    state: .running(bytesPerSecond: 1_250_000), secondsLeft: 2_140, yieldsToPicture: true)
    private let counting = Transfer(name: "照片", direction: .fromHost)
    private let starting = Transfer(name: "设计稿.sketch", direction: .toHost, doneBytes: 3_000_000, totalBytes: 64_000_000, state: .running(bytesPerSecond: 1_000_000))
    private let waiting = Transfer(name: "备份.dmg", direction: .toHost, doneBytes: 220_000_000, totalBytes: 9_800_000_000, state: .waitingToResume)
    private let fetched = Transfer(name: "季度报告.pdf", direction: .fromHost, doneBytes: 4_812_000, totalBytes: 4_812_000, state: .finished, savedIn: NSHomeDirectory() + "/Desktop")
    private let sent = Transfer(name: "报价单.xlsx", direction: .toHost, doneBytes: 88_000, totalBytes: 88_000, state: .finished, savedIn: "/Users/demo/Downloads/PeaceDesk")
    private let sentIntoFolder = Transfer(name: "合同扫描件.pdf", direction: .toHost, doneBytes: 88_000, totalBytes: 88_000, state: .finished,
                                          savedIn: "/Users/demo/Documents/一个名字特别特别长长到一行放不下的文件夹（原片和修过的都在里面）")
    private let partly = Transfer(name: "项目", direction: .toHost, doneBytes: 9_000_000, totalBytes: 9_000_000, state: .finished,
                                  skipped: ["~/项目/node_modules/.bin/tsc：符号链接不传", "~/项目/数据库.sqlite：传输期间内容一直在变"], savedIn: "/Users/demo/Downloads/PeaceDesk")
    private let failed = Transfer(name: "备份.dmg", direction: .toHost, doneBytes: 220_000_000, totalBytes: 9_800_000_000, state: .failed(reason: "磁盘空间不足（还要写入 9.6 GB，可用 3.2 GB，另外要留出 1.1 GB）"))
    private let cancelled = Transfer(name: "旧照片", direction: .fromHost, state: .cancelled)
    private let arriving = Transfer(name: "图片 等 3 项", direction: .toHost, startsOver: true, waitsFor: "图片")
    private let neverCame = Transfer(name: "图片", direction: .toHost, state: .failed(reason: "没能拿到图片"), startsOver: true)
    private let someCame = Transfer(name: "IMG_0412.heic 等 2 项", direction: .toHost, doneBytes: 5_200_000, totalBytes: 5_200_000, state: .finished, skipped: ["图片：原来的应用没有给出来"], savedIn: "/Users/demo/Downloads/PeaceDesk", startsOver: true)
    private let noRoom = Transfer(name: "图片", direction: .toHost, state: .failed(reason: "这台 Mac 的磁盘空间不足"), startsOver: true)
    private let mostCame = Transfer(name: "一张名字特别特别长长到一行放不下的海报最终版修改稿.png 等 4 项", direction: .toHost, doneBytes: 5_200_000, totalBytes: 5_200_000, state: .finished,
                                    skipped: ["图片：这台 Mac 的磁盘空间不足", ".隐藏.png：名字不能用（以点开头的只能存到「下载 → PeaceDesk」）"], savedIn: "/Users/demo/Documents", startsOver: true)
    private let gone = Transfer(name: "发票.pdf", direction: .toHost, doneBytes: 88_000, totalBytes: 88_000, state: .finished, savedIn: "/Users/demo/Downloads/PeaceDesk", revealProblem: "找不到，可能已被移走或改名")

    /// 深浅两张。
    private func panel(_ name: String, width: CGFloat = 320, height: CGFloat = 560, change: (RemoteSessionModel) -> Void = { _ in }, then act: (Offscreen) -> Void = { _ in }) {
        for dark in [false, true] {
            let model = makeSession()
            change(model)
            let screen = Offscreen(FilePanel(model: model), width: width, height: height, dark: dark)
            screen.wait(upTo: 0.3)
            act(screen)
            screen.save("files-\(name)\(dark ? "-dark" : "")")
        }
    }

    func testBrowsing() {
        panel("home") { self.showHome(of: $0) }
        panel("documents")
        panel("chosen", then: { $0.find(NSTableView.self)?.selectRowIndexes([1, 2, 3], byExtendingSelection: false) })
        panel("narrowest", width: 280) { self.show(["一个名字特别特别长长到一行放不下的文件夹（原片和修过的都在里面）/"] + $0.files.items.map(\.name), in: "/Users/demo/Documents/2025 年旅行照片/海边的那几天", of: $0) }
        panel("external-disk") { self.show(["照片/", "备份 2025/", "清单.txt"], in: "/Volumes/备份盘", of: $0) }
    }

    func testFolderStates() {
        panel("empty") { $0.files.items = [] }
        panel("loading") {
            ($0.files.path, $0.files.parent, $0.files.items, $0.files.roots) = ("", nil, [], [])
            $0.files.isLoading = true
        }
        panel("problem") {
            $0.files.items = []
            $0.files.problem = "那台 Mac 的系统没有放行。请在那台 Mac 的「系统设置 → 隐私与安全性 → 文件与文件夹」里允许 PeaceDeskHost 访问"
        }
        panel("disconnected") { $0.phase = .reconnecting(since: .now) }
        panel("too-many") { $0.files.omitted = 95_000 }
        panel("dropping") { $0.files.isReceivingDrop = true }
        panel("dropping-narrowest", width: 280) {
            self.show([], in: "/Users/demo/一个名字特别特别长长到一行放不下的文件夹（原片和修过的都在里面）", of: $0)
            $0.files.isReceivingDrop = true
        }
    }

    func testTransfers() {
        panel("transferring", height: 640) { $0.files.transfers = [self.running, self.yielding, self.counting] }
        panel("transferring-narrowest", width: 280, height: 640) { $0.files.transfers = [self.yielding, self.starting, self.waiting] }
        panel("finished", height: 640) { $0.files.transfers = [self.fetched, self.sent, self.sentIntoFolder] }
        panel("failed", height: 640) { $0.files.transfers = [self.failed, self.gone, self.cancelled] }
        panel("pictures", height: 640) { $0.files.transfers = [self.arriving, self.neverCame, self.someCame] }
        panel("pictures-narrowest", width: 280, height: 640, change: { $0.files.transfers = [self.noRoom, self.mostCame] }) { screen in
            screen.press(String(localized: "跳过了 \(2) 项"))
            screen.wait(upTo: 0.6)
        }
        panel("skipped", width: 280, height: 640, change: { $0.files.transfers = [self.partly] }) { screen in
            screen.press(String(localized: "跳过了 \(2) 项"))
            screen.wait(upTo: 0.6)
        }
    }

    func testInTheWindow() {
        func window(_ name: String, dark: Bool = false, size: NSSize = NSSize(width: 1000, height: 620), change: (RemoteSessionModel) -> Void = { _ in }, then act: (RemoteWindowController) -> Void = { _ in }) {
            let model = makeSession()
            change(model)
            let controller = RemoteWindowController(model: model, screenView: StandInPicture(), noticeLifetime: { _ in .seconds(60) })
            controller.window!.setContentSize(size)
            let screen = Offscreen(controller.window!, dark: dark)
            act(controller)
            screen.save("files-window-\(name)")
            controller.close()
        }
        window("home") { self.showHome(of: $0) }
        window("transferring-dark", dark: true) { $0.files.transfers = [self.running, self.sent] }
        window("smallest-dark", dark: true, size: NSSize(width: 640, height: 420)) { $0.files.transfers = [self.yielding, self.sent] }
        window("smallest-ended", size: NSSize(width: 640, height: 420)) { $0.phase = .ended(.unreachable) }
        func dragging(atX x: CGFloat) -> (RemoteWindowController) -> Void {
            { controller in
                let drag = DragStub([URL(fileURLWithPath: "/tmp/报告.pdf")])
                drag.draggingLocation = NSPoint(x: x, y: 300)
                _ = controller.window!.contentView!.draggingEntered(drag)
                drag.draggingPasteboard.releaseGlobally()
            }
        }
        window("dropping-on-panel", then: dragging(atX: 900))
        // 停在假桌面的左边那个窗口上、它里面的一行上、什么都不是的地方，和还没问到的时候。
        func folder(_ name: String, _ area: CGRect) -> DropDestination { .folder(DropFolder(path: "/Users/demo/Documents" + name, home: "/Users/demo", area: area)) }
        for (name, destination, dark) in [("window", folder("", CGRect(x: 0.08, y: 0.2, width: 0.46, height: 0.6)), false), ("row", folder("/合同 2025", CGRect(x: 0.08, y: 0.5, width: 0.46, height: 0.04)), true),
                                          ("nowhere", .receivingFolder, false), ("asking", .asking, false)] {
            window("dropping-over-\(name)", dark: dark, change: {
                $0.files.isShown = false
                $0.files.dropDestination = destination
            }, then: dragging(atX: 300))
        }
    }
}
