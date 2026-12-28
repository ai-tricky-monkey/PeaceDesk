import AppKit
import PeaceDeskCore
import PeaceDeskLink
import Security

/// 把自己放进「应用程序」，换掉那里的旧版，再从那里重新打开。
///
/// 新的先整份备好，再和旧的一下子对换，「应用程序」里任何时候都不会只有半份。哪一步没成都退回原样：旧的还在原处，还照常开着。
struct HostMover: Sendable {
    struct Failure: LocalizedError, Equatable {
        var errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    var source: URL
    var destination: URL
    /// 要和目标在同一个宗卷里，对换才是一瞬间的事。
    var makeStagingFolder: @Sendable () throws -> URL
    /// 复制得全不全，签名还对不对。
    var isIntact: @Sendable (URL) -> Bool
    /// 停稳了才返回。本来就没在跑也算停好了。
    var stop: @Sendable () async throws -> Void
    /// 打开「应用程序」里的那一份，确认它真的跑起来了才返回。
    var open: @Sendable () async throws -> Void
    var trash: @Sendable (URL) throws -> Void

    /// 「应用程序」里现在那一份的版本。
    var installedVersion: String? {
        NSDictionary(contentsOf: destination.appending(path: "Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
    }

    @concurrent func move() async throws {
        do {
            let staging = try makeStagingFolder()
            // 里面只会是自己复制的那一份。旧版换到这里以后，要么进了废纸篓，要么原地留着。
            var isDisposable = true
            defer { if isDisposable { try? FileManager.default.removeItem(at: staging) } }
            let spare = staging.appending(path: destination.lastPathComponent)
            try FileManager.default.copyItem(at: source, to: spare)
            try Self.removeQuarantine(from: spare)
            guard isIntact(spare) else { throw Failure(String(localized: "复制出来的这一份不完整。重新下载一次再试。")) }

            let hasOld = FileManager.default.fileExists(atPath: destination.path)
            do {
                try await stop()
                try swap(spare, replacing: hasOld)
            } catch {
                // 旧的还在原处，叫它回来。
                if hasOld { try? await open() }
                throw error
            }
            isDisposable = !hasOld
            do { try await open() } catch {
                try? await stop()
                try swap(spare, replacing: hasOld, isUndoing: true)
                isDisposable = true
                if hasOld { try? await open() }
                throw error
            }
            if hasOld, (try? trash(spare)) != nil { isDisposable = true }
        } catch { throw Self.explain(error) }
    }

    /// 有旧版就两份对换；没有就放上去，反悔时再拿下来。
    private func swap(_ spare: URL, replacing hasOld: Bool, isUndoing: Bool = false) throws {
        let status = hasOld ? renamex_np(spare.path, destination.path, UInt32(RENAME_SWAP))
            : isUndoing ? rename(destination.path, spare.path) : renamex_np(spare.path, destination.path, UInt32(RENAME_EXCL))
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// 从网上下载的应用带着这个标记，系统会从一个临时位置运行它。只去掉自己复制的这一份。
    static func removeQuarantine(from copy: URL) throws {
        let inside = FileManager.default.enumerator(at: copy, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        for file in [copy] + inside where removexattr(file.path, "com.apple.quarantine", XATTR_NOFOLLOW) != 0 && errno != ENOATTR {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// 没有权限有两种，人要做的事不一样。
    private static func explain(_ error: any Error) -> any Error {
        let system = error as NSError, cause = system.underlyingErrors.first.map { $0 as NSError } ?? system
        guard cause.domain == NSPOSIXErrorDomain else { return error }
        return switch Int32(cause.code) {
        case EPERM: Failure(String(localized: "系统不让 PeaceDeskHost 换掉「应用程序」里的旧版。到「系统设置 → 隐私与安全性 → App 管理」里允许它，再试一次。"))
        case EACCES, EROFS: Failure(String(localized: "现在登录的账号不能往「应用程序」里放东西。"))
        case ENOSPC: Failure(String(localized: "硬盘满了。"))
        default: error
        }
    }
}

extension HostMover {
    /// - Parameter folder: 被控端放数据的地方。单实例锁在里面，有没有人占着就是跑没跑起来。
    static func live(folder: URL) -> HostMover {
        let lock = folder.appending(path: "lock")
        return HostMover(
            source: Bundle.main.bundleURL, destination: URL(filePath: InstallLocation.bundlePath),
            makeStagingFolder: {
                try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: URL(filePath: "/Applications"), create: true)
            },
            isIntact: { copy in
                var code: SecStaticCode?
                guard SecStaticCodeCreateWithPath(copy as CFURL, [], &code) == errSecSuccess, let code else { return false }
                return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode), nil) == errSecSuccess
            },
            stop: {
                try await HostLaunchAgent().stop()
                // 直接打开的那一份不归 launchd 管，要单独请它退出。
                NSRunningApplication.runningApplications(withBundleIdentifier: HostLaunchAgent.label).filter { $0.bundleURL?.path == InstallLocation.bundlePath }.forEach { $0.terminate() }
                guard try await SingleInstance.acquire(at: lock, waitingUpTo: .seconds(10)) != nil else { throw Failure(String(localized: "正在运行的那一份停不下来。")) }
            },
            open: {
                WindowRequest.post(in: folder)
                try await AgentStarter.live.start()
                for _ in 0..<150 {
                    if try SingleInstance.acquire(at: lock) == nil { return }
                    try await Task.sleep(for: .milliseconds(200))
                }
                throw Failure(String(localized: "放好了，但是打不开它。"))
            },
            trash: { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) })
    }
}
