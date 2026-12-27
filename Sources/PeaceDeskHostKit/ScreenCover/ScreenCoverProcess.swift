import Foundation

/// 被控端手里的遮屏小进程。不再持有它，它的标准输入就关了，它会自己锁屏、撤掉、退出。
struct ScreenCoverChild: Sendable {
    let send: @Sendable (ScreenCoverCommand) -> Void
    let kill: @Sendable () -> Void
}

enum ScreenCoverChildEvent: Equatable, Sendable {
    case reply(ScreenCoverReply)
    /// 最后一件，在它说过的话都到了之后。
    case exited
}

/// 启动小进程，接好管道。
enum ScreenCoverProcess {
    static func launch(executable: URL, arguments: [String], onEvent: @escaping @Sendable (ScreenCoverChildEvent) -> Void) throws -> ScreenCoverChild {
        let commands = Pipe(), replies = Pipe(), process = Process(), exited = DispatchSemaphore(value: 0)
        let input = commands.fileHandleForWriting, output = replies.fileHandleForReading
        // 小进程靠标准输入关闭得知被控端没了，写的一端不能漏给别的子进程：终端里的 shell 可能活得比被控端久。
        for handle in [commands.fileHandleForReading, input, output, replies.fileHandleForWriting] { _ = fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC) }
        // 小进程先死时，写它只能算失败；默认的 SIGPIPE 会结束整个被控端。
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = commands.fileHandleForReading
        process.standardOutput = replies.fileHandleForWriting
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        try? commands.fileHandleForReading.close()
        try? replies.fileHandleForWriting.close()

        let kill: @Sendable () -> Void = { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
        Thread.detachNewThread {
            withExtendedLifetime(output) {
                VirtualDisplayLines.read(from: output.fileDescriptor) { line in
                    if let reply = try? JSONDecoder().decode(ScreenCoverReply.self, from: line) { onEvent(.reply(reply)) }
                }
            }
            // 读完通常是它退出了；也可能是它没完没了地写，那就不要它了。
            kill()
            exited.wait()
            onEvent(.exited)
        }
        return ScreenCoverChild(send: { try? input.write(contentsOf: VirtualDisplayLines.encode($0)) }, kill: kill)
    }
}
