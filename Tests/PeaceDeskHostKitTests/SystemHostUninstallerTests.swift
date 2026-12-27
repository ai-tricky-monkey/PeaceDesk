import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 卸载的后半截：删设置和记录、应用进废纸篓、撤掉自启。主目录、废纸篓和 launchctl 都是临时的，绝不碰真的。
final class SystemHostUninstallerTests: SystemTestCase {
    private struct Refusal: LocalizedError { var errorDescription: String? { "不行。" } }

    /// 一台装着被控端的 Mac，只有几个文件夹。
    private final class Mac: Sendable {
        struct State {
            var canTrash = true, canUnload = true, isLoaded = true, isAnApp = true
            var calls: [String] = []
            /// 轮到结束自己的时候，还有什么没收走。
            var leftWhenUnloading: [String]?
        }

        /// 用过一阵以后，被控端在主目录里留下的。
        static let ours = [
            "Library/Application Support/io.peacedesk.host/identity", "Library/Application Support/io.peacedesk.host/peers.json",
            "Library/Logs/PeaceDeskHost/host.log", "Library/Logs/PeaceDeskHost/host.log.1",
            "Library/Caches/io.peacedesk.host/Clipboard/0E9F/合同.pdf", "Library/Preferences/io.peacedesk.host.plist", launchAgent,
        ]
        static let launchAgent = "Library/LaunchAgents/io.peacedesk.host.plist"
        /// 紧挨着的、名字很像的，都是别人的。
        static let others = [
            "Library/Application Support/io.peacedesk.host.backup/identity", "Library/Application Support/io.peacedesk.controller/identity", "Library/Logs/PeaceDesk/link.log",
            "Library/Caches/io.peacedesk.controller/图片", "Library/Preferences/io.peacedesk.controller.plist", "Library/LaunchAgents/com.example.agent.plist",
            "Downloads/PeaceDesk/照片.jpg", ".ssh/authorized_keys",
        ]

        let root: URL
        var home: URL { root.appending(path: "home") }
        var app: URL { root.appending(path: "Applications/PeaceDeskHost.app") }
        var trash: URL { root.appending(path: "Trash") }
        private let state = Mutex(State())

        init(_ root: URL) { self.root = root }

        var now: State { state.withLock { $0 } }
        func arrange(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
        private func note(_ call: String) { state.withLock { $0.calls.append(call) } }

        func has(_ path: String) -> Bool { FileManager.default.fileExists(atPath: home.appending(path: path).path) }
        var left: [String] { Self.ours.filter(has) + (FileManager.default.fileExists(atPath: app.path) ? ["应用"] : []) }

        func put(_ text: String, at url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        @Sendable private func launchctl(_ executable: String, _ arguments: [String]) async -> SystemCommand.Result {
            XCTAssertEqual(executable, "/bin/launchctl")
            note(arguments.joined(separator: " "))
            let left = left
            return state.withLock { state in
                guard arguments.first == "bootout" else { return .init(exitCode: state.isLoaded ? 0 : 113, output: "") }
                state.leftWhenUnloading = left
                guard state.isLoaded else { return .init(exitCode: 3, output: "Boot-out failed: 3: No such process") }
                guard state.canUnload else { return .init(exitCode: 1, output: "Operation not permitted") }
                state.isLoaded = false
                return .init(exitCode: 0, output: "")
            }
        }

        var uninstaller: HostUninstaller {
            let agent = HostLaunchAgent(directory: home.appending(path: "Library/LaunchAgents"), run: launchctl, userID: 501, isRunningAsAgent: true, retryPause: .milliseconds(1))
            return HostUninstaller(
                home: home, app: now.isAnApp ? app : nil, refusesPasswords: { false }, devicesWithKeys: { [] },
                forgetPreferences: { [self] in
                    note("清空偏好设置")
                    // 真的也这样：清空以后，还留着一个空的文件。
                    let file = home.appending(path: "Library/Preferences/io.peacedesk.host.plist")
                    if FileManager.default.fileExists(atPath: file.path) { try? Data(count: 42).write(to: file) }
                },
                trash: { [self] in
                    note("进废纸篓")
                    guard now.canTrash else { throw Refusal() }
                    try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: $0, to: trash.appending(path: $0.lastPathComponent))
                },
                removeLaunchAgent: { try await agent.uninstall() })
        }

        /// 停在哪里。都做完了是 nil。
        func stop() async -> UninstallFailure? {
            do {
                try await uninstaller.removeEverything()
                return nil
            } catch { return error }
        }
    }

    private func makeMac() throws -> Mac {
        let mac = Mac(temporaryDirectory())
        for path in Mac.ours + Mac.others { try mac.put(path, at: mac.home.appending(path: path)) }
        try mac.put("程序", at: mac.app.appending(path: "Contents/MacOS/PeaceDeskHost"))
        return mac
    }

    /// 里面所有东西的位置，不跟着链接走。
    private func listing(_ folder: URL) -> [String] { (FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? []).sorted() }

    // MARK: 收走的和留下的

    func testEverythingOfOursGoesAndNothingElse() async throws {
        let mac = try makeMac(), stopped = await mac.stop()
        XCTAssertNil(stopped)
        XCTAssertEqual(mac.left, [])
        for folder in HostData.allCases { XCTAssertFalse(mac.has(folder.rawValue), folder.rawValue) }
        for path in Mac.others { XCTAssertEqual(try String(contentsOf: mac.home.appending(path: path), encoding: .utf8), path) }
        XCTAssertEqual(listing(mac.trash), ["PeaceDeskHost.app", "PeaceDeskHost.app/Contents", "PeaceDeskHost.app/Contents/MacOS", "PeaceDeskHost.app/Contents/MacOS/PeaceDeskHost"])
    }

    /// 撤自启的时候，launchd 会把自己也结束掉。排在它后面的都不会做。
    func testEndingItselfComesLast() async throws {
        let mac = try makeMac(), stopped = await mac.stop()
        XCTAssertNil(stopped)
        XCTAssertEqual(mac.now.calls, ["清空偏好设置", "进废纸篓", "bootout gui/501/io.peacedesk.host", "print gui/501/io.peacedesk.host"])
        XCTAssertEqual(mac.now.leftWhenUnloading, [])
    }

    func testWhatIsAlreadyGoneIsNotAFailure() async throws {
        let empty = Mac(temporaryDirectory()), used = try makeMac()
        for mac in [empty, used] {
            for _ in 0..<2 {
                let stopped = await mac.stop()
                XCTAssertNil(stopped)
                XCTAssertEqual(mac.left, [])
            }
        }
    }

    /// 开发时直接打开的那一份：从来没有装过自启，也可能根本不是一个应用。
    func testACopyThatWasNeverSetToOpenByItselfFinishesToo() async throws {
        for isAnApp in [true, false] {
            let mac = try makeMac()
            try FileManager.default.removeItem(at: mac.home.appending(path: "Library/LaunchAgents"))
            mac.arrange { ($0.isLoaded, $0.isAnApp) = (false, isAnApp) }
            let stopped = await mac.stop()
            XCTAssertNil(stopped)
            XCTAssertEqual(mac.left, isAnApp ? [] : ["应用"])
        }
    }

    // MARK: 不能删错

    /// 有人把其中一个，或者上面那一级，搬到了别处，原地留了个链接。顺着删下去，没的是别处的东西。
    func testALinkToSomewhereElseIsNeverFollowed() async throws {
        for data in HostData.allCases {
            for isParentMoved in [false, true] {
                let mac = try makeMac(), url = data.url(in: mac.home), link = isParentMoved ? url.deletingLastPathComponent() : url, elsewhere = mac.root.appending(path: "别处")
                try FileManager.default.moveItem(at: link, to: elsewhere)
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)
                let before = listing(elsewhere), stopped = await mac.stop(), place = "\(data.rawValue) \(isParentMoved)"
                XCTAssertEqual(stopped?.step, .eraseData, place)
                XCTAssertTrue(stopped?.explanation.contains("~/\(data.rawValue)") ?? false, place)
                XCTAssertEqual(listing(elsewhere), before, place)
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), elsewhere.path, place)
                XCTAssertEqual(mac.now.leftWhenUnloading, nil, "停在这里，后面的都不做")

                // 人自己看过、删掉了，再点就接着做。
                try FileManager.default.removeItem(at: isParentMoved ? url : link)
                let again = await mac.stop()
                XCTAssertNil(again, place)
                XCTAssertEqual(mac.left, [], place)
            }
        }
    }

    /// 自己的文件夹里有个链接的话，只删链接。
    func testWhatALinkInsidePointsToStays() async throws {
        let mac = try makeMac(), precious = mac.home.appending(path: "Documents/日记.txt")
        try mac.put("别删我", at: precious)
        try FileManager.default.createSymbolicLink(at: HostData.records.url(in: mac.home).appending(path: "链接"), withDestinationURL: precious.deletingLastPathComponent())
        let stopped = await mac.stop()
        XCTAssertNil(stopped)
        XCTAssertEqual(try String(contentsOf: precious, encoding: .utf8), "别删我")
    }

    /// 直接编出来就跑的那一份，`Bundle.main` 是整个编译目录。
    func testOnlyTheAppItselfCanBeThrownAway() throws {
        func bundle(_ name: String, _ id: String?) throws -> Bundle {
            let folder = temporaryDirectory().appending(path: name)
            try FileManager.default.createDirectory(at: folder.appending(path: "Contents"), withIntermediateDirectories: true)
            if let id { try (["CFBundleIdentifier": id] as NSDictionary).write(to: folder.appending(path: "Contents/Info.plist")) }
            return try XCTUnwrap(Bundle(url: folder))
        }
        let app = try bundle("PeaceDeskHost.app", "io.peacedesk.host")
        XCTAssertEqual(HostUninstaller.app(in: app)?.path, app.bundlePath)
        for other in [try bundle("debug", nil), try bundle("debug", "io.peacedesk.host"), try bundle("别的.app", "com.example.other"), .main] { XCTAssertNil(HostUninstaller.app(in: other), other.bundlePath) }
    }

    /// 叫人去删的，得是当初叫人建的那一个。
    func testTheFileThatNeedsAnAdministratorIsTheOnePeopleWereToldToMake() {
        XCTAssertEqual(HostUninstaller.passwordRefusal, "/etc/ssh/sshd_config.d/050-peacedesk.conf")
        XCTAssertTrue(HostSelfCheck.refusingPasswords.hasPrefix("f=\(HostUninstaller.passwordRefusal);"))
    }

    // MARK: 没成的时候

    func testItStopsWhereItFailsAndCarriesOnFromThere() async throws {
        let mac = try makeMac(), logs = mac.home.appending(path: "Library/Logs")
        XCTAssertEqual(chmod(logs.path, 0o500), 0)
        defer { chmod(logs.path, 0o700) }
        var stopped = await mac.stop()
        XCTAssertEqual(stopped?.step, .eraseData)
        XCTAssertTrue(stopped?.explanation.contains("~/Library/Logs/PeaceDeskHost") ?? false, "说清是哪一样")
        XCTAssertFalse(mac.has("Library/Application Support/io.peacedesk.host"), "前面的已经删了")
        XCTAssertTrue(mac.has(Mac.launchAgent) && mac.left.contains("应用"), "后面的都没有动")

        chmod(logs.path, 0o700)
        mac.arrange { $0.canTrash = false }
        stopped = await mac.stop()
        XCTAssertEqual(stopped?.step, .trashApp)
        XCTAssertEqual(stopped?.reason, "不行。", "系统说的原因要给人看")
        XCTAssertEqual(mac.left, [Mac.launchAgent, "应用"])

        mac.arrange { ($0.canTrash, $0.canUnload) = (true, false) }
        stopped = await mac.stop()
        XCTAssertEqual(stopped?.step, .removeLaunchAgent)
        XCTAssertTrue(stopped?.explanation.contains("~/Library/LaunchAgents") ?? false)

        mac.arrange { $0.canUnload = true }
        stopped = await mac.stop()
        XCTAssertNil(stopped)
        XCTAssertEqual(mac.left, [])
        XCTAssertEqual(mac.now.calls.filter { $0 == "进废纸篓" }.count, 2, "已经扔掉的不再扔一次")
    }
}
