import Foundation

/// 运行系统自带的小工具（launchctl、pmset、fdesetup）。一定有期限，也不占着调用方的线程。
enum SystemCommand {
    struct Result: Equatable, Sendable {
        /// 超时、没能启动、被信号结束都是 nil。
        var exitCode: Int32?
        /// 标准输出和标准错误合在一起：launchctl 把失败原因写在标准错误里。
        var output: String
    }

    typealias Runner = @Sendable (_ executable: String, _ arguments: [String]) async -> Result

    static func run(_ executable: String, _ arguments: [String], timeout: Duration = .seconds(10)) async -> Result {
        await withCheckedContinuation { continuation in
            // 等退出要阻塞，不能占着主线程或协作线程池。
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: runAndWait(executable, arguments, timeout)) }
        }
    }

    private static func runAndWait(_ executable: String, _ arguments: [String], _ timeout: Duration) -> Result {
        // 输出进一个没有名字的临时文件。用管道就得边等边读，留在后台的孙进程还会一直占着它，读不到结尾。
        var path = Array("\(NSTemporaryDirectory())peacedesk.XXXXXX".utf8CString)
        let descriptor = mkostemp(&path, O_CLOEXEC)
        guard descriptor >= 0 else { return Result(exitCode: nil, output: String(cString: strerror(errno))) }
        unlink(path)
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)

        let process = Process(), exited = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return Result(exitCode: nil, output: error.localizedDescription) }

        let inTime = exited.wait(timeout: .now() + timeout / .seconds(1)) == .success
        if !inTime {
            kill(process.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + 1)
        }
        try? output.seek(toOffset: 0)
        let text = String(decoding: (try? output.readToEnd()) ?? Data(), as: UTF8.self)
        return Result(exitCode: inTime && process.terminationReason == .exit ? process.terminationStatus : nil, output: text)
    }
}
