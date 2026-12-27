import PeaceDeskCore
import PeaceDeskLink
import LocalAuthentication
import XCTest
@testable import PeaceDeskControlKit

final class SavedPasswordsTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private let owner = StandInOwner(), mini = DeviceID.sample(1), studio = DeviceID.sample(2)
    private var passwords: SavedPasswords { SavedPasswords(folder: folder, system: owner.system) }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-passwords-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func seal(_ text: String, of userName: String = "someone", on host: DeviceID? = nil) async throws -> SealedPassword {
        try await passwords.seal(XCTUnwrap(HostPassword(text)), of: userName, on: host ?? mini)
    }

    // MARK: 密码

    func testOnlyPasswordsTheLockScreenAcceptsAreTaken() throws {
        for text in ["1", "open sesame", "密码🔑é", String(repeating: "长", count: 85)] {
            XCTAssertEqual(try XCTUnwrap(HostPassword(text), text).message, .unlock(password: Data(text.utf8)))
        }
        for text in ["", "两\n行", "a\tb", "a\0b", "a\u{7F}", String(repeating: "a", count: 257), String(repeating: "长", count: 86)] {
            XCTAssertNil(HostPassword(text), "\(text.utf8.count)")
        }
    }

    func testPaddedPasswordsAreAllTheSameLengthAndComeBack() throws {
        for text in ["1", "密码", String(repeating: "a", count: 256)] {
            let padded = try XCTUnwrap(HostPassword(text)).padded()
            XCTAssertEqual(padded.count, 256)
            XCTAssertEqual(HostPassword(padded: padded)?.message, .unlock(password: Data(text.utf8)))
        }
        // 解开以后是什么都不能崩。
        for padded in [Data(), Data(count: 256), Data(repeating: 1, count: 257)] { XCTAssertNil(HostPassword(padded: padded)) }
        XCTAssertEqual(HostPassword(padded: Data([9, 9, 65, 66, 0, 67]).dropFirst(2))?.message, .unlock(password: Data("AB".utf8)), "从中间切出来的 Data 下标不从 0 开始")
    }

    func testWipingLeavesOnlyZeros() {
        var secret = Data("open sesame".utf8)
        secret.wipe()
        XCTAssertEqual(secret, Data(count: 11))
        var empty = Data()
        empty.wipe()
    }

    // MARK: 封好和打开

    func testSavingNeverAsksAndOpeningAlwaysDoes() async throws {
        let sealed = try await seal("open sesame")
        XCTAssertEqual(owner.timesAsked, 0, "存的时候不弹指纹")
        for round in 1...2 {
            let password = try await passwords.open(sealed, of: "someone", on: mini, reason: "解锁")
            XCTAssertEqual(password.message, .unlock(password: Data("open sesame".utf8)))
            XCTAssertEqual(owner.timesAsked, round, "每次取都要按")
        }
    }

    func testNothingComesOutWithoutTheOwner() async throws {
        let sealed = try await seal("open sesame")
        owner.refusal = .userCancel
        do {
            _ = try await passwords.open(sealed, of: "someone", on: mini, reason: "解锁")
            XCTFail("没按指纹也打开了")
        } catch { XCTAssertEqual((error as? LAError)?.code, .userCancel) }
        XCTAssertEqual(owner.timesOpened, 0)
    }

    /// 挪到别的 Mac 名下、别的账号名下都解不开，密码就不会被送错地方。改过一点也解不开。
    func testAPasswordOnlyOpensForItsOwnMacAndAccount() async throws {
        let sealed = try await seal("open sesame"), other = try await seal("another")
        var changed = sealed, swapped = sealed, mixed = sealed
        changed.box[changed.box.count - 1] ^= 1
        swapped.temporaryKey = other.temporaryKey
        mixed.key = other.key
        let wrong: [(SealedPassword, String, DeviceID)] = [
            (sealed, "someone", studio), (sealed, "somebody", mini), (sealed, "", mini), (changed, "someone", mini), (swapped, "someone", mini), (mixed, "someone", mini),
            (SealedPassword(key: Data(), temporaryKey: Data(), box: Data()), "someone", mini),
        ]
        for (index, (sealed, userName, host)) in wrong.enumerated() {
            do {
                _ = try await passwords.open(sealed, of: userName, on: host, reason: "解锁")
                XCTFail("第 \(index) 种也打开了")
            } catch {}
        }
        let password = try await passwords.open(sealed, of: "someone", on: mini, reason: "解锁")
        XCTAssertEqual(password.message, .unlock(password: Data("open sesame".utf8)))
    }

    func testTheSizeDoesNotTellHowLongThePasswordIs() async throws {
        let short = try await seal("1"), long = try await seal(String(repeating: "a", count: 256)), again = try await seal("1")
        XCTAssertEqual(short.box.count, long.box.count)
        XCTAssertNotEqual(short.box, again.box)
        XCTAssertNotEqual(short.key, again.key, "每次存都换一把钥匙")
    }

    // MARK: 连接时按过的那次指纹

    func testAnEarlierConfirmationIsUsedWithoutAsking() async throws {
        let sealed = try await seal("open sesame"), earlier = OwnerConfirmation(context: LAContext())
        let password = try await passwords.open(sealed, of: "someone", on: mini, reason: "解锁", earlier: earlier)
        XCTAssertEqual(password.message, .unlock(password: Data("open sesame".utf8)))
        owner.isForgotten = true
        do {
            _ = try await passwords.open(sealed, of: "someone", on: mini, reason: "解锁", earlier: earlier)
            XCTFail("不算数的也打开了")
        } catch { XCTAssertEqual((error as? LAError)?.code, .notInteractive) }
        XCTAssertEqual(owner.timesAsked, 0, "用不上就算了，不能再弹一次")
        XCTAssertFalse(earlier.context.interactionNotAllowed, "连接用的身份还拿着它")
    }

    func testOnlyAConfirmationFromThisVeryClickCounts() {
        let passwords = passwords, now = ContinuousClock.now
        XCTAssertNil(passwords.confirmation(since: now - .seconds(600)))
        passwords.ownerConfirmed(OwnerConfirmation(context: LAContext(), at: now - .seconds(10)))
        XCTAssertNotNil(passwords.confirmation(since: now - .seconds(20)))
        XCTAssertNil(passwords.confirmation(since: now - .seconds(5)), "点之前按的，是为了别的事")
        passwords.ownerConfirmed(OwnerConfirmation(context: LAContext(), at: now - .seconds(61)))
        XCTAssertNil(passwords.confirmation(since: now - .seconds(600)), "过了一分钟，人可能已经走开了")
    }

    // MARK: 放在哪里

    func testFilesHoldNothingReadableAndBelongToThisUserOnly() async throws {
        let passwords = passwords
        XCTAssertEqual(passwords.record(of: mini), .init(), "没存过")
        let record = SavedPasswords.Record(userName: "someone", password: try await seal("open sesame"), isProven: true, unlocksByHand: 2)
        try passwords.save(record, of: mini)
        XCTAssertEqual(passwords.record(of: mini), record)
        XCTAssertEqual(passwords.record(of: studio), .init(), "一台一个文件")

        let kept = folder.appending(path: "passwords"), names = try FileManager.default.contentsOfDirectory(atPath: kept.path)
        XCTAssertEqual(names.count, 1)
        let file = kept.appending(path: try XCTUnwrap(names.first)), text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        for secret in ["open sesame", Data("open sesame".utf8).base64EncodedString()] { XCTAssertFalse(text.contains(secret)) }
        func mode(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
        XCTAssertEqual(try mode(kept), 0o700)
        XCTAssertEqual(try mode(file), 0o600)
    }

    func testForgettingLeavesNothingBehind() async throws {
        let passwords = passwords
        XCTAssertNoThrow(try passwords.forget(mini), "没存过也能忘")
        for host in [mini, studio] { try passwords.save(.init(userName: "someone", password: try await seal("open sesame", on: host)), of: host) }
        try passwords.forget(mini)
        XCTAssertEqual(passwords.record(of: mini), .init())
        XCTAssertNotNil(passwords.record(of: studio).password)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "passwords").path).count, 1)
    }

    func testABrokenFileCountsAsNothingSaved() throws {
        let passwords = passwords
        try passwords.save(.init(userName: "someone"), of: mini)
        let kept = folder.appending(path: "passwords"), file = kept.appending(path: try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: kept.path).first))
        try Data("{\"userName\":".utf8).write(to: file)
        XCTAssertEqual(passwords.record(of: mini), .init())
        XCTAssertNoThrow(try passwords.save(.init(userName: "someone"), of: mini))
    }
}
