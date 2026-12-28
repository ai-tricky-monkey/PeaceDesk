import PeaceDeskCore
import Foundation

/// 父进程手里的一个小进程。不再持有它，它的标准输入就关了，它会自己退出。
struct VirtualDisplayChild: Sendable {
    let send: @Sendable (VirtualDisplayCommand) -> Void
    let kill: @Sendable () -> Void
}

enum VirtualDisplayChildEvent: Equatable, Sendable {
    case reply(VirtualDisplayReply)
    case exited
}

/// 启动小进程，接好管道。
enum VirtualDisplayProcess {
    static func launch(executable: URL, arguments: [String], onEvent: @escaping @Sendable (VirtualDisplayChildEvent) -> Void) throws -> VirtualDisplayChild {
        let commands = Pipe(), replies = Pipe(), process = Process()
        let input = commands.fileHandleForWriting, output = replies.fileHandleForReading
        // 小进程靠标准输入关闭得知父进程没了，所以写的一端不能漏给别的子进程：终端里的 shell 可能活得比被控端久。
        for handle in [commands.fileHandleForReading, input, output, replies.fileHandleForWriting] { _ = fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC) }
        // 小进程先死时，写它只能算失败；默认的 SIGPIPE 会结束整个被控端。
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = commands.fileHandleForReading
        process.standardOutput = replies.fileHandleForWriting
        process.terminationHandler = { _ in onEvent(.exited) }
        do { try process.run() } catch { throw VirtualDisplayError.helperFailed(error.localizedDescription) }
        try? commands.fileHandleForReading.close()
        try? replies.fileHandleForWriting.close()

        let kill: @Sendable () -> Void = { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
        Thread.detachNewThread {
            withExtendedLifetime(output) {
                VirtualDisplayLines.read(from: output.fileDescriptor) { line in
                    onEvent(.reply((try? JSONDecoder().decode(VirtualDisplayReply.self, from: line)) ?? .failed(String(localized: "看不懂小进程的答复"))))
                }
            }
            // 读完通常是它退出了；也可能是它没完没了地写，那就不要它了。
            kill()
        }
        return VirtualDisplayChild(send: { try? input.write(contentsOf: VirtualDisplayLines.encode($0)) }, kill: kill)
    }
}
