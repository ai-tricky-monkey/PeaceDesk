import CryptoKit
import PeaceDeskLink
import XCTest
@testable import PeaceDeskHostKit

/// 全部在临时目录里测，绝不碰 ~/.ssh。
final class RemoteLoginAuthorizedKeysTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var file: URL { folder.appendingPathComponent(".ssh/authorized_keys") }
    private var keys: AuthorizedKeys { AuthorizedKeys(url: file) }
    private let laptop = remoteLoginDevice(0xAB), tablet = remoteLoginDevice(0xCD)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-keys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func write(_ content: Data, mode: Int = 0o600) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try content.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }

    private func mode(of url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    private func ownLine(_ key: String, _ device: DeviceID) -> String {
        "restrict,pty,port-forwarding \(key) peacedesk:\(device.raw.map { String(format: "%02x", $0) }.joined())"
    }

    func testFirstAuthorizationCreatesPrivateFileThatOpenSSHUnderstands() throws {
        let key = remoteLoginPublicKey()
        try keys.authorize(key, for: laptop)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), ownLine(key, laptop) + "\n")
        XCTAssertEqual(try mode(of: file), 0o600)
        XCTAssertEqual(try mode(of: file.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try keys.authorizedKey(for: laptop), key)
        XCTAssertNil(try keys.authorizedKey(for: tablet))
        // 让真正的 OpenSSH 读一遍，选项、类型和公钥都要认得出。
        let fingerprint = Data(SHA256.hash(data: Data(base64Encoded: String(key.split(separator: " ")[1]))!)).base64EncodedString().replacingOccurrences(of: "=", with: "")
        XCTAssertTrue(try remoteLoginOutput("/usr/bin/ssh-keygen", "-l", "-f", file.path).contains("SHA256:" + fingerprint))
    }

    /// 别人的行一个字节都不能动：注释、空行、Windows 换行、不是 UTF-8 的备注都要原样留下。
    func testOtherLinesSurviveByteForByte() throws {
        var others = Data("# 家里的钥匙\n\nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB home\r\n".utf8)
        others.append(contentsOf: Data("ssh-rsa AAAAB3NzaC1yc2E ".utf8) + [0xC4, 0xE3, 0xBA, 0xC3, 0x0A])
        try write(others)
        let key = remoteLoginPublicKey()
        try keys.authorize(key, for: laptop)
        XCTAssertEqual(try Data(contentsOf: file), others + Data((ownLine(key, laptop) + "\n").utf8))
        try keys.revoke(laptop)
        XCTAssertEqual(try Data(contentsOf: file), others)
    }

    /// 最后一行没有换行时，直接追加会把两把钥匙粘成一行，两把都失效。
    func testMissingFinalNewlineDoesNotGlueTwoKeysTogether() throws {
        try write(Data("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB home".utf8))
        let key = remoteLoginPublicKey()
        try keys.authorize(key, for: laptop)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB home\n" + ownLine(key, laptop) + "\n")
    }

    func testNewKeyReplacesTheOldLineInPlace() throws {
        let old = remoteLoginPublicKey(), new = remoteLoginPublicKey(), other = remoteLoginPublicKey()
        try keys.authorize(old, for: laptop)
        try keys.authorize(other, for: tablet)
        try keys.authorize(new, for: laptop)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), ownLine(new, laptop) + "\n" + ownLine(other, tablet) + "\n")
        XCTAssertEqual(try keys.authorizedKey(for: laptop), new)
    }

    /// 旧版写的那一行只许开终端。要认得出来，好让人再授权一次；同一把钥匙再授权，也要换成新的一行。
    func testALineFromTheOneOneVersionIsReplacedByAuthorizingAgain() throws {
        let key = remoteLoginPublicKey(), old = ownLine(key, laptop).replacingOccurrences(of: ",port-forwarding", with: "")
        XCTAssertFalse(try keys.allowsForwarding(for: laptop), "还没授权过")
        try write(Data((old + "\n").utf8))
        XCTAssertEqual(try keys.authorizedKey(for: laptop), key, "照样能开终端")
        XCTAssertFalse(try keys.allowsForwarding(for: laptop))
        try keys.authorize(key, for: laptop)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), ownLine(key, laptop) + "\n")
        XCTAssertTrue(try keys.allowsForwarding(for: laptop))
        XCTAssertFalse(try keys.allowsForwarding(for: tablet))
    }

    /// 用户可能自己改过这一行。照系统的读法：从左到右，后写的说了算，不分大小写。
    func testForwardingIsJudgedTheWayTheSystemReadsTheLine() throws {
        let key = remoteLoginPublicKey(), id = laptop.raw.map { String(format: "%02x", $0) }.joined()
        let lines: [(options: String, isAllowed: Bool)] = [
            ("", true), ("restrict ", false), ("restrict,pty,port-forwarding ", true), ("RESTRICT,Port-Forwarding ", true), ("port-forwarding,restrict,pty ", false),
            ("no-port-forwarding ", false), ("from=\"10.0.0.0/8, 192.0.2.0/24\",restrict,pty ", false), ("from=\"10.0.0.0/8\",restrict,port-forwarding ", true), ("pty ", true)
        ]
        for line in lines {
            try write(Data("\(line.options)\(key) peacedesk:\(id)\n".utf8))
            XCTAssertEqual(try keys.allowsForwarding(for: laptop), line.isAllowed, line.options)
        }
    }

    func testAuthorizingTheSameKeyAgainLeavesTheFileAlone() throws {
        let key = remoteLoginPublicKey()
        try keys.authorize(key, for: laptop)
        let before = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
        try keys.authorize(key, for: laptop)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int, before)
    }

    /// 撤销只认行尾的编号：用户给这行加过选项、复制过一份、用编辑器换过换行符，都必须删干净，否则取消配对后还能登录。
    func testRevokeRemovesEveryLineOfTheDeviceAndNothingElse() throws {
        let mine = remoteLoginPublicKey(), other = remoteLoginPublicKey(), id = laptop.raw.map { String(format: "%02x", $0) }.joined()
        let kept = ["# peacedesk:\(id) 这是注释", ownLine(other, tablet), "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB peacedesk:\(id)-old"]
        let removed = [ownLine(mine, laptop), "from=\"10.0.0.0/8\",restrict,pty \(mine)\tpeacedesk:\(id)\r", "  \(mine) peacedesk:\(id)  "]
        try write(Data((zip(kept, removed).flatMap { [$0, $1] }.joined(separator: "\n") + "\n").utf8))
        try keys.revoke(laptop)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), kept.joined(separator: "\n") + "\n")
        XCTAssertNil(try keys.authorizedKey(for: laptop))
        XCTAssertEqual(try keys.authorizedKey(for: tablet), other)
    }

    /// 卸载时一把都不能漏。以前取消配对没收回来的，名单里已经没有它了，只有这里还看得到。
    func testEveryDeviceWithAKeyIsFoundAndNobodyElse() throws {
        XCTAssertEqual(try keys.devices(), [], "没有这个文件")
        let id = laptop.raw.map { String(format: "%02x", $0) }.joined()
        let others = Data(["# peacedesk:\(id) 这是注释", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB home\r", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB peacedesk:\(id)-old",
                           "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB peacedesk:\(id.uppercased())", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB peacedesk:\(id.dropLast(2))",
                           "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB peacedesk:", "", "ssh-rsa AAAAB3NzaC1yc2E "].joined(separator: "\n").utf8) + [0xC4, 0xE3, 0xBA, 0xC3, 0x0A]
        try write(others)
        XCTAssertEqual(try keys.devices(), [])
        for device in [laptop, tablet] { try keys.authorize(remoteLoginPublicKey(), for: device) }
        XCTAssertEqual(try keys.devices(), [laptop, tablet])
        for device in try keys.devices() { try keys.revoke(device) }
        XCTAssertEqual(try Data(contentsOf: file), others, "别人的一个字节都不变")
        XCTAssertEqual(try keys.devices(), [])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        XCTAssertThrowsError(try keys.devices(), "看不了，不等于没有")
    }

    func testRevokeWithoutAFileCreatesNothing() throws {
        try keys.revoke(laptop)
        XCTAssertNil(try keys.authorizedKey(for: laptop))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    /// 对方给的备注和选项都不落盘，写进文件的每个字节都是自己拼的。
    func testCommentFromTheOtherSideIsNotWritten() throws {
        let key = remoteLoginPublicKey()
        try keys.authorize(key + " command=\"rm -rf\" # x", for: laptop)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), ownLine(key, laptop) + "\n")
    }

    func testMalformedKeysAreRefusedAndTheFileStaysUntouched() throws {
        let original = Data("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB home\n".utf8)
        try write(original)
        let good = remoteLoginPublicKey(), blob = Data(base64Encoded: String(good.split(separator: " ")[1]))!
        func line(_ blob: Data) -> String { "ecdsa-sha2-nistp256 " + blob.base64EncodedString() }
        var offCurve = blob, wrongCurve = blob, compressed = blob
        offCurve[offCurve.endIndex - 1] ^= 1
        wrongCurve[30] ^= 1
        compressed[39] = 2
        let bad: [String: String] = [
            "空": "",
            "换行注入": good + "\nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB evil",
            "回车注入": good + "\rssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB evil",
            "前面带选项": "command=\"/bin/sh\" " + good,
            "别的类型": "ssh-ed25519 " + good.split(separator: " ")[1],
            "没有公钥": "ecdsa-sha2-nistp256",
            "不是 base64": "ecdsa-sha2-nistp256 ????",
            "后面多一个字节": line(blob + [0]),
            "少一个字节": line(blob.dropLast()),
            "不在曲线上": line(offCurve),
            "曲线名不对": line(wrongCurve),
            "压缩格式的点": line(compressed),
            "太长": good + " " + String(repeating: "x", count: 10_000),
        ]
        for (reason, key) in bad {
            XCTAssertThrowsError(try keys.authorize(key, for: laptop), reason)
            XCTAssertEqual(try Data(contentsOf: file), original, reason)
        }
    }

    /// 用 dotfiles 仓库管理配置的人，这里常是符号链接：改真实文件，链接留着。
    func testSymbolicLinkIsFollowedNotReplaced() throws {
        let real = folder.appendingPathComponent("dotfiles/keys"), key = remoteLoginPublicKey()
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        for existing in [true, false] {
            if existing { try Data("# mine\n".utf8).write(to: real) } else { try FileManager.default.removeItem(at: real) }
            try? FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "../dotfiles/keys")
            try keys.authorize(key, for: laptop)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: file.path), "../dotfiles/keys")
            XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), (existing ? "# mine\n" : "") + ownLine(key, laptop) + "\n")
        }
    }

    /// 读不了就报错。当成空文件处理的话，用户原有的钥匙会被整个覆盖掉。
    func testUnreadableFileIsReportedNotOverwritten() throws {
        let original = Data("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB home\n".utf8)
        try write(original, mode: 0o000)
        XCTAssertThrowsError(try keys.authorize(remoteLoginPublicKey(), for: laptop))
        XCTAssertThrowsError(try keys.revoke(laptop))
        XCTAssertThrowsError(try keys.authorizedKey(for: laptop))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testExistingPermissionsAreKept() throws {
        try write(Data("# mine\n".utf8), mode: 0o644)
        try keys.authorize(remoteLoginPublicKey(), for: laptop)
        XCTAssertEqual(try mode(of: file), 0o644)
    }

    /// 菜单里在授权、命令行里在移除设备时，后写的不能把先写的盖掉。
    func testSimultaneousChangesDoNotLoseEachOther() throws {
        let devices = (1...12).map { remoteLoginDevice(UInt8($0)) }, keys = keys
        for device in devices.prefix(6) { try keys.authorize(remoteLoginPublicKey(), for: device) }
        DispatchQueue.concurrentPerform(iterations: 12) { index in
            do {
                if index < 6 { try keys.revoke(devices[index]) } else { try keys.authorize(remoteLoginPublicKey(), for: devices[index]) }
            } catch { XCTFail("\(error)") }
        }
        XCTAssertEqual(try devices.map { try keys.authorizedKey(for: $0) != nil }, Array(repeating: false, count: 6) + Array(repeating: true, count: 6))
    }
}

func remoteLoginDevice(_ byte: UInt8) -> DeviceID {
    try! JSONDecoder().decode(DeviceID.self, from: JSONEncoder().encode(Data(repeating: byte, count: 32)))
}

func remoteLoginPublicKey() -> String {
    func field(_ data: Data) -> Data { withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data }
    let blob = field(Data("ecdsa-sha2-nistp256".utf8)) + field(Data("nistp256".utf8)) + field(P256.Signing.PrivateKey().publicKey.x963Representation)
    return "ecdsa-sha2-nistp256 " + blob.base64EncodedString()
}

func remoteLoginOutput(_ executable: String, _ arguments: String...) throws -> String {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: output, as: UTF8.self)
}
