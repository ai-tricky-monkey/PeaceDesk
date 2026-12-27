import CryptoKit
import XCTest
@testable import PeaceDeskControlKit

/// 用系统自带的 ssh-add、ssh-keygen 对着真实套接字验证。钥匙都是软件的，不会弹指纹框。
final class TerminalAgentTests: XCTestCase {
    private let key = TerminalKey.temporary()
    private var folder = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func startAgent(_ key: TerminalKey? = nil) throws -> SSHAgent {
        let agent = try SSHAgent(key: key ?? self.key, in: folder)
        addTeardownBlock { agent.stop() }
        return agent
    }

    private func run(_ executable: String, _ arguments: [String], with agent: SSHAgent, admitted: Bool = true, input: Data = Data()) throws -> TerminalCommand.Result {
        try TerminalCommand.run(executable, arguments, environment: ["SSH_AUTH_SOCK": agent.socketPath], input: input) { process in
            if admitted { try agent.startClient { try process.run(); return process.processIdentifier } } else { try process.run() }
        }
    }

    /// 一条开着不断的连接，用来在应答之前或之后做别的事。
    private func openConnection(to agent: SSHAgent) throws -> (process: Process, input: FileHandle, output: FileHandle) {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        process.arguments = ["-U", agent.socketPath]
        process.standardInput = input
        process.standardOutput = output
        try agent.startClient { try process.run(); return process.processIdentifier }
        addTeardownBlock {
            process.terminate()
            process.waitUntilExit()
        }
        return (process, input.fileHandleForWriting, output.fileHandleForReading)
    }

    /// 签名时停下来等，像在等用户按指纹。
    private func keyWaitingForFingerprint() -> (key: TerminalKey, asked: DispatchSemaphore, answer: DispatchSemaphore) {
        let asked = DispatchSemaphore(value: 0), answer = DispatchSemaphore(value: 0), software = P256.Signing.PrivateKey()
        return (TerminalKey(publicKey: software.publicKey) { asked.signal(); answer.wait(); return { try software.signature(for: $0) } }, asked, answer)
    }

    private func frame(_ body: Data) -> Data {
        var writer = SSHWriter()
        writer.string(body)
        return writer.data
    }

    private func signRequest(_ blob: Data, _ data: Data) -> Data {
        var writer = SSHWriter()
        writer.byte(13)
        writer.string(blob)
        writer.string(data)
        writer.number(0)
        return writer.data
    }

    // MARK: 真实的 OpenSSH 工具

    func testOpenSSHListsExactlyOurKey() throws {
        let result = try run("/usr/bin/ssh-add", ["-L"], with: startAgent())
        XCTAssertEqual(result.status, 0, result.text)
        XCTAssertEqual(result.text.split(separator: "\n").map { $0.split(separator: " ").prefix(2).joined(separator: " ") }, [key.publicKeyLine])
    }

    func testOpenSSHAcceptsOurSignatures() throws {
        let agent = try startAgent(), content = Data("内容".utf8)
        let document = folder.appendingPathComponent("document"), signers = folder.appendingPathComponent("signers")
        try Data("me \(key.publicKeyLine)\n".utf8).write(to: signers)
        try content.write(to: document)
        let signing = try run("/usr/bin/ssh-keygen", ["-Y", "sign", "-f", agent.publicKeyPath, "-n", "file", document.path], with: agent)
        XCTAssertEqual(signing.status, 0, signing.text)
        let check = ["-Y", "verify", "-f", signers.path, "-I", "me", "-n", "file", "-s", document.path + ".sig"]
        XCTAssertEqual(try TerminalCommand.run("/usr/bin/ssh-keygen", check, input: content).status, 0)
        XCTAssertNotEqual(try TerminalCommand.run("/usr/bin/ssh-keygen", check, input: content + [0]).status, 0)
    }

    // MARK: 只认自己启动的进程

    /// 同一账号下别的程序找得到这个套接字，但什么都问不出来。
    func testProcessesWeDidNotStartGetNothing() throws {
        let agent = try startAgent()
        let stranger = try run("/usr/bin/ssh-add", ["-L"], with: agent, admitted: false)
        XCTAssertNotEqual(stranger.status, 0)
        XCTAssertFalse(stranger.text.contains("ecdsa"), stranger.text)
        // 我们启动的进程再开的子进程也不算。
        let grandchild = try run("/bin/sh", ["-c", "/usr/bin/ssh-add -L; exit $?"], with: agent)
        XCTAssertNotEqual(grandchild.status, 0)
        XCTAssertFalse(grandchild.text.contains("ecdsa"), grandchild.text)
        XCTAssertEqual(try run("/bin/sh", ["-c", "exec /usr/bin/ssh-add -L"], with: agent).status, 0, "换成同一个进程就该认得")
    }

    /// 进程号会被系统重复使用，进程结束后要立刻除名。
    func testEndedProcessLosesAccess() throws {
        let agent = try startAgent()
        let result = try TerminalCommand.run("/bin/sh", ["-c", "read line; exec /usr/bin/ssh-add -L"], environment: ["SSH_AUTH_SOCK": agent.socketPath], input: Data("go\n".utf8)) { process in
            let pid = try agent.startClient { try process.run(); return process.processIdentifier }
            agent.endClient(pid)
        }
        XCTAssertNotEqual(result.status, 0)
        XCTAssertFalse(result.text.contains("ecdsa"), result.text)
    }

    // MARK: 协议

    func testOnlyListingAndSigningAreAnswered() throws {
        let agent = try startAgent()
        XCTAssertEqual(agent.reply(to: Data([11])).first, 12)
        XCTAssertEqual(agent.reply(to: signRequest(key.publicKeyBlob, Data([1]))).first, 14)
        for type in UInt8.min...UInt8.max where type != 11 && type != 13 {
            XCTAssertEqual(agent.reply(to: Data([type]) + Data(repeating: 0, count: 8)), Data([5]), "请求 \(type)")
        }
    }

    func testMalformedRequestsAreRefused() throws {
        let agent = try startAgent(), good = signRequest(key.publicKeyBlob, Data([1, 2, 3]))
        XCTAssertEqual(agent.reply(to: Data()), Data([5]))
        XCTAssertEqual(agent.reply(to: Data([11, 0])), Data([5]))
        XCTAssertEqual(agent.reply(to: signRequest(TerminalKey.temporary().publicKeyBlob, Data([1]))), Data([5]), "不是这把钥匙")
        XCTAssertEqual(agent.reply(to: good + [0]), Data([5]))
        for count in 0..<good.count { XCTAssertEqual(agent.reply(to: good.prefix(count)), Data([5]), "截断到 \(count)") }
    }

    func testSeveralRequestsOnOneConnectionAndOversizedOnesAreDropped() throws {
        let agent = try startAgent()
        let two = try run("/usr/bin/nc", ["-U", agent.socketPath], with: agent, input: frame(Data([11])) + frame(Data([99])))
        XCTAssertEqual(two.data, frame(agent.reply(to: Data([11]))) + frame(Data([5])))
        for header: [UInt8] in [[0, 0, 0, 0], [0, 1, 0, 1]] {
            let result = try run("/usr/bin/nc", ["-U", agent.socketPath], with: agent, input: Data(header) + Data(repeating: 11, count: 64))
            XCTAssertEqual(result.data, Data(), "\(header)")
        }
    }

    // MARK: 不拖累应用

    /// 一个标签页在等指纹时，另一个标签页的 ssh 照样能问到公钥。
    func testWaitingForAFingerprintDoesNotBlockOtherConnections() throws {
        let slow = keyWaitingForFingerprint(), agent = try startAgent(slow.key), waiting = try openConnection(to: agent)
        try waiting.input.write(contentsOf: frame(signRequest(slow.key.publicKeyBlob, Data([1]))))
        slow.asked.wait()
        XCTAssertEqual(try run("/usr/bin/ssh-add", ["-L"], with: agent).status, 0)
        slow.answer.signal()
        XCTAssertEqual(waiting.output.readData(ofLength: 5).last, 14)
    }

    /// 用户按指纹之前窗口就关了：往断开的套接字写会收到 SIGPIPE，默认会杀掉整个应用。
    func testClientLeavingBeforeTheAnswerDoesNotKillTheApp() throws {
        let previous = signal(SIGPIPE, SIG_DFL)
        defer { signal(SIGPIPE, previous) }
        let slow = keyWaitingForFingerprint(), agent = try startAgent(slow.key), leaving = try openConnection(to: agent)
        try leaving.input.write(contentsOf: frame(signRequest(slow.key.publicKeyBlob, Data([1]))))
        slow.asked.wait()
        leaving.process.terminate()
        leaving.process.waitUntilExit()
        slow.answer.signal()
        XCTAssertEqual(try run("/usr/bin/ssh-add", ["-L"], with: agent).status, 0)
    }

    // MARK: 目录

    func testFolderIsPrivateAndRemovedWhenStopped() throws {
        let agent = try startAgent(), folder = agent.folder.path, manager = FileManager.default
        XCTAssertEqual(try manager.attributesOfItem(atPath: folder)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try manager.attributesOfItem(atPath: agent.publicKeyPath)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try String(contentsOfFile: agent.publicKeyPath, encoding: .utf8).hasPrefix(key.publicKeyLine), true)
        agent.stop()
        XCTAssertFalse(manager.fileExists(atPath: folder))
        agent.stop()
    }

    func testForgottenAgentCleansUp() throws {
        var agent: SSHAgent? = try SSHAgent(key: key, in: folder)
        let folder = try XCTUnwrap(agent).folder.path
        agent = nil
        for _ in 0..<100 where FileManager.default.fileExists(atPath: folder) { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
    }

    /// 停掉时还连着的 ssh 要立刻断开，不能留一个线程永远等在那里。
    func testStoppingDisconnectsClients() throws {
        let agent = try startAgent(), connection = try openConnection(to: agent)
        try connection.input.write(contentsOf: frame(Data([99])))
        XCTAssertEqual(connection.output.readData(ofLength: 5), frame(Data([5])))
        agent.stop()
        XCTAssertEqual(connection.output.readDataToEndOfFile(), Data())
    }

    /// 套接字路径上限 104 字节，超过时 `bind` 会悄悄截断，绑到别的文件名上。
    func testPathsTooLongForASocketAreReported() throws {
        let parent = folder.appendingPathComponent(String(repeating: "x", count: 80))
        XCTAssertThrowsError(try SSHAgent(key: key, in: parent))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), [])
    }

    /// ssh 会把选项里的 `%h`、`${HOME}` 换成别的内容，到另一个地方去找套接字和主机指纹。
    func testPathsThatSSHWouldReadDifferentlyAreRefused() throws {
        for name in ["a%h", "a${HOME}", "a\"b", "a\\b", "a\nb"] {
            let parent = folder.appendingPathComponent(name)
            XCTAssertThrowsError(try SSHAgent(key: key, in: parent), name)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), [], name)
        }
    }

    /// 崩溃或强制退出时没机会清理，下次启动要收拾干净；别的 PeaceDesk 正在用的不能动。
    func testLeftoversOfDeadProcessesAreRemoved() throws {
        for name in ["2000000000-A", "1-A", "notes"] { try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true) }
        let agent = try startAgent()
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)), ["1-A", "notes", agent.folder.lastPathComponent])
    }

    func testAnotherAgentInTheSameAppLeavesTheFirstAlone() throws {
        let first = try startAgent(), second = try startAgent()
        XCTAssertEqual(try run("/usr/bin/ssh-add", ["-L"], with: first).status, 0)
        second.stop()
        XCTAssertEqual(try run("/usr/bin/ssh-add", ["-L"], with: first).status, 0)
    }
}

/// 跑一条真实的系统命令，等它结束。
enum TerminalCommand {
    struct Result {
        let status: Int32
        let data: Data
        var text: String { String(decoding: data, as: UTF8.self) }
    }

    static func run(_ executable: String, _ arguments: [String], environment: [String: String] = [:], input: Data = Data(), start: (Process) throws -> Void = { try $0.run() }) throws -> Result {
        let process = Process(), output = Pipe(), source = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory()].merging(environment) { $1 }
        process.standardInput = source
        process.standardOutput = output
        process.standardError = output
        try start(process)
        // 对方可能不读就退出了，那样写入失败是正常的。
        _ = fcntl(source.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? source.fileHandleForWriting.write(contentsOf: input)
        try? source.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(status: process.terminationStatus, data: data)
    }

    static func output(_ executable: String, _ arguments: [String]) throws -> String { try run(executable, arguments).text }
}
