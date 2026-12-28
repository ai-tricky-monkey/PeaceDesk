import AppKit
import PeaceDeskCore

/// 持有虚拟屏的小进程：同一个可执行文件带参数启动，一个进程只管一块屏、一个模式。
///
/// 单独放一个进程，私有接口出问题不会连累被控端；进程一死，系统就收走虚拟屏和它改过的排列，不用自己善后。
public enum VirtualDisplayHelper {
    static let argument = "--virtual-display-helper"

    static func isRequested(_ arguments: [String]) -> Bool { arguments.count == 2 && arguments[1] == argument }

    /// 放在被控端 main 的第一句。参数匹配时，这个进程从此只管虚拟屏，永不返回。
    @MainActor public static func runIfRequested(arguments: [String]) {
        guard isRequested(arguments) else { return }
        // 系统框架偶尔会往标准输出打日志。答复走另存的描述符，标准输出改接到标准错误，协议里就不会混进别的东西。
        let output = dup(STDOUT_FILENO)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        let api = VirtualDisplayAPI()
        let session = VirtualDisplayHelperSession(
            create: { spec in
                guard let api else { throw VirtualDisplayError.unsupported }
                // 系统自己撤掉了这块屏，进程留着也没用；退出后父进程就知道了。
                return try api.create(spec) { _exit(0) }
            },
            // 只在这个进程活着时有效。
            arrange: { VirtualDisplayDesktop.arrange($0, .forAppOnly) },
            reply: { reply in
                let line = VirtualDisplayLines.encode(reply)
                _ = line.withUnsafeBytes { write(output, $0.baseAddress, $0.count) }
            })
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        Thread.detachNewThread {
            VirtualDisplayLines.read(from: STDIN_FILENO) { line in
                // 不走主队列：main 里只要有顶层 await，这里就已经在主队列的一个任务里了，再开事件循环，主队列也不会动。
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated { session.handle(line) } }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
            // 父进程没了。主线程可能正卡在系统调用里，等它收尾不可靠，直接退出。
            _exit(0)
        }
        application.run()
        _exit(0)
    }
}

/// 小进程的逻辑：每条命令对应一条答复。
@MainActor final class VirtualDisplayHelperSession {
    private let retryInterval: TimeInterval
    private let create: (VirtualDisplaySpec) throws -> (display: AnyObject, id: CGDirectDisplayID)?
    private let arrange: ([VirtualDisplayPlacement]) -> Bool
    private let reply: (VirtualDisplayReply) -> Void
    private var spec: VirtualDisplaySpec?
    /// 系统里的虚拟屏跟着这个对象走，释放它屏就没了。
    private var display: AnyObject?

    init(
        retryInterval: TimeInterval = 0.2, create: @escaping (VirtualDisplaySpec) throws -> (display: AnyObject, id: CGDirectDisplayID)?,
        arrange: @escaping ([VirtualDisplayPlacement]) -> Bool, reply: @escaping (VirtualDisplayReply) -> Void
    ) {
        self.retryInterval = retryInterval
        self.create = create
        self.arrange = arrange
        self.reply = reply
    }

    func handle(_ line: Data) {
        switch try? JSONDecoder().decode(VirtualDisplayCommand.self, from: line) {
        case .create(let spec) where self.spec == nil:
            self.spec = spec
            tryToCreate(spec)
        case .create: reply(.failed(String(localized: "一个进程只能有一块虚拟屏")))
        case .arrange(let placements): reply(.arranged(display != nil && arrange(placements)))
        case nil: reply(.failed(String(localized: "看不懂的命令")))
        }
    }

    private func tryToCreate(_ spec: VirtualDisplaySpec) {
        do {
            if let created = try create(spec) {
                display = created.display
                reply(.created(created.id))
            } else {
                // 显示器还没亮，或者同一身份的旧屏还没撤干净，系统都会拒绝，过一会儿就好。等多久由父进程决定。
                Timer.scheduledTimer(withTimeInterval: retryInterval, repeats: false) { _ in MainActor.assumeIsolated { self.tryToCreate(spec) } }
            }
        } catch {
            reply(.failed(error.localizedDescription))
        }
    }
}
