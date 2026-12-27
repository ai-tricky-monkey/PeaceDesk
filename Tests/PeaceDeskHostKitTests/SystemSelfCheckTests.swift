import Darwin
import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

final class SystemSelfCheckTests: SystemTestCase {
    /// 一台都设好了的台式机。
    private static let healthy = HostFacts(
        idleSleepMinutesOnAC: 0, isFileVaultOn: true, isAutoLoginOn: false, isLockCallAvailable: true, remoteLogin: .keysOnly, isScreenSharingListening: true,
        publicIPv6: [], system: "macOS 26.7.1（25G241），Mac16,10，Apple M4", freeDiskBytes: 500_000_000_000)
    private static let desk = HostSurroundings(power: .init(isOnAC: true, batteryPercent: nil))
    private static let laptop = HostSurroundings(power: .init(isOnAC: true, batteryPercent: 100), isLidClosed: false)

    private struct Circumstances {
        var facts = healthy
        var surroundings = desk
        var launchAgent = HostLaunchAgent.Status.loaded
        var startsAtLogin = true
        var hasTerminalKey = true
        var privateNetworkAddresses = ["100.64.0.10"]

        var check: HostSelfCheck {
            HostSelfCheck(facts: facts, surroundings: surroundings, privateNetworkAddresses: privateNetworkAddresses, launchAgent: launchAgent, startsAtLogin: startsAtLogin, hasTerminalKey: hasTerminalKey)
        }
    }

    private func items(_ change: (inout Circumstances) -> Void = { _ in }) -> [HostCheck] {
        var circumstances = Circumstances()
        change(&circumstances)
        return circumstances.check.items
    }

    func testHealthyMacHasNothingToDo() {
        let items = items()
        XCTAssertEqual(items.filter { $0.status == .needsAttention || $0.status == .unknown }, [])
        XCTAssertEqual(items.filter { $0.status == .good && ($0.fix != nil || !$0.buttons.isEmpty) }, [], "没有问题就不提修法")
        XCTAssertEqual(items.filter { $0.status == .lookYourself }.map(\.title), ["停电、重启以后要登录一次", "Tailscale 一类的应用别过期"], "应用管不了的，每次都要提醒")
        XCTAssertEqual(items.compactMap(\.caveat), [])
        XCTAssertEqual(items.filter(\.isUrgent), [])
        XCTAssertEqual(Set(items.map(\.title)).count, items.count, "界面按标题认每一条，不能重名")
        XCTAssertTrue(items.first { $0.title == "系统" }?.detail.contains("Mac16,10") == true)
    }

    /// 每条都要能点一下就去处理；点不了的，把要做的事写清楚。
    func testEveryProblemIsNamedAndLeadsSomewhere() {
        let problems: [(title: String, action: HostAction?, change: (inout Circumstances) -> Void)] = [
            ("没有接电源", nil, { $0.surroundings.power = .init(isOnAC: false, batteryPercent: 40) }),
            ("登录时不会自动打开", .setStartsAtLogin(true), { $0.launchAgent = .notInstalled }),
            ("登录时不会自动打开", .setStartsAtLogin(true), { $0.launchAgent = .outdated }),
            ("登录时不会自动打开", .openSettings(.loginItems), { $0.launchAgent = .notLoaded }),
            ("「屏幕共享」没有开", .openSettings(.sharing), { $0.facts.isScreenSharingListening = false }),
            ("「远程登录」没有开", .openSettings(.sharing), { $0.facts.remoteLogin = .off }),
            ("「远程登录」还能用密码进来", .copy(HostSelfCheck.refusingPasswords), { $0.facts.remoteLogin = .acceptsPassword }),
            ("停在登录窗口时会睡着", .openSettings(.battery), { $0.facts.idleSleepMinutesOnAC = 10 }),
            ("硬盘没有加密", .openSettings(.fileVault), { $0.facts.isFileVaultOn = false }),
            ("重启后不输密码就进桌面", .openSettings(.users), { $0.facts.isAutoLoginOn = true }),
            ("硬盘快满了", .openSettings(.storage), { $0.facts.freeDiskBytes = 3_000_000_000 }),
        ]
        for (title, action, change) in problems {
            let found = items(change).filter { $0.status == .needsAttention }
            XCTAssertEqual(found.map(\.title), [title])
            XCTAssertEqual(found.first?.buttons.map(\.action), action.map { [$0] } ?? [], title)
            XCTAssertTrue(action != nil || found.first?.fix != nil, "没有按钮就要写清怎么做：\(title)")
        }
    }

    /// 首页和圆点只看会让人连不上的。以前「屏幕共享没有开」和断电一样是橙色，什么都急，真急的就不显眼了。
    func testOnlyWhatBreaksTheConnectionIsUrgent() {
        let problems: [(title: String, isUrgent: Bool, change: (inout Circumstances) -> Void)] = [
            ("没有接电源", true, { $0.surroundings.power = .init(isOnAC: false, batteryPercent: 40) }),
            ("登录时不会自动打开", true, { $0.launchAgent = .notInstalled }),
            ("硬盘快满了", true, { $0.facts.freeDiskBytes = 999_000_000 }),
            ("硬盘快满了", false, { $0.facts.freeDiskBytes = 1_000_000_000 }),
            ("「屏幕共享」没有开", false, { $0.facts.isScreenSharingListening = false }),
            ("「远程登录」没有开", false, { $0.facts.remoteLogin = .off }),
            ("「远程登录」还能用密码进来", false, { $0.facts.remoteLogin = .acceptsPassword }),
            ("停在登录窗口时会睡着", false, { $0.facts.idleSleepMinutesOnAC = 10 }),
            ("硬盘没有加密", false, { $0.facts.isFileVaultOn = false }),
            ("重启后不输密码就进桌面", false, { $0.facts.isAutoLoginOn = true }),
        ]
        for (title, isUrgent, change) in problems {
            let found = items(change).filter { $0.status == .needsAttention }
            XCTAssertEqual(found.map(\.title), [title])
            XCTAssertEqual(found.first?.isUrgent, isUrgent, title)
        }
    }

    func testAlmostNothingLeftIsNotCalledZero() {
        func detail(_ bytes: Int64) -> String? { items { $0.facts.freeDiskBytes = bytes }.first { $0.title == "硬盘快满了" }?.detail }
        XCTAssertEqual(detail(3_900_000_000), "只剩 3 GB。写满以后，可能就连不上了。")
        XCTAssertEqual(detail(999_000_000), "只剩不到 1 GB。写满以后，可能就连不上了。")
    }

    /// 来试的人多半正用着另一个，不能一打开就说有问题。
    func testAnotherRemoteAppIsMentionedButNotAProblem() {
        let found = items { $0.surroundings.otherRemoteApps = ["ToDesk", "UU 远程"] }
        XCTAssertEqual(found.filter { $0.status == .needsAttention }, [])
        let check = found.first { $0.title == "「ToDesk」「UU 远程」也在运行" }
        XCTAssertEqual(check?.status, .lookYourself)
        XCTAssertEqual(check?.detail.contains("用不着就先退出它"), true)
    }

    func testWhatCannotBeReadIsUnknownNotFine() {
        let gaps: [(title: String, change: (inout Circumstances) -> Void)] = [
            ("电源", { $0.surroundings.power = nil }), ("登录时自动打开", { $0.launchAgent = .unknown }), ("屏幕共享", { $0.facts.isScreenSharingListening = nil }),
            ("远程登录", { $0.facts.remoteLogin = nil }), ("远程登录", { $0.facts.remoteLogin = .on }), ("睡眠设置", { $0.facts.idleSleepMinutesOnAC = nil }),
            ("文件保险箱", { $0.facts.isFileVaultOn = nil }), ("自动登录", { $0.facts.isAutoLoginOn = nil }), ("储存空间", { $0.facts.freeDiskBytes = nil }),
            ("锁屏", { $0.facts.isLockCallAvailable = false }), ("公网地址", { $0.facts.publicIPv6 = nil }),
        ]
        for (title, change) in gaps {
            XCTAssertEqual(items(change).filter { $0.status == .unknown }.map(\.title), [title])
            XCTAssertEqual(items(change).filter { $0.status == .needsAttention }, [], title)
        }
    }

    /// 有几样查起来要几秒，查完之前不能先说它们好或者不好。
    func testNothingIsSaidAboutWhatIsStillBeingRead() {
        let quick = HostSelfCheck(facts: nil, surroundings: Self.desk, privateNetworkAddresses: [], launchAgent: .loaded, startsAtLogin: true, hasTerminalKey: false).items
        XCTAssertEqual(quick.filter { $0.status == .needsAttention || $0.status == .unknown }, [])
        for title in ["屏幕共享", "远程登录", "文件保险箱", "公网地址"] { XCTAssertFalse(quick.contains { $0.title == title }, title) }
    }

    /// 窗口最上面那句话取第一条，所以先说最快发生的。
    func testWhatBreaksTheConnectionComesFirst() {
        let all = items {
            $0.surroundings = Self.laptop
            $0.surroundings.power = .init(isOnAC: false, batteryPercent: 40)
            $0.launchAgent = .notLoaded
        }
        XCTAssertEqual(all.compactMap(\.caveat), ["电池用完就断", "合上盖子就断", "重启以后就断"])
    }

    /// 人自己关掉的，不是毛病。
    func testTurningOffOpeningAtLoginIsNotAProblem() {
        XCTAssertEqual(items { ($0.startsAtLogin, $0.launchAgent) = (false, .notInstalled) }.filter { $0.status == .needsAttention || $0.caveat != nil }, [])
    }

    func testOnlyALaptopHasALid() {
        XCTAssertFalse(items().contains { $0.status != .good && $0.detail.contains("盖子") })
        let open = items { $0.surroundings = Self.laptop }.first { $0.title == "让盖子开着" }
        XCTAssertEqual(open?.status, .lookYourself)
        let docked = items {
            $0.surroundings = Self.laptop
            $0.surroundings.hasExternalDisplay = true
        }
        XCTAssertEqual(docked.compactMap(\.caveat), [], "接着显示器和电源，合上盖子也不会睡")
        // 同一项设置，笔记本上要多点一层「选项」。
        func sleepFix(_ surroundings: HostSurroundings) -> String? { items { ($0.surroundings, $0.facts.idleSleepMinutesOnAC) = (surroundings, 1) }.first { $0.title == "停在登录窗口时会睡着" }?.fix }
        XCTAssertTrue(sleepFix(Self.laptop)?.contains("「使用电源适配器供电且显示器关闭时，防止自动进入睡眠」") == true)
        XCTAssertTrue(sleepFix(Self.desk)?.contains("「显示器关闭时，防止自动进入睡眠」") == true)
    }

    // MARK: 后备的门

    /// 钥匙还没试过就关掉密码，等于把自己关在外面。
    func testPasswordsAreLeftAloneUntilAKeyWasUsed() {
        XCTAssertEqual(items { ($0.facts.remoteLogin, $0.hasTerminalKey) = (.acceptsPassword, false) }.filter { $0.status == .needsAttention }, [])
        XCTAssertTrue(items { $0.facts.remoteLogin = .acceptsPassword }.contains { $0.title == "「远程登录」还能用密码进来" && $0.fix?.contains("留着别关") == true })
    }

    /// 没有加密时，重启以后不用先解锁硬盘，也就用不着它。
    func testRemoteLoginIsOnlyWantedForUnlockingTheDisk() {
        XCTAssertFalse(items { ($0.facts.remoteLogin, $0.facts.isFileVaultOn) = (.off, false) }.contains { $0.title.contains("远程登录") && $0.status == .needsAttention })
    }

    /// 拷贝给人的那句命令，换成临时文件夹里的路径真跑一遍。写错了会连自己也登录不进来，所以没通过检查就要原样退回。
    func testTheCommandUndoesItselfWhenTheSettingsAreBroken() async throws {
        let folder = temporaryDirectory(), file = folder.appending(path: "050-peacedesk.conf")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for shell in ["/bin/zsh", "/bin/bash"] {
            for (verdict, isKept) in [("/usr/bin/true", true), ("/usr/bin/false", false)] {
                let command = HostSelfCheck.refusingPasswords.replacingOccurrences(of: "/etc/ssh/sshd_config.d", with: folder.path)
                    .replacingOccurrences(of: "sudo ", with: "").replacingOccurrences(of: "/usr/sbin/sshd -t", with: verdict)
                guard !command.contains("sudo"), !command.contains("/etc/"), !command.contains("sshd") else { return XCTFail("还会动到真的设置，不能跑：\(command)") }
                let result = await SystemCommand.run(shell, ["-c", command])
                XCTAssertEqual(result.exitCode, 0, result.output)
                XCTAssertEqual(FileManager.default.fileExists(atPath: file.path), isKept, shell)
                XCTAssertTrue(result.output.contains(isKept ? "只认钥匙" : "已经还原"), result.output)
                if isKept { XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "PasswordAuthentication no\nKbdInteractiveAuthentication no\n") }
            }
        }
    }

    /// 有公网地址不等于暴露：PeaceDeskHost 自己不理外面来的，别的门都关着就不用说。
    func testPublicAddressMattersOnlyWhenAnotherDoorIsOpen() {
        func warning(_ change: @escaping (inout HostFacts) -> Void) -> HostCheck? {
            items {
                $0.facts.publicIPv6 = ["2001:db8::1"]
                change(&$0.facts)
            }.first { $0.title == "路由器要拦住外面来的连接" }
        }
        XCTAssertNil(warning { ($0.remoteLogin, $0.isScreenSharingListening) = (.off, false) })
        let both = warning { _ in }
        XCTAssertEqual(both?.status, .lookYourself)
        XCTAssertTrue(both?.detail.contains("「远程登录」和「屏幕共享」不会挑人") == true, both?.detail ?? "")
        XCTAssertTrue(warning { $0.remoteLogin = .off }?.detail.contains("「屏幕共享」不会挑人") == true)
        XCTAssertFalse(both?.detail.contains("手机") == true, "说风险，不留作业")
    }

    func testPrivateNetworkIsAlwaysOnTheListForLeaving() {
        XCTAssertTrue(items().contains { $0.title == "Tailscale 一类的应用别过期" })
        let missing = items { $0.privateNetworkAddresses = [] }.first { $0.title == "在外面还连不进来" }
        XCTAssertEqual(missing?.status, .lookYourself)
        XCTAssertEqual(missing?.detail, "两台 Mac 都要开着 Tailscale 一类的应用。")
        XCTAssertEqual(missing?.buttons.map(\.action), [.openWebPage(.awayFromHome)], "从没装过的人不知道从哪里开始")
    }

    @MainActor func testWordsFollowTheGuide() {
        let states: [(inout Circumstances) -> Void] = [
            { _ in }, { $0.surroundings = Self.laptop; $0.surroundings.power?.isOnAC = false; $0.launchAgent = .notLoaded; $0.facts.remoteLogin = .acceptsPassword },
            { $0.facts = HostFacts(isLockCallAvailable: false, system: ""); $0.surroundings.power = nil; $0.launchAgent = .unknown },
            { $0.launchAgent = .notInstalled; $0.facts.remoteLogin = .off; $0.facts.isScreenSharingListening = false; $0.facts.idleSleepMinutesOnAC = 10; $0.facts.freeDiskBytes = 1 },
            { $0.facts.isFileVaultOn = false; $0.facts.isAutoLoginOn = true; $0.facts.publicIPv6 = ["2001:db8::1"]; $0.privateNetworkAddresses = []; $0.surroundings.otherRemoteApps = ["ToDesk"] },
        ]
        for item in states.flatMap({ items($0) }) {
            for text in [item.title, item.detail, item.fix ?? "", item.caveat ?? ""] + item.buttons.map(\.title) {
                XCTAssertNil(text.range(of: Sample.unwantedWords, options: .regularExpression), text)
            }
        }
    }

    // MARK: 周围的情况

    func testOtherRemoteAppsAreToldFromTheirIdentifiers() {
        XCTAssertEqual(HostSurroundings.remoteApps(among: ["com.apple.finder", "com.youqu.todesk.mac", "com.netease.uuremote", "com.NetEase.UURemote.helper", "com.oray.sunlogin.macclient"]),
                       ["ToDesk", "向日葵", "UU 远程"])
        XCTAssertEqual(HostSurroundings.remoteApps(among: ["com.apple.finder", "com.apple.ScreenSharing", "io.peacedesk.host", ""]), [])
    }

    private struct Displays: DisplayListing {
        let listed: [DisplayInfo]
        func displays() -> [DisplayInfo] { listed }
        func start(onChange: @escaping @Sendable () -> Void) {}
        func stop() {}
    }

    /// 只读，不会弹窗。
    @MainActor func testReadsWhatIsAroundThisMac() {
        func display(_ id: UInt32, isVirtual: Bool = false) -> DisplayInfo {
            DisplayInfo(id: id, name: "显示器", width: 640, height: 400, refreshRate: 60, scale: 1, isMain: false, isVirtual: isVirtual, supportsHDR: false)
        }
        func hasExternalDisplay(_ listed: DisplayInfo...) -> Bool { HostSurroundings.read(displays: Displays(listed: listed), isBuiltIn: { $0 == 1 }).hasExternalDisplay }
        XCTAssertFalse(hasExternalDisplay(display(1), display(2, isVirtual: true)), "自带的那块和自己建的那块都不算")
        XCTAssertTrue(hasExternalDisplay(display(1), display(3)))
        XCTAssertNotNil(HostSurroundings.read(displays: Displays(listed: [])).power)
    }

    /// 系统升级后挪了位置，按钮就会打开一个空的系统设置。
    func testSettingsPagesExistOnThisSystem() throws {
        let extensions = URL(filePath: "/System/Library/ExtensionKit/Extensions")
        let installed = Set(try FileManager.default.contentsOfDirectory(at: extensions, includingPropertiesForKeys: nil).compactMap { Bundle(url: $0)?.bundleIdentifier })
        for page in SystemSettingsPage.allCases {
            let identifier = page.rawValue.split(separator: "?")[0]
            XCTAssertTrue(installed.contains(String(identifier)), "\(identifier)")
            XCTAssertEqual(page.url.scheme, "x-apple.systempreferences")
        }
    }

    // MARK: 导出

    func testExportHidesNamesAndPublicAddresses() {
        var circumstances = Circumstances()
        circumstances.facts.publicIPv6 = ["3fff:207:1::abcd"]
        var check = circumstances.check
        check.items.append(HostCheck(title: "接入方加的一项", status: .needsAttention,
                                     detail: "位于 /Users/zhangsan/Downloads，电脑名 张三的 Mac，zhangsan@mac，来自 [3fff:207:1::abcd]:7790、203.0.113.9:7790、192.168.1.5、fe80::1%en0、100.64.0.7。",
                                     fix: "问 ZhangSan"))
        let text = check.exportText(userName: "zhangsan", fullName: "张三", home: "/Users/zhangsan")
        for secret in ["zhangsan", "ZhangSan", "张三", "3fff", "203.0.113.9"] { XCTAssertFalse(text.contains(secret), secret) }
        for kept in ["[要处理] 接入方加的一项", "~/Downloads", "192.168.1.5", "fe80::1%en0", "100.64.0.7", "Mac16,10", "26.7.1", "[正常] 屏幕共享", "[自己看一眼] 停电、重启以后要登录一次"] {
            XCTAssertTrue(text.contains(kept), kept)
        }
    }

    /// 地址紧挨着冒号和端口的各种写法，认不准的宁可多抹。
    func testPublicAddressesAreHiddenHoweverTheyAreWritten() {
        for text in ["3fff:207::9: refused", "src:3fff:207::9", "3fff:207:1:2:3:4:5:6:7790", "::ffff:203.0.113.9", "1203.0.113.99", "3fff:207::"] {
            let hidden = HostSelfCheck.redact(text, userName: "", fullName: "", home: "/Users/nobody")
            XCTAssertTrue(hidden.contains("<公网地址>"), hidden)
            XCTAssertFalse(hidden.contains("207:") || hidden.contains("203"), hidden)
        }
        for text in ["2026-12-26T00:54:02+08:00", "aa:bb:cc:dd:ee:ff", "10.0.0.8:7790", "fd7a:115c:a1e0::1", "::1", "127.0.0.1"] {
            XCTAssertEqual(HostSelfCheck.redact(text, userName: "", fullName: "", home: "/Users/nobody"), text)
        }
    }

    /// 用户名可能很短，也可能是常见的词。
    func testShortNamesDoNotShredTheText() {
        let text = HostSelfCheck.redact("macOS 在 Mac16,5 上，用户 mac 登录 10:11:12，版本 1.2.3", userName: "mac", fullName: "", home: "/Users/mac")
        XCTAssertEqual(text, "macOS 在 Mac16,5 上，用户 <用户名> 登录 10:11:12，版本 1.2.3")
    }

    // MARK: 解析

    func testReadsIdleSleepOnACOnly() {
        let laptop = """
        Battery Power:
         Sleep On Power Button 1
         lowpowermode         0
         sleep                1
         displaysleep         2
        AC Power:
         Sleep On Power Button 1
         displaysleep         20
         sleep                0
         disksleep            10
        """
        XCTAssertEqual(HostFacts.idleSleepMinutesOnAC(laptop), 0)
        XCTAssertEqual(HostFacts.idleSleepMinutesOnAC("AC Power:\n Sleep On Power Button 1\n sleep                15\n"), 15)
        for text in ["", "AC Power:\n", "Battery Power:\n sleep 5\n", "AC Power:\n sleep x\n", "Error: no power settings"] {
            XCTAssertNil(HostFacts.idleSleepMinutesOnAC(text), text)
        }
    }

    func testReadsFileVaultAnswer() {
        XCTAssertEqual(HostFacts.isFileVaultOn("true\n"), true)
        XCTAssertEqual(HostFacts.isFileVaultOn("false\n"), false)
        XCTAssertNil(HostFacts.isFileVaultOn("Error: not permitted"))
    }

    /// 只关掉 PasswordAuthentication 不够，它还会以 keyboard-interactive 的名义收密码。
    func testReadsWhatRemoteLoginAccepts() {
        let cases: [(methods: String, expected: HostFacts.RemoteLogin)] = [
            ("publickey,password,keyboard-interactive", .acceptsPassword), ("publickey,keyboard-interactive", .acceptsPassword), ("publickey", .keysOnly),
        ]
        for (methods, expected) in cases {
            let output = "Warning: Permanently added '127.0.0.1' (ED25519) to the list of known hosts.\r\nme@127.0.0.1: Permission denied (\(methods)).\r\n"
            XCTAssertEqual(HostFacts.remoteLogin(output), expected, methods)
        }
        for output in ["", "Connection timed out during banner exchange\r\n", "kex_exchange_identification: Connection closed by remote host\r\n"] {
            XCTAssertEqual(HostFacts.remoteLogin(output), .on, output)
        }
    }

    func testOnlyGlobalIPv6CountsAsPublic() {
        for (text, isPublic) in [("3fff:207::1", true), ("3fff::1", true), ("fe80::1", false), ("fd7a:115c:a1e0::1", false), ("::1", false), ("ff02::1", false)] {
            var address = in6_addr()
            XCTAssertEqual(inet_pton(AF_INET6, text, &address), 1)
            XCTAssertEqual(HostFacts.isPublicIPv6(withUnsafeBytes(of: address) { Array($0) }), isPublic, text)
        }
    }

    // MARK: 这台机器上能只读验证的部分

    func testRemoteLoginThatIsOffIsNotAskedAnything() async {
        let facts = await HostFacts.read(remoteLoginPort: 1, screenSharingPort: 1) { executable, arguments in
            XCTAssertNotEqual(executable, "/usr/bin/ssh")
            return .init(exitCode: 0, output: "")
        }
        XCTAssertEqual(facts.remoteLogin, .off)
    }

    /// 只连本机，也只连自己开的端口。
    func testReadsThisMac() async throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let port = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                XCTAssertEqual(Darwin.bind(listener, address, size), 0)
                XCTAssertEqual(listen(listener, 4), 0)
                XCTAssertEqual(getsockname(listener, address, &size), 0)
            }
            return UInt16(bigEndian: pointer.pointee.sin_port)
        }
        // 只有问「远程登录」收什么的那一句是假的，它要连真的 sshd。
        let asked = Mutex<[String]>([])
        let facts = await HostFacts.read(remoteLoginPort: port, screenSharingPort: 1) { executable, arguments in
            guard executable == "/usr/bin/ssh" else { return await SystemCommand.run(executable, arguments) }
            asked.withLock { $0 = arguments }
            return .init(exitCode: 255, output: "me@127.0.0.1: Permission denied (publickey).")
        }
        XCTAssertEqual(facts.remoteLogin, .keysOnly)
        for part in ["127.0.0.1", "\(port)", "PreferredAuthentications=none", "IdentityAgent=none"] { XCTAssertTrue(asked.withLock { $0.contains(part) }, part) }
        XCTAssertEqual(facts.isScreenSharingListening, false)
        XCTAssertNotNil(facts.idleSleepMinutesOnAC)
        XCTAssertNotNil(facts.isFileVaultOn)
        XCTAssertNotNil(facts.isAutoLoginOn)
        XCTAssertTrue(facts.isLockCallAvailable, "只查有没有，不调用。26.7.1 上有；哪天升级后没了，锁屏就只剩 ⌃⌘Q 和熄屏")
        XCTAssertNotNil(facts.publicIPv6)
        XCTAssertGreaterThan(facts.freeDiskBytes ?? 0, 0)
        XCTAssertNotNil(facts.system.wholeMatch(of: /macOS \d+\.\d+(\.\d+)?（\w+），[\w,]+，.+/), facts.system)
    }
}
