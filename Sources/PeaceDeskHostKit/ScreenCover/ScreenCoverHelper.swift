import AppKit
import PeaceDeskCore
import PeaceDeskLink

/// 遮住屏幕的小进程：同一个可执行文件带参数启动，画黑窗口，挡住本地的键盘鼠标。
///
/// 单独放一个进程：被控端崩了黑幕还在，由它先锁屏再撤；它自己崩了，系统马上收走窗口和拦截，不会把人关在外面。
public enum ScreenCoverHelper {
    static let argument = "--screen-cover-helper"

    static func isRequested(_ arguments: [String]) -> Bool { arguments.count == 2 && arguments[1] == argument }

    /// 放在被控端 main 的最前面。参数匹配时，这个进程从此只管遮屏，永不返回。
    @MainActor public static func runIfRequested(arguments: [String]) {
        guard isRequested(arguments) else { return }
        // 被控端一死，launchd 会把和它同组的进程都收掉。不脱开的话来不及锁屏，桌面就露出来了。
        _ = setsid()
        for number in [SIGTERM, SIGINT, SIGHUP, SIGPIPE] { signal(number, SIG_IGN) }
        // 系统框架偶尔会往标准输出打日志，不能混进答复里。
        let output = dup(STDOUT_FILENO)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        let reply: @Sendable (ScreenCoverReply) -> Void = { reply in
            let line = VirtualDisplayLines.encode(reply)
            _ = line.withUnsafeBytes { write(output, $0.baseAddress, $0.count) }
        }
        guard AccessibilityPermission.isGranted else {
            reply(.failed(.accessibilityDenied))
            _exit(0)
        }

        let lowLatency = LowLatencyActivity(reason: String(localized: "遮着屏幕")), application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let windows = ScreenCoverWindows(), input = LocalInputBlock(), life = LifeLimit(), host = getppid()
        let injector = InputInjector { _ in }, screenLock = ScreenLock { injector.inject($0) }
        let session = ScreenCoverHelperSession(system: .init(
            placeWindows: { windows.refresh(minute: Int(LinkClock.now() / 60_000_000)) }, showWindows: { windows.show() },
            prepareInputBlock: { input.prepare(onTakeBack: $0) }, blockInput: { input.set($0) }, isInputBlocked: { input.isWorking },
            lockScreen: { if case .failed = await screenLock.lock() { false } else { true } }, isScreenLocked: { screenLock.isLocked },
            isLockScreenDrawn: { LockScreenPicture.isDrawn }, limitLife: { life.limit(to: $0) }, reply: reply,
            // 它已经没了的话，上级会变成 1 号进程。
            killHost: { if host > 1, getppid() == host { kill(host, SIGKILL) } }, exit: { _exit(0) }))
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil) { _ in session.screensChanged() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in session.lockThenLeave() }
        // 平时它都是自己结束的，走不到这里。
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in reply(.loggingOut) }
        Thread.detachNewThread {
            VirtualDisplayLines.read(from: STDIN_FILENO) { line in
                if let command = try? JSONDecoder().decode(ScreenCoverCommand.self, from: line) { session.handle(command) }
            }
            session.lockThenLeave()
        }
        withExtendedLifetime(lowLatency) { application.run() }
        _exit(0)
    }
}

/// 到点就结束这个进程。自己有一条队列，别处都卡死了它也准时。
private final class LifeLimit: Sendable {
    private let timer: any DispatchSourceTimer

    init() {
        timer = DispatchSource.makeTimerSource(flags: .strict, queue: DispatchQueue(label: "peacedesk.cover.limit", qos: .userInteractive))
        timer.setEventHandler { _exit(0) }
        timer.activate()
    }

    func limit(to microseconds: UInt64) { timer.schedule(deadline: .now() + .microseconds(Int(microseconds)), leeway: .milliseconds(50)) }
}
