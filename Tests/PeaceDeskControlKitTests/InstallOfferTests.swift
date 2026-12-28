import Darwin
import PeaceDeskLink
import Synchronization
import XCTest
@testable import PeaceDeskControlKit
@testable import PeaceDeskCore

/// 打开的是下载来的那一份时，先问要不要放进「应用程序」。怎么复制、怎么退回原样，在 SystemHostMoverTests 里。
@MainActor final class InstallOfferTests: XCTestCase {
    private static let image = "/Volumes/PeaceDesk/PeaceDesk.app"

    private func plan(_ path: String = image, isOnReadOnlyVolume: Bool = true, installed: String? = nil, isInstalledIntact: () -> Bool = { true }) -> InstallOffer.Plan {
        InstallOffer.plan(bundlePath: path, isOnReadOnlyVolume: isOnReadOnlyVolume, version: "0.9.2", installedVersion: installed, isInstalledIntact: isInstalledIntact)
    }

    // MARK: 问不问

    /// 装好的，还有人自己放在别处用的，都不去打扰。写代码的人每次编完也是从别处打开的。
    func testOnlyACopyFreshFromTheDownloadIsAskedAbout() {
        for path in ["/Applications/PeaceDesk.app", "/Users/demo/Applications/PeaceDesk.app", "/Users/demo/Downloads/PeaceDesk.app", "/Users/demo/PeaceDesk/build/PeaceDesk.app", "/Volumes/外接盘/PeaceDesk.app"] {
            for installed in [nil, "0.9.1", "0.9.2"] { XCTAssertEqual(plan(path, isOnReadOnlyVolume: false, installed: installed), .start, path) }
        }
        XCTAssertEqual(plan(), .ask(installed: nil), "磁盘映像里的，推出以后就没了")
        // 没在访达里挪过地方就打开，系统会换到一个临时位置运行，看不出原来在哪。
        XCTAssertEqual(plan("/private/var/folders/zz/abc/T/AppTranslocation/0A1B2C3D/d/PeaceDesk.app", isOnReadOnlyVolume: false), .ask(installed: nil))
    }

    /// 装过以后又去点磁盘映像里的那一份，是常有的事。
    func testAnInstalledCopyThatIsAsNewIsOpenedInstead() {
        for installed in ["0.9.2", "0.9.2.0", "0.9.10", "1.0"] { XCTAssertEqual(plan(installed: installed), .openInstalled, installed) }
        for installed in ["0.9.1", "0.9", "看不懂"] { XCTAssertEqual(plan(installed: installed) { XCTFail("旧的反正要换，不用读一遍"); return true }, .ask(installed: installed), installed) }
        XCTAssertEqual(plan(installed: "0.9.2") { false }, .ask(installed: "0.9.2"), "坏了的那一份打不开，要换掉")
    }

    func testTheOneInTheHomeFolderIsReplacedWhereItIs() {
        let shared = "/Applications/PeaceDesk.app", own = NSHomeDirectory() + shared
        for (there, place) in [([], shared), ([shared], shared), ([own], own), ([shared, own], shared)] {
            XCTAssertEqual(InstallOffer.place { there.contains($0.path) }.path, place, "\(there)")
        }
    }

    // MARK: 问了以后

    private struct Refusal: LocalizedError { var errorDescription: String? { "不行。" } }
    private struct Question: Equatable { var title: String, detail: String, buttons: [String] }

    /// 从头到尾走一遍：真的复制，只是在临时文件夹里。
    private final class Launch {
        var asked: [Question] = []
        /// 弹出最后那一句之前，打开过几次「应用程序」里的那一份。
        var openedBeforeLastQuestion = 0
        var startsThisCopy = true
        /// 「应用程序」里最后是哪一版。
        var installed: String?
        var opened: [String?] = []
    }

    private func launch(_ plan: InstallOffer.Plan, old: String? = nil, answer: Int = 0, isOldOpen: Bool = false, stop: @escaping @Sendable () throws -> Void = {}, open: @escaping @Sendable () throws -> Void = {}) async throws -> Launch {
        let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-install-\(UUID().uuidString)"), launch = Launch(), opened = Mutex<[String?]>([])
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "Image/PeaceDesk.app"), installed = folder.appending(path: "Applications/PeaceDesk.app")
        try FileManager.default.createDirectory(at: installed.deletingLastPathComponent(), withIntermediateDirectories: true)
        for (version, app) in [("0.9.2", source), (old, installed)] {
            guard let version else { continue }
            try FileManager.default.createDirectory(at: app.appending(path: "Contents"), withIntermediateDirectories: true)
            try (["CFBundleShortVersionString": version] as NSDictionary).write(to: app.appending(path: "Contents/Info.plist"))
        }
        var mover = AppMover(to: installed, reopensOld: false, stop: stop) {
            opened.withLock { $0.append((NSDictionary(contentsOf: installed.appending(path: "Contents/Info.plist"))?["CFBundleShortVersionString"] as? String)) }
            try open()
        }
        mover.source = source
        mover.isIntact = { _ in true }
        mover.makeStagingFolder = {
            let staging = folder.appending(path: "Staging")
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            return staging
        }
        mover.trash = { try FileManager.default.moveItem(at: $0, to: folder.appending(path: "Trash.app")) }
        launch.startsThisCopy = await InstallOffer(plan: plan, mover: mover, version: "0.9.2", isInstalledOpen: { isOldOpen }) { title, detail, buttons in
            launch.asked.append(Question(title: title, detail: detail, buttons: buttons))
            launch.openedBeforeLastQuestion = opened.withLock { $0.count }
            return launch.asked.count == 1 ? answer : 0
        }.startsThisCopy()
        (launch.installed, launch.opened) = (mover.installedVersion, opened.withLock { $0 })
        return launch
    }

    func testItIsPutInPlaceAndOpenedFromThere() async throws {
        var launch = try await launch(.ask(installed: nil))
        XCTAssertEqual(launch.asked, [Question(title: "把 PeaceDesk 放进「应用程序」吗？", detail: "放好以后，用聚焦搜索就能找到它。现在打开的是下载来的那一份，还没有装。", buttons: ["移到「应用程序」并重新打开", "先不移"])])
        XCTAssertFalse(launch.startsThisCopy, "两份一起开着会抢同一份名单")
        XCTAssertEqual(launch.installed, "0.9.2")
        XCTAssertEqual(launch.opened, ["0.9.2"])

        launch = try await self.launch(.ask(installed: "0.9.1"), old: "0.9.1")
        XCTAssertEqual(launch.asked, [Question(title: "换成新的 PeaceDesk 吗？", detail: "「应用程序」里现在是 0.9.1 版，会换成 0.9.2 版。旧的放进废纸篓。", buttons: ["移到「应用程序」并重新打开", "先不换"])])
        XCTAssertFalse(launch.startsThisCopy)
        XCTAssertEqual(launch.installed, "0.9.2")
    }

    /// 只想先看一眼的人，不装也能用。
    func testSayingNoStartsTheDownloadedCopy() async throws {
        for old in [nil, "0.9.1"] {
            let launch = try await launch(.ask(installed: old), old: old, answer: 1)
            XCTAssertTrue(launch.startsThisCopy)
            XCTAssertEqual(launch.asked.count, 1)
            XCTAssertEqual(launch.installed, old, "什么都没动")
            XCTAssertEqual(launch.opened, [])
        }
    }

    /// 两份一起开着会抢同一份名单，后连上的还会把正连着的顶掉。
    func testSayingNoGoesBackToTheOldCopyIfItIsOpen() async throws {
        let launch = try await launch(.ask(installed: "0.9.1"), old: "0.9.1", answer: 1, isOldOpen: true)
        XCTAssertFalse(launch.startsThisCopy)
        XCTAssertEqual(launch.asked.count, 1)
        XCTAssertEqual(launch.installed, "0.9.1", "什么都没动")
        XCTAssertEqual(launch.opened, ["0.9.1"], "带回前面")
    }

    func testAFailureSaysWhyAndStillStarts() async throws {
        let launch = try await launch(.ask(installed: nil), open: { throw Refusal() })
        XCTAssertTrue(launch.startsThisCopy, "没放成也要能用")
        XCTAssertEqual(launch.asked.last, Question(title: "没能把 PeaceDesk 放进「应用程序」", detail: "不行。\n也可以自己动手：退出 PeaceDesk，把它拖进「应用程序」，再从那里打开。", buttons: ["好"]))
        XCTAssertNil(launch.installed)
    }

    /// 换不成就接着用旧的。两份一起开着会抢同一份名单，后连上的还会把正连着的顶掉。
    func testAFailureGoesBackToTheOldCopy() async throws {
        let refuse: @Sendable () throws -> Void = { throw POSIXError(.EPERM) }
        var launch = try await launch(.ask(installed: "0.9.1"), old: "0.9.1", stop: refuse)
        XCTAssertFalse(launch.startsThisCopy)
        XCTAssertEqual(launch.asked.last?.detail, "系统不让 PeaceDesk 换掉「应用程序」里的旧版。到「系统设置 → 隐私与安全性 → App 管理」里允许它，再试一次。\n也可以自己动手：退出 PeaceDesk，把它拖进「应用程序」，再从那里打开。")
        XCTAssertEqual(launch.openedBeforeLastQuestion, 0, "先说原因。旧的一打开就到了最前面，会把这句话盖住")
        XCTAssertEqual(launch.installed, "0.9.1")
        XCTAssertEqual(launch.opened, ["0.9.1"])

        launch = try await self.launch(.ask(installed: "0.9.1"), old: "0.9.1", stop: refuse, open: refuse)
        XCTAssertTrue(launch.startsThisCopy, "旧的也打不开，至少这一份能用")
        XCTAssertEqual(launch.asked.count, 2)
    }

    /// 旧的那一份在传文件，人选了接着传。这一份要是照常启动，连上去会把正在传的顶掉。
    func testTheOldCopyIsLeftAloneWhenItWillNotQuit() async throws {
        let launch = try await launch(.ask(installed: "0.9.1"), old: "0.9.1", stop: { throw InstallOffer.StillOpen() })
        XCTAssertFalse(launch.startsThisCopy)
        XCTAssertEqual(launch.asked.last, Question(title: "没能把 PeaceDesk 放进「应用程序」", detail: "「应用程序」里的 PeaceDesk 还开着。先退出它，再打开新的这一份。", buttons: ["好"]))
        XCTAssertEqual(launch.installed, "0.9.1")
        XCTAssertEqual(launch.opened, ["0.9.1"], "带回前面")
    }

    func testTheInstalledCopyIsOpenedWithoutAsking() async throws {
        var launch = try await launch(.openInstalled, old: "1.0")
        XCTAssertFalse(launch.startsThisCopy)
        XCTAssertEqual(launch.asked, [])
        XCTAssertEqual(launch.opened, ["1.0"])
        launch = try await self.launch(.openInstalled, old: "1.0", open: { throw Refusal() })
        XCTAssertTrue(launch.startsThisCopy, "那一份打不开，至少这一份能用")
        launch = try await self.launch(.start)
        XCTAssertTrue(launch.startsThisCopy)
        XCTAssertEqual(launch.opened, [])
    }

    // MARK: 等那一份退出

    func testItWaitsUntilTheOldCopyIsGone() async throws {
        let left = Mutex(3)
        try await InstallOffer.waitUntilGone(patience: .seconds(20), pause: .milliseconds(1)) { left.withLock { $0 -= 1; return $0 > 0 } }
        XCTAssertEqual(left.withLock { $0 }, 0)
        do {
            try await InstallOffer.waitUntilGone(patience: .milliseconds(20), pause: .milliseconds(1)) { true }
            XCTFail("还开着，不能去换")
        } catch { XCTAssertTrue(error is InstallOffer.StillOpen) }
    }
}
