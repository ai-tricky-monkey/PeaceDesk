import AppKit

/// 退出前先收尾：告诉对方是主动离开的、锁屏、恢复音量。
@MainActor public final class OrderlyQuit {
    private var hasBegun = false
    public init() {}

    /// 在 `applicationShouldTerminate` 里返回它的结果。
    /// - Parameter patience: 最多等这么久。系统服务卡住时也要退得掉。
    public func begin(patience: Duration = .seconds(8), reply: @escaping @MainActor () -> Void = { NSApp.reply(toApplicationShouldTerminate: true) },
                      cleanUp: @escaping @MainActor () async -> Void) -> NSApplication.TerminateReply {
        guard !hasBegun else { return .terminateCancel }
        hasBegun = true
        Task {
            let (finished, finish) = AsyncStream<Never>.makeStream()
            let cleaning = Task {
                await cleanUp()
                finish.finish()
            }
            let deadline = Task {
                try await Task.sleep(for: patience)
                finish.finish()
            }
            for await _ in finished {}
            cleaning.cancel()
            deadline.cancel()
            reply()
        }
        return .terminateLater
    }
}

extension NSAlert {
    /// 只能从事件循环里调，见 `MainRunLoop`。返回点了第几个按钮，从 0 数起。
    @MainActor @discardableResult public static func show(_ title: String, _ detail: String, buttons: [String] = [String(localized: "好")]) -> Int {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        for button in buttons { alert.addButton(withTitle: button) }
        NSApp.activate()
        return alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }
}
