import Darwin
import Synchronization
import XCTest
@testable import PeaceDeskCore
@testable import PeaceDeskHostKit

/// 把自己移到「应用程序」：任何一步没成，那里都得和原来一样，旧的还照常开着。
///
/// 真的复制、对换，只是都在临时文件夹里。停下和打开应用是替身。
final class SystemHostMoverTests: SystemTestCase {
    private struct Refusal: LocalizedError { var errorDescription: String? { "不行" } }

    /// 一台只有几个文件夹的 Mac。
    private final class Mac: Sendable {
        let folder: URL
        private let log = Mutex<[String]>([])

        init(_ folder: URL) { self.folder = folder }

        var source: URL { folder.appending(path: "Downloads/PeaceDeskHost.app") }
        var installed: URL { folder.appending(path: "Applications/PeaceDeskHost.app") }
        var staging: URL { folder.appending(path: "Staging") }
        var trash: URL { folder.appending(path: "Trash") }
        var calls: [String] { log.withLock { $0 } }

        /// 一份假的应用，只有版本号是真的。
        func put(_ version: String, at url: URL) throws {
            try FileManager.default.createDirectory(at: url.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
            try (["CFBundleShortVersionString": version] as NSDictionary).write(to: url.appending(path: "Contents/Info.plist"))
            try Data(version.utf8).write(to: url.appending(path: "Contents/MacOS/PeaceDeskHost"))
        }

        func version(at url: URL) -> String? { try? String(contentsOf: url.appending(path: "Contents/MacOS/PeaceDeskHost"), encoding: .utf8) }

        func mover(isIntact: Bool = true, canTrash: Bool = true, stop: @escaping @Sendable () throws -> Void = {}, open: @escaping @Sendable (_ version: String?) throws -> Void = { _ in }) -> AppMover {
            AppMover(source: source, destination: installed,
                      makeStagingFolder: { [self] in
                          try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                          return staging
                      },
                      isIntact: { _ in isIntact },
                      stop: { [self] in
                          log.withLock { $0.append("停") }
                          try stop()
                      },
                      open: { [self] in
                          let version = version(at: installed)
                          log.withLock { $0.append("开 \(version ?? "没有")") }
                          try open(version)
                      },
                      trash: { [self] in
                          guard canTrash else { throw Refusal() }
                          try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
                          try FileManager.default.moveItem(at: $0, to: trash.appending(path: "PeaceDeskHost.app"))
                      })
        }
    }

    /// - Parameter old: 「应用程序」里已经有的那一份。
    private func makeMac(old: String? = nil) throws -> Mac {
        let mac = Mac(temporaryDirectory())
        try FileManager.default.createDirectory(at: mac.installed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try mac.put("1.2", at: mac.source)
        if let old { try mac.put(old, at: mac.installed) }
        return mac
    }

    private func failure(_ mover: AppMover, line: UInt = #line) async -> String {
        do {
            try await mover.move()
            XCTFail("应该移不成", line: line)
            return ""
        } catch { return error.localizedDescription }
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    // MARK: 移成了

    func testTheFirstCopyIsPutInPlaceAndOpened() async throws {
        let mac = try makeMac(), mover = mac.mover()
        XCTAssertNil(mover.installedVersion)
        try await mover.move()
        XCTAssertEqual(mac.version(at: mac.installed), "1.2")
        XCTAssertEqual(mac.calls, ["停", "开 1.2"])
        XCTAssertFalse(exists(mac.staging), "不留下暂存的东西")
        XCTAssertTrue(exists(mac.source), "「下载」里的那一份不动")
    }

    func testTheOldCopyGoesToTheTrash() async throws {
        let mac = try makeMac(old: "1.1"), mover = mac.mover()
        XCTAssertEqual(mover.installedVersion, "1.1")
        try await mover.move()
        XCTAssertEqual(mac.version(at: mac.installed), "1.2")
        XCTAssertEqual(mac.version(at: mac.trash.appending(path: "PeaceDeskHost.app")), "1.1")
        XCTAssertEqual(mac.calls, ["停", "开 1.2"], "先停下旧的再换")
        XCTAssertFalse(exists(mac.staging))
    }

    /// 废纸篓用不了时，宁可留在暂存的地方，也不直接删。
    func testTheOldCopyIsNeverDeleted() async throws {
        let mac = try makeMac(old: "1.1")
        try await mac.mover(canTrash: false).move()
        XCTAssertEqual(mac.version(at: mac.installed), "1.2")
        XCTAssertEqual(mac.version(at: mac.staging.appending(path: "PeaceDeskHost.app")), "1.1")
    }

    /// 从网上下载的应用带着隔离标记，系统会从一个临时位置运行它，授权也就记错了地方。
    func testQuarantineIsLiftedOnlyFromTheNewCopy() async throws {
        let mac = try makeMac(), inside = "Contents/MacOS/PeaceDeskHost"
        try FileManager.default.createSymbolicLink(atPath: mac.source.appending(path: "Contents/link").path, withDestinationPath: "/nonexistent")
        for file in [mac.source, mac.source.appending(path: inside)] {
            XCTAssertEqual(setxattr(file.path, "com.apple.quarantine", "0081;0;Safari;", 14, 0, XATTR_NOFOLLOW), 0)
        }
        try await mac.mover().move()
        for file in [mac.installed, mac.installed.appending(path: inside)] { XCTAssertFalse(isQuarantined(file), file.path) }
        for file in [mac.source, mac.source.appending(path: inside)] { XCTAssertTrue(isQuarantined(file), "别的东西上的标记不归它管") }
    }

    /// 人先把图标拖进「应用程序」，又顺手双击了磁盘映像里的那一个：系统只放行了这一份，装好的那一份还带着标记，打开又要拦一次。
    func testTheSameCopyIsNotStoppedTwice() async throws {
        for (text, mark, isLifted) in [("原样", "0081", true), ("别的版本", "0081", false), ("原样", "01c1", false)] {
            let mac = try makeMac()
            try await sign(mac.source, text: "原样")
            try await sign(mac.installed, text: text)
            XCTAssertEqual(setxattr(mac.installed.path, "com.apple.quarantine", "\(mark);0;Safari;", 14, 0, XATTR_NOFOLLOW), 0)
            try await mac.mover().openInstalled()
            XCTAssertEqual(isQuarantined(mac.installed), !isLifted, "不是一模一样的还归系统管，放行过的不用再动它")
            XCTAssertEqual(mac.calls.count, 1, "只打开，不停也不换")
        }
    }

    private func isQuarantined(_ url: URL) -> Bool { getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0 }

    // MARK: 没移成

    /// 停之前就能发现的毛病，不去打扰正在跑的那一份。
    func testNothingIsStoppedWhenTheNewCopyIsNoGood() async throws {
        let mac = try makeMac(old: "1.1")
        var reason = await failure(mac.mover(isIntact: false))
        XCTAssertTrue(reason.contains("重新下载"), reason)
        try FileManager.default.removeItem(at: mac.source)
        reason = await failure(mac.mover())
        XCTAssertFalse(reason.isEmpty)
        XCTAssertEqual(mac.calls, [])
        XCTAssertEqual(mac.version(at: mac.installed), "1.1")
        XCTAssertFalse(exists(mac.staging))
        XCTAssertFalse(exists(mac.trash))
    }

    /// 人可能正在远处，靠旧的那一份连着。新的没换上，就要叫它回来。
    func testTheOldCopyComesBackWhateverGoesWrong() async throws {
        let stuck = try makeMac(old: "1.1")
        var reason = await failure(stuck.mover(stop: { throw Refusal() }))
        XCTAssertEqual(reason, "不行")
        XCTAssertEqual(stuck.calls, ["停", "开 1.1"])

        let broken = try makeMac(old: "1.1")
        reason = await failure(broken.mover(open: { if $0 == "1.2" { throw Refusal() } }))
        XCTAssertEqual(reason, "不行")
        XCTAssertEqual(broken.calls, ["停", "开 1.2", "停", "开 1.1"])

        for mac in [stuck, broken] {
            XCTAssertEqual(mac.version(at: mac.installed), "1.1")
            XCTAssertFalse(exists(mac.staging))
            XCTAssertFalse(exists(mac.trash))
        }
    }

    func testAFirstCopyThatWillNotOpenIsTakenAwayAgain() async throws {
        let mac = try makeMac()
        _ = await failure(mac.mover(open: { _ in throw Refusal() }))
        XCTAssertFalse(exists(mac.installed), "不留下一份打不开的")
        XCTAssertEqual(mac.calls, ["停", "开 1.2", "停"])
        XCTAssertFalse(exists(mac.staging))
        XCTAssertTrue(exists(mac.source))
    }

    /// 等旧的停下的工夫，人自己拖了一份进去。
    func testACopyThatAppearsMeanwhileIsNotOverwritten() async throws {
        let mac = try makeMac()
        _ = await failure(mac.mover(stop: { try mac.put("1.3", at: mac.installed) }))
        XCTAssertEqual(mac.version(at: mac.installed), "1.3")
    }

    func testAFolderThatCannotBeWrittenIsExplained() async throws {
        let mac = try makeMac(old: "1.1"), applications = mac.installed.deletingLastPathComponent()
        chmod(applications.path, 0o500)
        defer { chmod(applications.path, 0o700) }
        let reason = await failure(mac.mover())
        XCTAssertTrue(reason.contains("不能往「应用程序」里放东西"), reason)
        XCTAssertEqual(mac.version(at: mac.installed), "1.1")
        XCTAssertEqual(mac.calls, ["停", "开 1.1"])
    }

    func testRefusalsFromTheSystemAreExplained() async throws {
        for (code, words) in [(POSIXErrorCode.EPERM, "系统不让 PeaceDeskHost 换掉「应用程序」里的旧版。到「系统设置 → 隐私与安全性 → App 管理」"), (.EACCES, "登录的账号"), (.ENOSPC, "硬盘满了")] {
            var mover = try makeMac(old: "1.1").mover()
            for error in [POSIXError(code), CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(code)])] as [any Error] {
                mover.makeStagingFolder = { throw error }
                let reason = await failure(mover)
                XCTAssertTrue(reason.contains(words), reason)
            }
        }
    }

    // MARK: 真的那一套

    func testTheRealOneAlwaysUsesTheSamePlace() {
        let mover = HostMover.live(folder: temporaryDirectory())
        XCTAssertEqual(mover.destination.path, "/Applications/PeaceDeskHost.app", "自启文件和授权都认这个路径")
        XCTAssertEqual(mover.source, Bundle.main.bundleURL)
    }

    /// 签名只认内容有没有变，不要求是谁签的：这个应用是自己签的，没有苹果发的证书。
    func testADamagedCopyIsNoticed() async throws {
        let mac = try makeMac(), mover = HostMover.live(folder: temporaryDirectory())
        XCTAssertFalse(mover.isIntact(mac.source), "没有签过名")
        try await sign(mac.source, text: "原样")
        XCTAssertTrue(mover.isIntact(mac.source))
        try Data("改过".utf8).write(to: mac.source.appending(path: "Contents/Resources/text.txt"))
        XCTAssertFalse(mover.isIntact(mac.source))
    }

    /// 换成一份真的能签名的应用，签上。
    private func sign(_ app: URL, text: String) async throws {
        let contents = app.appending(path: "Contents"), program = contents.appending(path: "MacOS/PeaceDeskHost")
        for folder in ["MacOS", "Resources"] { try FileManager.default.createDirectory(at: contents.appending(path: folder), withIntermediateDirectories: true) }
        try? FileManager.default.removeItem(at: program)
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: program)
        try (["CFBundleExecutable": "PeaceDeskHost", "CFBundleIdentifier": "io.peacedesk.test", "CFBundlePackageType": "APPL"] as NSDictionary).write(to: contents.appending(path: "Info.plist"))
        try Data(text.utf8).write(to: contents.appending(path: "Resources/text.txt"))
        let signing = await SystemCommand.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        XCTAssertEqual(signing.exitCode, 0, signing.output)
    }
}
