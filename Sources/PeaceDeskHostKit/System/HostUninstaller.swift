import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 被控端自己放在主目录里的东西，各是一个写死的位置。平时往哪儿放、卸载时删什么，是同一份名单：不会漏下一个，也不会删到别处。
enum HostData: String, CaseIterable {
    /// 身份、名单和设置。私钥离不开这台 Mac 的安全芯片，能用它的那段数据只有这里有一份，删了就谁也用不了。
    case records = "Library/Application Support/io.peacedesk.host"
    case logs = "Library/Logs/PeaceDeskHost"
    /// 从另一台 Mac 拷过来、还等着粘贴的文件。
    case caches = "Library/Caches/io.peacedesk.host"
    case preferences = "Library/Preferences/io.peacedesk.host.plist"

    func url(in home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL { home.appending(path: rawValue) }
}

/// 卸载的后半截：删掉自己放的东西，应用进废纸篓，最后撤掉自启。已经没有了的不算错，所以停在哪里都能从头再来一遍。
struct HostUninstaller: Sendable {
    /// 人照「出门前看一眼」建过的，有它「远程登录」就不收密码。要管理员才删得掉。
    static let passwordRefusal = "/etc/ssh/sshd_config.d/050-peacedesk.conf"

    var home: URL
    /// 直接编出来就跑的那一份是 nil：不能把整个编译目录扔进废纸篓。
    var app: URL?
    var refusesPasswords: @Sendable () -> Bool
    /// 登录钥匙还在的那几台。以前取消配对时没收回来的，名单里已经没有了，这里还有。
    var devicesWithKeys: @Sendable () throws -> [DeviceID]
    var forgetPreferences: @Sendable () -> Void
    var trash: @Sendable (URL) throws -> Void
    var removeLaunchAgent: @Sendable () async throws -> Void

    @concurrent func removeEverything() async throws(UninstallFailure) {
        for data in HostData.allCases { try erase(data) }
        if let app, FileManager.default.fileExists(atPath: app.path) {
            do { try trash(app) } catch { throw .appNotTrashed(error.localizedDescription) }
        }
        // 归 launchd 管的那一份会在这里被一起结束，排在后面的都不会做。
        do { try await removeLaunchAgent() } catch { throw .launchAgentRemains }
    }

    private func erase(_ data: HostData) throws(UninstallFailure) {
        let url = data.url(in: home)
        do { _ = try FileManager.default.attributesOfItem(atPath: url.path) } catch CocoaError.fileReadNoSuchFile { return } catch { throw .notErased(data, error.localizedDescription) }
        // 它自己，或者上面哪一级，被人换成了链接：顺着删下去，没的是别处的东西。
        guard url.resolvingSymlinksInPath().path == data.url(in: home.resolvingSymlinksInPath()).path else { throw .linkedElsewhere(data) }
        // 只删文件的话，系统记着的那一份过一会儿又会写回来。
        if data == .preferences { forgetPreferences() }
        do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {} catch { throw .notErased(data, error.localizedDescription) }
    }

    static func app(in bundle: Bundle) -> URL? {
        bundle.bundleIdentifier == HostLaunchAgent.label && bundle.bundleURL.pathExtension == "app" ? bundle.bundleURL : nil
    }

    /// 正式运行时用的那一套。
    static var live: HostUninstaller {
        HostUninstaller(home: FileManager.default.homeDirectoryForCurrentUser, app: app(in: .main), refusesPasswords: { FileManager.default.fileExists(atPath: passwordRefusal) },
                        devicesWithKeys: { try AuthorizedKeys.ofCurrentUser.devices() },
                        forgetPreferences: { UserDefaults.standard.removePersistentDomain(forName: HostLaunchAgent.label) },
                        trash: { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) },
                        removeLaunchAgent: { try await HostLaunchAgent().uninstall() })
    }
}
