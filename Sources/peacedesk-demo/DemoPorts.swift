#if DEBUG
@testable import PeaceDeskControlKit
import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Network
import Synchronization

// 「端口映射」用得上的两样：演示 Mac 上的一个小网页，和顶替 `ssh` 的替身。都只听 127.0.0.1。

/// 演示 Mac 上的小网页，问什么都回同一页。
final class DemoWebPage: Sendable {
    let port: UInt16
    private let listener: NWListener

    static let sentence = String(localized: "这是演示 Mac 上的网页")
    private static let answer = {
        let page = """
            <!doctype html>
            <html lang="\(Bundle.main.preferredLocalizations[0])"><meta charset="utf-8"><title>\(String(localized: "演示 Mac"))</title>
            <style>body { display: grid; place-content: center; height: 100vh; margin: 0; text-align: center; font: 17px -apple-system; color: white; background: linear-gradient(150deg, #212b5c, #735c94 55%, #ed9e80) }</style>
            <h1>\(sentence)</h1><p>\(String(localized: "它只在那台 Mac 上开着，是「端口映射」把它接到这边来的。"))</p></html>
            """
        return Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)".utf8)
    }()

    /// 挑一个空着的端口。一直挑不到就算了，别的照样能试。
    static func open() async -> DemoWebPage? {
        for _ in 0..<20 {
            let port = UInt16.random(in: 20_000...45_000)
            if !LocalPort.isTaken(port), let page = try? await DemoWebPage(port: port) { return page }
        }
        return nil
    }

    private init(port: UInt16) async throws {
        self.port = port
        listener = try await .loopback(port) { connection in
            connection.start(queue: .global(qos: .utility))
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { question, _, _, _ in
                // 只是来看看通不通的，一个字都没问就走了。
                guard question != nil else { return connection.cancel() }
                connection.send(content: Self.answer, contentContext: .finalMessage, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}

/// 顶替 `ssh`：演示 Mac 上没有真的「远程登录」。映射端口的，把两头接起来；开终端的，说一声这里没有。
///
/// 说的话和写的日志都照真的来：连没连上、那边有没有服务，产品是从里面看出来的，见 `PortForwarding` 和 `ForwardingLog`。
enum DemoSSH {
    /// 演示 Mac 上只有一个端口有人听。这台电脑上别的端口有没有人用，不关它的事，都当没有。
    static func writeListeningPort(_ port: UInt16, in folder: URL) throws { try Data("\(port)".utf8).write(to: file(in: folder)) }
    private static func file(in folder: URL) -> URL { folder.appending(path: "listening-port") }

    /// 不返回。它的输入关了，或者被叫停，就结束。
    static func run(_ arguments: [String]) -> Never {
        func values(after flag: String) -> [String] { arguments.indices.dropLast().filter { arguments[$0] == flag }.map { arguments[$0 + 1] } }
        let forwards = values(after: "-L").map { $0.split(separator: ":") }, url = URL(fileURLWithPath: values(after: "-E").first ?? "/dev/null")
        let log = Log(url)
        guard !forwards.isEmpty || arguments.contains("-tt") else {
            log.write("ssh: connect to host 127.0.0.1 port 22: Connection refused\r\n")
            exit(255)
        }
        // 日志在「演示的文件夹/ssh/某一次/」里。
        let folder = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let listening = (try? String(contentsOf: file(in: folder), encoding: .utf8)).flatMap(UInt16.init)
        Task {
            var listeners: [NWListener] = []
            for forward in forwards {
                guard forward.count >= 4, let near = UInt16(forward[1]), let far = forward.last.flatMap({ UInt16($0) }) else { exit(255) }
                let isOpen = far == listening && forward[2] == "localhost"
                do {
                    listeners.append(try await .loopback(near) { join($0, from: near, to: far, isOpen: isOpen, log) })
                } catch {
                    log.write("bind [127.0.0.1]:\(near): Address already in use\r\nchannel_setup_fwd_listener_tcpip: cannot listen to port: \(near)\r\nCould not request local forwarding.\r\n")
                    exit(255)
                }
            }
            print(forwards.isEmpty ? String(localized: "演示 Mac 上没有真的命令行。\n换成你自己的那台 Mac，这里就是它的终端。\n") : PortForwarding.readySign)
            let lines = AsyncStream<String> { continuation in
                Thread.detachNewThread {
                    while let line = readLine() { continuation.yield(line) }
                    continuation.finish()
                }
            }
            for await line in lines where line == "exit" { break }
            withExtendedLifetime(listeners) { exit(EXIT_SUCCESS) }
        }
        dispatchMain()
    }

    private static func join(_ near: NWConnection, from port: UInt16, to target: UInt16, isOpen: Bool, _ log: Log) {
        let channel = log.nextChannel(), said = "(bin=/usr/bin/ssh, pid=\(getpid())): "
        log.write("debug1: channels.c:channel_post_port_listener():2031 \(said)Connection to port \(port) forwarding to localhost port \(target) requested.\r\n"
            + "debug1: channels.c:channel_new():559 \(said)channel \(channel): new direct-tcpip [direct-tcpip] (inactive timeout: 0)\r\n")
        let far = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: target) ?? .any, using: .tcp)
        @Sendable func refuse() {
            log.write("channel \(channel): open failed: connect failed: Connection refused\r\n")
            near.cancel()
            far.cancel()
        }
        guard isOpen else { return refuse() }
        far.stateUpdateHandler = { state in
            switch state {
            case .ready:
                log.write("debug2: channels.c:channel_input_open_confirmation():3677 \(said)channel \(channel): open confirm rwindow 2097152 rmax 32768\r\n")
                near.start(queue: .global(qos: .utility))
                pump(near, far)
                pump(far, near, isAnswer: true)
            case .waiting, .failed: refuse()
            default: break
            }
        }
        far.start(queue: .global(qos: .utility))
    }

    /// - Parameter isAnswer: 网页说完了，这条连接就到头了。
    private static func pump(_ source: NWConnection, _ target: NWConnection, isAnswer: Bool = false) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isLast, error in
            target.send(content: data, contentContext: isLast ? .finalMessage : .defaultMessage, isComplete: isLast, completion: .contentProcessed { failure in
                if error == nil, failure == nil, !isLast { return pump(source, target, isAnswer: isAnswer) }
                if isLast, !isAnswer { return }
                source.cancel()
                target.cancel()
            })
        }
    }

    private final class Log: Sendable {
        private let file: Int32, channels = Atomic(0)
        init(_ url: URL) { file = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o600) }
        func nextChannel() -> Int { channels.add(1, ordering: .relaxed).newValue + 2 }
        func write(_ text: String) { _ = Array(text.utf8).withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) } }
    }
}

private extension NWListener {
    /// 只在 127.0.0.1 上等。听不上就抛错。
    static func loopback(_ port: UInt16, onConnection: @escaping @Sendable (NWConnection) -> Void) async throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: parameters), (states, state) = AsyncStream<NWListener.State>.makeStream()
        listener.newConnectionHandler = onConnection
        listener.stateUpdateHandler = { state.yield($0) }
        listener.start(queue: .global(qos: .utility))
        for await state in states {
            switch state {
            case .ready: return listener
            case .waiting(let error), .failed(let error):
                listener.cancel()
                throw error
            default: continue
            }
        }
        throw CancellationError()
    }
}
#endif
