import CryptoKit
import PeaceDeskHostKit
import PeaceDeskLink
import LocalAuthentication
import Synchronization
import XCTest
@testable import PeaceDeskControlKit

final class TerminalKeyTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-key-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    // MARK: 编码

    /// RFC 4251 §5 的例子。最高位是 1 时要补一个 0 字节，前导 0 要去掉，写错了 sshd 有时认、有时不认。
    func testMultiplePrecisionIntegersMatchTheStandard() {
        let examples: [([UInt8], [UInt8])] = [
            ([], [0, 0, 0, 0]),
            ([0, 0], [0, 0, 0, 0]),
            ([0x09, 0xA3, 0x78, 0xF9, 0xB2, 0xE3, 0x32, 0xA7], [0, 0, 0, 8, 0x09, 0xA3, 0x78, 0xF9, 0xB2, 0xE3, 0x32, 0xA7]),
            ([0x80], [0, 0, 0, 2, 0x00, 0x80]),
            ([0, 0, 0x7F, 0], [0, 0, 0, 2, 0x7F, 0]),
        ]
        for (number, encoded) in examples {
            var writer = SSHWriter()
            writer.integer(Data(number))
            XCTAssertEqual(Array(writer.data), encoded)
        }
    }

    func testReaderRefusesLengthsBeyondTheMessage() throws {
        for bytes: [UInt8] in [[], [0, 0, 0], [0, 0, 0, 2, 1], [0xFF, 0xFF, 0xFF, 0xFF, 1]] {
            var reader = SSHReader(Data(bytes))
            XCTAssertThrowsError(try reader.string(), "\(bytes)")
        }
        // 从中间切出来的 Data 下标不从 0 开始。
        var reader = SSHReader(Data([9, 9, 0, 0, 0, 1, 7, 5]).dropFirst(2))
        XCTAssertEqual(try reader.string(), Data([7]))
        XCTAssertEqual(try reader.byte(), 5)
        XCTAssertTrue(reader.isAtEnd)
    }

    // MARK: 公钥和签名

    func testPublicKeyLineIsAcceptedByOpenSSHAndByTheHost() throws {
        let key = TerminalKey.temporary(), file = folder.appendingPathComponent("key.pub")
        XCTAssertTrue(key.publicKeyLine.hasPrefix("ecdsa-sha2-nistp256 "))
        try Data((key.publicKeyLine + "\n").utf8).write(to: file)
        let listing = try TerminalCommand.output("/usr/bin/ssh-keygen", ["-l", "-f", file.path])
        XCTAssertTrue(listing.hasPrefix("256 SHA256:") && listing.contains("(ECDSA)"), listing)

        let device = try JSONDecoder().decode(DeviceID.self, from: JSONEncoder().encode(Data(repeating: 7, count: 32)))
        let authorized = AuthorizedKeys(url: folder.appendingPathComponent("authorized_keys"))
        try authorized.authorize(key.publicKeyLine, for: device)
        XCTAssertEqual(try authorized.authorizedKey(for: device), key.publicKeyLine, "被控端存下的要能直接和主控端的比较")
    }

    func testSignaturesAreValid() throws {
        let key = TerminalKey.temporary()
        let publicKey = try P256.Signing.PublicKey(x963Representation: Data(base64Encoded: String(key.publicKeyLine.split(separator: " ")[1]))!.suffix(65))
        for round in 0..<20 {
            let message = Data("message \(round)".utf8)
            let signature = try P256.Signing.ECDSASignature(rawRepresentation: rawSignature(from: key.sign(message)))
            XCTAssertTrue(publicKey.isValidSignature(signature, for: message))
        }
    }

    /// 两个数的开头决定要补 0 还是去 0。真签名里带前导 0 的很少见，碰不碰得到全看运气，所以直接给定。
    func testNumbersInSignaturesKeepTheirValue() throws {
        let publicKey = P256.Signing.PrivateKey().publicKey
        let beginnings: [[UInt8]] = [[0x01], [0x80], [0, 0x01], [0, 0x80], [0, 0, 0xFF]]
        for first in beginnings {
            for second in beginnings {
                let raw = Data(first + Array(repeating: 5, count: 32 - first.count) + second + Array(repeating: 9, count: 32 - second.count))
                let key = TerminalKey(publicKey: publicKey) { { _ in try P256.Signing.ECDSASignature(rawRepresentation: raw) } }
                XCTAssertEqual(try rawSignature(from: key.sign(Data([1]))), raw, "\(first) \(second)")
            }
        }
    }

    /// 按 RFC 5656 §3.1.2 拆开，补齐成 CryptoKit 用的 64 字节。
    private func rawSignature(from encoded: Data) throws -> Data {
        var outer = SSHReader(encoded)
        XCTAssertEqual(try outer.string(), Data("ecdsa-sha2-nistp256".utf8))
        var inner = SSHReader(try outer.string())
        XCTAssertTrue(outer.isAtEnd)
        var raw = Data()
        for _ in 0..<2 {
            let number = try inner.string()
            raw += Data(repeating: 0, count: max(0, 32 - number.count)) + number.suffix(32)
        }
        XCTAssertTrue(inner.isAtEnd)
        return raw
    }

    // MARK: 指纹

    /// 每次应用启动只问一次。
    func testUnlockingHappensOnceAndIsReused() throws {
        let prompts = Mutex(0), key = P256.Signing.PrivateKey()
        let terminalKey = TerminalKey(publicKey: key.publicKey) {
            prompts.withLock { $0 += 1 }
            return { try key.signature(for: $0) }
        }
        XCTAssertEqual(prompts.withLock { $0 }, 0, "没用到之前不能弹")
        for _ in 0..<5 { _ = try terminalKey.sign(Data([1])) }
        XCTAssertEqual(prompts.withLock { $0 }, 1)
    }

    /// 几个标签页一起重连时只弹一个框。用户点了取消，排在后面的就一起作罢，不能一个接一个地弹。
    func testCancellingOnePromptCancelsTheOnesWaitingBehindIt() throws {
        let prompts = Mutex(0), key = P256.Signing.PrivateKey(), asked = DispatchSemaphore(value: 0), answer = DispatchSemaphore(value: 0)
        let terminalKey = TerminalKey(publicKey: key.publicKey) {
            let count = prompts.withLock { $0 += 1; return $0 }
            return { data in
                guard count == 1 else { return try key.signature(for: data) }
                asked.signal()
                answer.wait()
                throw LAError(.userCancel)
            }
        }
        let refused = Mutex(0), started = DispatchSemaphore(value: 0), group = DispatchGroup()
        for _ in 0..<4 {
            DispatchQueue.global().async(group: group) {
                started.signal()
                if (try? terminalKey.sign(Data([1]))) == nil { refused.withLock { $0 += 1 } }
            }
        }
        asked.wait()
        for _ in 0..<4 { started.wait() }
        // 四个都跑起来了，再留点时间让后三个排到锁前面。
        Thread.sleep(forTimeInterval: 0.2)
        answer.signal()
        group.wait()
        XCTAssertEqual(refused.withLock { $0 }, 4)
        XCTAssertEqual(prompts.withLock { $0 }, 1)
        // 之后用户点「重试」，要能重新弹。
        _ = try terminalKey.sign(Data([1]))
        XCTAssertEqual(prompts.withLock { $0 }, 2)
    }

    /// 用过的授权失效了（例如系统的认证服务重启过）要当场重新问一次，不能让登录莫名失败。
    func testExpiredUnlockAsksAgainOnce() throws {
        let prompts = Mutex(0), key = P256.Signing.PrivateKey()
        let terminalKey = TerminalKey(publicKey: key.publicKey) {
            prompts.withLock { $0 += 1 }
            var uses = 0
            return { data in
                uses += 1
                if uses > 2 { throw LAError(.invalidContext) }
                return try key.signature(for: data)
            }
        }
        for _ in 0..<3 { _ = try terminalKey.sign(Data([1])) }
        XCTAssertEqual(prompts.withLock { $0 }, 2)
    }

    // MARK: 安全芯片

    func testKeyIsCreatedOnceAndKeptPrivate() throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let file = folder.appendingPathComponent("PeaceDesk/terminal-key")
        let key = try TerminalKey.loadOrCreate(at: file)
        XCTAssertEqual(try TerminalKey.loadOrCreate(at: file).publicKeyLine, key.publicKeyLine)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
    }

    /// 同一账号下的别的程序读到密钥文件，也不能悄悄拿它签名。`interactionNotAllowed` 保证这里绝不会弹框。
    func testStolenKeyFileCannotSignSilently() throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let file = folder.appendingPathComponent("terminal-key")
        _ = try TerminalKey.loadOrCreate(at: file)
        let silent = LAContext()
        silent.interactionNotAllowed = true
        let stolen = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: Data(contentsOf: file), authenticationContext: silent)
        XCTAssertThrowsError(try stolen.signature(for: Data([1]))) { XCTAssertEqual(($0 as? LAError)?.code, .notInteractive, "\($0)") }
    }

    /// 坏了就报错。悄悄换一把新的，免密登录会莫名失效，原来的授权行也没人清理。
    func testDamagedOrUnreadableKeyFileIsReportedAndKept() throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let file = folder.appendingPathComponent("terminal-key")
        try Data("garbage".utf8).write(to: file)
        XCTAssertThrowsError(try TerminalKey.loadOrCreate(at: file))
        XCTAssertEqual(try Data(contentsOf: file), Data("garbage".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        XCTAssertThrowsError(try TerminalKey.loadOrCreate(at: file))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: file), Data("garbage".utf8))
    }
}
