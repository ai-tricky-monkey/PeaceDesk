import AppKit
import PeaceDeskCore
import PeaceDeskLink

extension HostRuntime.System {
    /// 正式运行时用的那一套。
    @MainActor static func live(folder: URL, probe: HostProbe) -> Self {
        .init(
            launchAgent: { await HostLaunchAgent().status() },
            setStartsAtLogin: { starts in if starts { try await HostLaunchAgent().install() } else { try HostLaunchAgent().stopOpeningAtLogin() } },
            facts: { await HostFacts.read() },
            surroundings: { .read(displays: probe.services.displays) },
            probe: probe.steps,
            takesPicture: { await probe.takesPicture() },
            openFolders: { await probe.openFolders() },
            runningTerminals: { await RunningTerminals().opened(by: $0) },
            continueTerminal: { try await RunningTerminals().continueHere($0, in: folder) },
            isLocalNetworkAllowed: { await LocalNetwork.isAccessAllowed() },
            requestPermission: { request($0) },
            openSettings: { NSWorkspace.shared.open($0.url) },
            openWebPage: { NSWorkspace.shared.open($0.url) },
            sendByAirDrop: { $0.sendByAirDrop() },
            addresses: { LocalNetwork.addresses() },
            copy: {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString($0, forType: .string)
            },
            export: { save($1, as: $0) },
            confirm: { question in
                await withCheckedContinuation { answer in MainRunLoop.perform { answer.resume(returning: question.isAgreed()) } }
            },
            showFailure: { reason in MainRunLoop.perform { NSAlert.show(String(localized: "PeaceDeskHost 有件事没做成"), reason) } },
            showWindowNextTime: { WindowRequest.leave(in: folder) },
            quit: { MainRunLoop.perform { NSApp.terminate(nil) } },
            uninstaller: .live)
    }

    /// 系统的提示只在头一次出现，之后要靠人自己到设置里打开，所以两样都给。
    @MainActor private static func request(_ permission: HostPermission) {
        let page: PrivacySettings
        switch permission {
        case .screenRecording:
            CGRequestScreenCaptureAccess()
            page = .screenRecording
        case .accessibility:
            AccessibilityPermission.request()
            page = .accessibility
        case .localNetwork:
            // 没有专门的接口，试着用一次就会弹出来。
            Task { _ = await LocalNetwork.isAccessAllowed() }
            page = .localNetwork
        }
        NSWorkspace.shared.open(page.url)
    }

    @MainActor private static func save(_ text: String, as fileName: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { try Data(text.utf8).write(to: url, options: .atomic) } catch {
                let reason = error.localizedDescription
                MainRunLoop.perform { NSAlert.show(String(localized: "没能存下来"), reason) }
            }
        }
    }
}
