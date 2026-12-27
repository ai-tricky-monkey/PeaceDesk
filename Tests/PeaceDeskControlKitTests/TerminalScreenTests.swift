import AppKit
import SwiftTerm
import XCTest
@testable import PeaceDeskControlKit

/// 远端输出什么都不能读到这台 Mac 的东西，也不能让它自己动起来。用单独的剪贴板，不碰系统通用剪贴板。
@MainActor
final class TerminalScreenTests: XCTestCase {
    private var pasteboard: NSPasteboard!
    private var screen: RemoteTerminalView!
    private var sent: [UInt8] = []
    private var links: [String] = []
    private var titles: [String] = []
    private var isSyncOn = false

    override func setUp() async throws {
        pasteboard = NSPasteboard(name: .init("peacedesk-test-\(UUID().uuidString)"))
        copyOnThisMac("公司机密")
        screen = RemoteTerminalView(pasteboard: pasteboard) { [unowned self] in isSyncOn }
        screen.frame = NSRect(x: 0, y: 0, width: 800, height: 480)
        screen.onInput = { [unowned self] in sent += $0 }
        screen.onLink = { [unowned self] in links.append($0.absoluteString) }
        screen.onTitle = { [unowned self] in titles.append($0) }
    }

    override func tearDown() async throws {
        screen.updateUiClosed()
        pasteboard.releaseGlobally()
    }

    private func copyOnThisMac(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// 和真实情况一样，从读取线程喂进去。
    private func receive(_ output: String) async {
        let feeder = screen.feedSender
        await Task.detached { feeder.feed(text: output) }.value
        await settle()
    }

    /// 等主队列把排着的应答都处理完。SwiftTerm 的有些应答要转两次主队列，等得不够会误以为没有应答。
    private func settle() async {
        for _ in 0..<5 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
    }

    private func base64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }

    // MARK: 剪贴板

    /// 同步开着也不答：打开的是「远端可以写」，读一律不行。
    func testRemoteCannotReadTheClipboard() async {
        for sync in [false, true] {
            isSyncOn = sync
            for query in ["\u{1b}]52;c;?\u{7}", "\u{1b}]52;c;?\u{1b}\\", "\u{1b}]52;;?\u{7}", "\u{1b}]52;p;?\u{7}", "\u{1b}]52;cps01;?\u{7}", "\u{9d}52;c;?\u{9c}"] {
                await receive(query)
                screen.feed(text: query)
                await settle()
                XCTAssertEqual(sent, [], query.debugDescription)
            }
        }
        // 换一个该答的，证明有应答时这里收得到。
        await receive("\u{1b}[c")
        XCTAssertFalse(sent.isEmpty)
    }

    func testRemoteWritesTheClipboardOnlyWhileSyncIsOn() async {
        let before = pasteboard.changeCount
        await receive("\u{1b}]52;c;\(base64("来自远端"))\u{7}")
        XCTAssertEqual(pasteboard.changeCount, before)
        isSyncOn = true
        await receive("\u{1b}]52;c;\(base64("来自远端"))\u{7}")
        XCTAssertEqual(pasteboard.string(forType: .string), "来自远端")
        // 不能借空内容或坏内容清掉剪贴板。
        for useless in ["", "!", "////", base64("")] { await receive("\u{1b}]52;c;\(useless)\u{7}") }
        XCTAssertEqual(pasteboard.string(forType: .string), "来自远端")
        XCTAssertEqual(sent, [])
    }

    func testCopyAndPasteUseTheGivenClipboard() async {
        await receive("hello 你好")
        screen.selectAll(nil)
        screen.copy(self)
        XCTAssertEqual(pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), "hello 你好")
        // 没选中东西时复制，不能把原来复制的内容清掉。
        screen.selectNone()
        copyOnThisMac("a\nb\u{1b}[31m")
        screen.copy(self)
        // 粘贴的内容里带控制字符，会被 shell 当成按键。
        screen.paste(self)
        await settle()
        XCTAssertEqual(String(decoding: sent, as: UTF8.self), "a\rb [31m")
        sent = []
        await receive("\u{1b}[?2004h")
        screen.paste(self)
        await settle()
        XCTAssertEqual(String(decoding: sent, as: UTF8.self), "\u{1b}[200~a\nb [31m\u{1b}[201~")
    }

    // MARK: 其他会自动应答或触发动作的序列

    func testOtherSequencesNeitherLeakNorAct() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-\(UUID().uuidString)")
        try Data("文件机密".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        isSyncOn = true
        let before = pasteboard.changeCount
        for output in [
            // 设好标题再让终端报回来，等于替用户打字。
            "\u{1b}]2;窗口标题\u{7}\u{1b}[21t\u{1b}[20t\u{1b}[22;0t\u{1b}[23;0t",
            // 逐格要校验和，能把整个屏幕读回去。
            "屏幕内容\u{1b}[1;1;1;1;1;10*y",
            // Kitty 的剪贴板协议。
            "\u{1b}]5522;type=read;\(base64("text/plain"))\u{1b}\\\u{1b}[?5522h",
            "\u{1b}]5522;type=write\u{1b}\\\u{1b}]5522;type=wdata:mime=\(base64("text/plain"));\(base64("x"))\u{1b}\\\u{1b}]5522;type=wdata\u{1b}\\",
            // 让终端去读本机的文件当图片。
            "\u{1b}_Gi=1,a=T,f=24,s=1,v=1,t=f;\(base64(file.path))\u{1b}\\\u{1b}_Gi=2,a=q,f=24,s=1,v=1,t=t;\(base64(file.path))\u{1b}\\\u{1b}_Gi=3,a=q,f=24,s=1,v=1,t=s;\(base64("/peacedesk"))\u{1b}\\",
            // iTerm2 的传文件、写剪贴板、开链接、要上传。
            "\u{1b}]1337;File=name=\(base64("a.command")):\(base64("id"))\u{7}\u{1b}]1337;File=inline=1:\(base64("不是图片"))\u{7}",
            "\u{1b}]1337;CopyToClipboard=general\u{7}abc\u{1b}]1337;EndCopy\u{7}\u{1b}]1337;Copy=:\(base64("abc"))\u{7}",
            "\u{1b}]1337;OpenURL=:\(base64("https://example.com"))\u{7}\u{1b}]1337;RequestUpload=format=tgz\u{7}\u{1b}]1337;ReportVariable=\(base64("user"))\u{7}\u{1b}]1337;Capabilities\u{7}",
            // 目录、通知、只显示不点的链接。
            "\u{1b}]7;file:///etc\u{7}\u{1b}]9;通知\u{7}\u{1b}]777;notify;标题;内容\u{7}\u{1b}]8;;https://example.com\u{7}链接\u{1b}]8;;\u{7}",
            // 问型号、状态、颜色和大小，答案都是固定的或无关紧要。
            "\u{5}\u{1b}[c\u{1b}[>c\u{1b}[=c\u{1b}[>q\u{1b}[5n\u{1b}[6n\u{1b}[14t\u{1b}[16t\u{1b}[18t\u{1b}]4;0;?\u{7}\u{1b}]10;?\u{7}\u{1b}]11;?\u{7}\u{1b}P+q544e\u{1b}\\\u{1b}P$qm\u{1b}\\"
        ] { await receive(output) }

        let replies = String(decoding: sent, as: UTF8.self)
        for secret in ["公司机密", "文件机密", "窗口标题", "屏幕内容", NSUserName(), NSHomeDirectory()] {
            XCTAssertFalse(replies.contains(secret) || replies.contains(base64(secret)), secret)
        }
        // 应答会进入远端 shell 的输入，带换行就能当成命令执行。
        XCTAssertFalse(sent.contains(0x0A) || sent.contains(0x0D), replies.debugDescription)
        // 屏幕校验和一律答 0。
        XCTAssertTrue(replies.contains("\u{1b}P1!~0000\u{1b}\\"), replies.debugDescription)
        XCTAssertEqual(pasteboard.changeCount, before)
        XCTAssertEqual(links, [])
    }

    func testBellMakesNoSound() { XCTAssertFalse(screen.bellStyle.playsSound) }

    // MARK: 颜色

    /// 切换几次都要跟着变。远端程序问底色来挑配色，答的也要是现在这个。
    func testColorsFollowTheSystemAppearance() async throws {
        for name in [NSAppearance.Name.darkAqua, .aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            screen.appearance = appearance
            await settle()
            var text: NSColor?, background: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                text = NSColor.textColor.usingColorSpace(.sRGB)
                background = NSColor.textBackgroundColor.usingColorSpace(.sRGB)
            }
            XCTAssertEqual(screen.nativeForegroundColor.usingColorSpace(.sRGB)?.redComponent ?? -1, try XCTUnwrap(text).redComponent, accuracy: 0.01, name.rawValue)
            XCTAssertEqual(screen.nativeBackgroundColor.usingColorSpace(.sRGB)?.redComponent ?? -1, try XCTUnwrap(background).redComponent, accuracy: 0.01, name.rawValue)
            sent = []
            await receive("\u{1b}]11;?\u{7}")
            let level = String(format: "%02x", Int(try XCTUnwrap(background).redComponent * 255))
            XCTAssertTrue(String(decoding: sent, as: UTF8.self).contains("rgb:\(level)"), "\(name.rawValue) \(String(decoding: sent, as: UTF8.self).debugDescription) \(level)")
        }
    }

    // MARK: 链接

    func testOnlyPlainWebAddressesAreOffered() {
        func click(_ link: String) -> String? {
            links = []
            screen.requestOpenLink(source: screen, request: TerminalLinkRequest(link: link, params: [:], isExplicit: true))
            XCTAssertEqual(screen.pointerShowsHand(overLink: link, isExplicit: true), !links.isEmpty, link)
            return links.first
        }
        XCTAssertEqual(click("https://example.com/a?b=c#d"), "https://example.com/a?b=c#d")
        XCTAssertEqual(click("HTTP://example.com:8080"), "HTTP://example.com:8080")
        // 用相似字母冒充的域名要露出真面目。
        XCTAssertEqual(click("https://аpple.com/"), "https://xn--pple-43d.com/")
        XCTAssertEqual(click("https://example.com/\u{202E}gpj.exe")?.allSatisfy(\.isASCII), true)
        for bad in ["", "example.com", "/etc/passwd", "file:///System/Applications/Calculator.app", "javascript:alert(1)", "data:text/html,x", "ssh://host", "tel:110",
                    "x-apple.systempreferences:com.apple.preference.security", "https://apple.com@evil.com/", "https://a:b@evil.com/", "https://", "https:///x", "//example.com",
                    "https://example.com/" + String(repeating: "a", count: 5_000)] {
            XCTAssertNil(click(bad), String(bad.prefix(80)))
        }
    }

    // MARK: 标题

    func testTitlesAreCleanedAndShortened() async {
        await receive("\u{1b}]0;构建\u{202E}中\u{200B}\u{7}")
        await receive("\u{1b}]2;\(String(repeating: "长", count: 5_000))\u{7}")
        XCTAssertEqual(titles.first, "构建中")
        XCTAssertEqual(titles.last?.count, 80)
    }
}
