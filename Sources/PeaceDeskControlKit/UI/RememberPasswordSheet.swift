import AppKit
import PeaceDeskCore
import Observation
import SwiftUI

/// 「记住那台 Mac 的密码」：输一次。它锁着就当场用一次，对了才存。
struct RememberPasswordSheet: View {
    let session: RemoteSessionModel
    @State private var password = PasswordEntry()

    private var model: UnlockModel { session.unlock }
    private var isConnected: Bool { session.phase == .connected }
    private var isChecking: Bool { model.entry == .checking }
    private var canSave: Bool { isConnected && !isChecking && !password.isEmpty }

    var body: some View {
        SheetLayout(title: String(localized: "记住「\(session.hostName.asLabel)」的密码")) {
            if case .stopped(let reason) = model.entry {
                Text(verbatim: reason).fixedSize(horizontal: false, vertical: true)
            } else {
                PasswordField(entry: password, prompt: String(localized: "\(model.userName ?? "") 的登录密码"), isEnabled: !isChecking, submit: save)
                Text(verbatim: state).fixedSize(horizontal: false, vertical: true)
                Text("只存在这台 Mac 里，每次用都要按指纹。这台不是你自己的 Mac 的话，想好再存。").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } buttons: {
            if case .stopped = model.entry {
                Button("关闭") { model.perform(.stopRemembering) }.keyboardShortcut(.cancelAction)
            } else {
                if isChecking { ProgressView().controlSize(.small) }
                Button("取消") { model.perform(.stopRemembering) }.keyboardShortcut(.cancelAction)
                Button("记住", action: save).keyboardShortcut(.defaultAction).disabled(!canSave)
            }
        }
        .frame(width: 380)
    }

    /// 按下去会发生什么，或者刚才为什么没成。
    private var state: String {
        guard isConnected else { return String(localized: "连接断了，等它接上再点「记住」。") }
        if case .typing(let problem?) = model.entry { return problem }
        guard session.screen == .locked else { return String(localized: "那台 Mac 现在没锁着，先存下来，下次解锁成功才算数。") }
        return isChecking ? String(localized: "正在用它解锁…") : String(localized: "点「记住」会先用它解锁一次，对了才存。")
    }

    private func save() {
        guard canSave else { return }
        guard let password = password.take() else { return model.entry = .typing(problem: String(localized: "锁屏界面输不了这个密码，再看看有没有多打了什么。")) }
        model.perform(.remember(password))
    }
}

/// 人输的密码只在系统的密码框里。不用 SwiftUI 的 `SecureField`：它每打一个字，就把整个密码再拷贝一份。
@MainActor @Observable final class PasswordEntry {
    fileprivate(set) var isEmpty = true
    @ObservationIgnored fileprivate weak var field: NSSecureTextField?

    /// 取走以后框里就空了。锁屏界面输不了的返回 nil。
    func take() -> HostPassword? {
        defer {
            field?.stringValue = ""
            isEmpty = true
        }
        return field.flatMap { HostPassword($0.stringValue) }
    }
}

private struct PasswordField: NSViewRepresentable {
    let entry: PasswordEntry
    let prompt: String
    let isEnabled: Bool
    let submit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(entry: entry) }

    func makeNSView(context: Context) -> NSSecureTextField {
        let field = FocusedField()
        field.bezelStyle = .roundedBezel
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.submitted)
        // 只有回车算数。不然点「取消」、换到别处，系统也当成输完了。
        field.cell?.sendsActionOnEndEditing = false
        entry.field = field
        return field
    }

    func updateNSView(_ field: NSSecureTextField, context: Context) {
        context.coordinator.submit = submit
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
        guard field.isEnabled != isEnabled else { return }
        field.isEnabled = isEnabled
        // 关掉的那一刻键盘就不在里面了，要再输一次的话得还回来。
        if isEnabled { field.window?.makeFirstResponder(field) }
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        private let entry: PasswordEntry
        var submit: () -> Void = {}
        init(entry: PasswordEntry) { self.entry = entry }

        /// 只看长短，不把打的字取出来。
        func controlTextDidChange(_ notification: Notification) { entry.isEmpty = (entry.field?.currentEditor() as? NSTextView)?.textStorage?.length ?? 0 == 0 }
        @objc func submitted() { submit() }
    }

    /// 小窗一出来就能打字。
    private final class FocusedField: NSSecureTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }
    }
}
