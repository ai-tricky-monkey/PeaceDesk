import AppKit
import PeaceDeskCore

/// 卸载要做的几件事，按先后。停下来的时候照着它说做完了哪些、还剩哪些。
enum UninstallStep: CaseIterable {
    case stopAccepting, unpair, revokeKeys, eraseData, trashApp, removeLaunchAgent

    var name: String {
        switch self {
        case .stopAccepting: String(localized: "停止接受连接（卸载的一步）", defaultValue: "停止接受连接")
        case .unpair: String(localized: "取消所有配对")
        case .revokeKeys: String(localized: "收回登录终端的钥匙")
        case .eraseData: String(localized: "删掉设置和记录")
        case .trashApp: String(localized: "把应用放进废纸篓")
        case .removeLaunchAgent: String(localized: "关掉「登录时自动打开」")
        }
    }
}

/// 卸到哪一步停了下来。
struct UninstallFailure: Error, Equatable {
    var step: UninstallStep
    /// 哪样没成，人该怎么办。
    var explanation: String
    /// 系统给的原话。
    var reason: String?

    static let screenNotLocked = Self(step: .unpair, explanation: String(localized: "断开后没有锁上屏幕，桌面现在可能敞着。先按 ⌃⌘Q 锁屏，再回来点「再试一次」。"))
    static let notUnpaired = Self(step: .unpair, explanation: String(localized: "没能取消配对，多半是硬盘满了。腾出地方，再点「再试一次」。"))
    static func keysRemain(_ reason: String?) -> Self {
        Self(step: .revokeKeys, explanation: String(localized: "没能收回登录终端的钥匙，配对过的 Mac 现在还能登录这台的终端。打开 ~/.ssh/authorized_keys，把结尾是「peacedesk:」加一串字母数字的行都删掉，再点「再试一次」。"), reason: reason)
    }
    static let terminalsRemain = Self(step: .revokeKeys, explanation: String(localized: "钥匙收回来了，但从别的 Mac 打开的终端没能都结束，那边可能还在用。重启这台 Mac，再回来卸载。"))
    static func notErased(_ data: HostData, _ reason: String) -> Self {
        Self(step: .eraseData, explanation: String(localized: "没能删掉 ~/\(data.rawValue)。自己删掉它，再点「再试一次」。"), reason: reason)
    }
    static func linkedElsewhere(_ data: HostData) -> Self {
        Self(step: .eraseData, explanation: String(localized: "~/\(data.rawValue) 被链接指到了别处，没敢删。自己看一眼再删，然后点「再试一次」。"))
    }
    static func appNotTrashed(_ reason: String) -> Self {
        Self(step: .trashApp, explanation: String(localized: "没能把应用放进废纸篓。点「退出」，自己把 PeaceDeskHost 拖进废纸篓；~/Library/LaunchAgents 里要是还有 \(HostLaunchAgent.label).plist，也删掉。"), reason: reason)
    }
    static let launchAgentRemains = Self(step: .removeLaunchAgent, explanation: String(localized: "没能关掉「登录时自动打开」。看看 ~/Library/LaunchAgents 里还有没有 \(HostLaunchAgent.label).plist，有就删掉。"))
}

extension Confirmation {
    /// - Parameters:
    ///   - refusesPasswords: 照「出门前看一眼」做过，「远程登录」只认钥匙了。应用自己改不回来。
    ///   - endsTerminals: 从别的 Mac 打开的终端还在跑。线断了它们也不停，里面可能是跑了一夜的活。
    static func uninstalling(interrupting controller: ActiveController?, on version: OperatingSystemVersion, refusesPasswords: Bool, endsTerminals: Bool = false) -> Confirmation {
        let recording = HostPermission.screenRecording.settingName(on: version), control = HostPermission.accessibility.settingName(on: version)
        let paragraphs: [String?] = [
            controller.map { String(localized: "正被「\($0.name.asName())」控制，卸载会断开它。") },
            endsTerminals ? String(localized: "从别的 Mac 打开的终端还开着，卸载会结束它们，里面正在跑的也会停下。") : nil,
            String(localized: "所有配对都会取消，登录时不再自动打开，设置和连接记录都删掉，应用放进废纸篓。"),
            String(localized: "授权要你自己去掉：在「系统设置 → 隐私与安全性」的「\(recording)」和「\(control)」里选中 PeaceDeskHost，点「−」。"),
            refusesPasswords ? String(localized: "「远程登录」还是只认钥匙，不收密码。想改回来，在「终端」里运行：") : nil,
        ]
        return Confirmation(title: String(localized: "卸载 PeaceDeskHost？"), message: paragraphs.compactMap(\.self).joined(separator: "\n\n"), action: String(localized: "卸载"), isDeletion: true,
                            command: refusesPasswords ? "sudo rm \(HostUninstaller.passwordRefusal)" : nil)
    }

    /// 回车和 Esc 都是「再试一次」：手一碰就把怎么收尾的话关掉了，再没有地方看。
    /// - Parameter canStay: 自己的东西还没开始删，不卸了照样能用。
    static func unfinished(_ failure: UninstallFailure, canStay: Bool) -> Confirmation {
        func list(_ steps: ArraySlice<UninstallStep>) -> String { steps.map(\.name).joined(separator: String(localized: "、")) }
        let done = list(UninstallStep.allCases.prefix { $0 != failure.step }), left = list(UninstallStep.allCases.drop { $0 != failure.step })
        let paragraphs: [String?] = [failure.explanation, failure.reason.map { String(localized: "原因：\($0)") }, String(localized: "已经做完：\(done)。\n还剩：\(left)。")]
        return Confirmation(title: String(localized: "没有卸完"), message: paragraphs.compactMap(\.self).joined(separator: "\n\n"), action: canStay ? String(localized: "先不卸了") : String(localized: "退出"), refusal: String(localized: "再试一次"))
    }
}

/// 要人自己到「终端」里运行的一条命令，点一下就拷走。
final class CommandRow: NSStackView {
    let text: NSTextField, button = NSButton(title: String(localized: "拷贝"), target: nil, action: nil)
    var copy: (String) -> Void = {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString($0, forType: .string)
    }

    init(_ command: String) {
        text = NSTextField(labelWithString: command)
        super.init(frame: .zero)
        text.isSelectable = true
        text.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        (button.target, button.action, button.controlSize) = (self, #selector(copyCommand), .small)
        setViews([text, button], in: .leading)
        // 和上面的字左边对齐。
        edgeInsets.left = 6
        // 点过以后按钮上多一个字，先给它留出地方。
        setFrameSize(NSSize(width: fittingSize.width + 20, height: fittingSize.height))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    @objc private func copyCommand() {
        copy(text.stringValue)
        button.title = String(localized: "已拷贝")
    }
}
