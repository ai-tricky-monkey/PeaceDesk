import PeaceDeskLink
import Foundation
import XCTest
@testable import PeaceDeskControlKit

/// 快捷网址写的是什么、指的是哪一台。
final class QuickLinkTests: XCTestCase {
    private let study = SavedHost.sample(1, "书房的 Mac mini"), livingRoom = SavedHost.sample(2, "客厅的 MacBook Air")

    private func read(_ rest: String) throws -> QuickLink? { QuickLink(try XCTUnwrap(URL(string: "\(QuickLink.scheme)://\(rest)"), rest)) }

    // MARK: 解析

    func testItSaysWhatToOpenOnWhichMac() throws {
        for (address, action, target) in [
            ("connect/%E4%B9%A6%E6%88%BF%E7%9A%84%20Mac%20mini", QuickLink.Action.connect, "书房的 Mac mini"), ("terminal/%E4%B9%A6%E6%88%BF", .terminal, "书房"), ("connect/3fa9c1d2", .connect, "3fa9c1d2"),
            // 没编码过的，系统会替人编好。
            ("connect/书房的 Mac mini", .connect, "书房的 Mac mini"), ("connect/🏠 100% 的家", .connect, "🏠 100% 的家"), ("connect/%F0%9F%91%A8%E2%80%8D%F0%9F%91%A9%E2%80%8D%F0%9F%91%A7", .connect, "👨‍👩‍👧"),
            // 有的程序会在后面补一条斜线，有的会改大小写。名字里自己的斜线是编过码的。
            ("CONNECT/study/", .connect, "study"), ("connect/a%2Fb%2F", .connect, "a/b/"),
        ] {
            let link = try XCTUnwrap(try read(address), address)
            XCTAssertEqual(link.action, action, address)
            XCTAssertEqual(link.target, target, address)
        }
        XCTAssertEqual(QuickLink(URL(string: "\(QuickLink.scheme.uppercased())://connect/study")!)?.target, "study")
    }

    /// 网址谁都能写，除了做什么、哪一台，别的一律不看。
    func testEverythingElseInTheLinkIsIgnored() throws {
        XCTAssertEqual(try read("me:secret@connect:99/study?address=192.0.2.66&password=x&trust=1#terminal"), try read("connect/study"))
    }

    func testLinksThatMakeNoSenseAreRefused() throws {
        for bad in ["", "connect", "connect/", "connect///", "connect/%20%E3%80%80", "connect/%00%0A%0D", "connect/%E2%80%AE", "connect/%FF%FE", "connect/%E4%B9", "remove/study", "study", "/connect/study", "connect.example/study"] {
            XCTAssertNil(try read(bad), bad)
        }
        for other in ["https://connect/study", "file:///connect/study", "\(QuickLink.scheme):connect/study", "vnc://connect/study"] { XCTAssertNil(QuickLink(URL(string: other)!), other) }
    }

    /// 名字会显示出来，不能带着换行、改变文字方向的字符，也不能长得没有边。
    func testStrangeNamesAreTamed() throws {
        XCTAssertEqual(try read("connect/%E4%B9%A6%0A%E6%88%BF%E2%80%AE%00")?.target, "书房")
        let long = try XCTUnwrap(try read("connect/" + String(repeating: "a", count: 3_000)))
        XCTAssertLessThanOrEqual(long.target.unicodeScalars.count, 201)
        XCTAssertNil(try read("connect/" + String(repeating: "a", count: 1_000_000)))
    }

    // MARK: 是哪一台

    private func found(_ target: String, in hosts: [SavedHost]? = nil) throws -> [DeviceID] {
        let escaped = try XCTUnwrap(target.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        return try XCTUnwrap(try read("connect/" + escaped), target).hosts(in: hosts ?? [study, livingRoom]).map(\.id)
    }

    /// 中文输入法常常打出全角的字母和空格，看着是一样的名字就得认。
    func testTheNameMayBeTypedInAnyWidthAndCase() throws {
        for same in ["书房的 Mac mini", "书房的 MAC MINI", "书房的　Ｍａｃ　ｍｉｎｉ", " 书房的\u{A0}Mac mini "] { XCTAssertEqual(try found(same), [study.id], same) }
        for other in ["书房的 Mac", "书房的Mac mini", "Mac mini", "書房的 Mac mini", "书房的 Mac mini 2"] { XCTAssertEqual(try found(other), [], other) }
        // 同一个字母有两种写法，访达里拷出来的常常是拆开的那种。
        XCTAssertEqual(try found("Cafe\u{301}", in: [.sample(3, "Café")]), [.sample(3)])
        XCTAssertEqual(try found("🏠 家", in: [.sample(3, "🏠 家"), study]), [.sample(3)])
    }

    /// 列表里显示的是哪个名字，就认哪个。
    func testTheNameThePersonGaveItIsTheOneThatCounts() throws {
        var renamed = study
        renamed.givenName = "工作室"
        XCTAssertEqual(try found("工作室", in: [renamed]), [study.id])
        XCTAssertEqual(try found("书房的 Mac mini", in: [renamed]), [])
        // 对方报来的名字里有看不见的字符，人照着列表打是打不出来的。
        XCTAssertEqual(try found("书房", in: [.sample(1, "书\u{202E}房\n ")]), [study.id])
    }

    func testTheNumberWorksWhateverTheNameIs() throws {
        XCTAssertEqual(try found(study.id.description), [study.id])
        XCTAssertEqual(try found(livingRoom.id.description.uppercased()), [livingRoom.id])
        XCTAssertEqual(try found("00000000"), [])
        // 有一台偏偏叫另一台的编号：先认名字。
        let odd = SavedHost.sample(3, study.id.description)
        XCTAssertEqual(try found(study.id.description, in: [study, odd]), [odd.id])
    }

    /// 重名时两台都给出来，让人选。
    func testTwoMacsWithTheSameNameAreBothFound() throws {
        let twins = [SavedHost.sample(3, "Mac mini"), .sample(4, "mac ｍｉｎｉ"), study]
        XCTAssertEqual(try found("Mac mini", in: twins), [.sample(3), .sample(4)])
        XCTAssertEqual(try found(DeviceID.sample(4).description, in: twins), [.sample(4)], "编号分得清")
    }

    // MARK: 拷给人用的

    func testTheCopiedLinkLeadsBackToTheSameMacEvenAfterARename() throws {
        let address = QuickLink.address(of: study.id), link = try XCTUnwrap(QuickLink(try XCTUnwrap(URL(string: address))))
        XCTAssertEqual(address, "\(QuickLink.scheme)://connect/\(study.id)")
        XCTAssertEqual(link.action, .connect)
        var renamed = study
        renamed.givenName = "工作室"
        XCTAssertEqual(link.hosts(in: [livingRoom, renamed, .sample(3, "书房的 Mac mini")]).map(\.id), [study.id])
    }

    /// 系统照 Info.plist 找应用，应用照常量认网址，两处写得不一样就谁也打不开。
    func testTheSystemKnowsWhoseLinkItIs() throws {
        let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Resources/PeaceDesk-Info.plist")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: file.path), "编译时用的是相对路径，要在工程目录里跑")
        let info = try XCTUnwrap(NSDictionary(contentsOf: file)), types = try XCTUnwrap(info["CFBundleURLTypes"] as? [[String: Any]])
        XCTAssertEqual(types.map { $0["CFBundleURLSchemes"] as? [String] }, [[QuickLink.scheme]])
        XCTAssertEqual(types.map { $0["CFBundleTypeRole"] as? String }, ["Viewer"])
    }
}
