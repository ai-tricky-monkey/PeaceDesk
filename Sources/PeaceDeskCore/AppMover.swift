import Foundation
import Security

/// 应用把自己放进「应用程序」，换掉那里的旧版，再从那里重新打开。
///
/// 新的先整份备好，再和旧的一下子对换，「应用程序」里任何时候都不会只有半份。哪一步没成都退回原样。
public struct AppMover: Sendable {
    public struct Failure: LocalizedError, Equatable {
        public var errorDescription: String?
        public init(_ reason: String) { errorDescription = reason }
    }

    public var source: URL
    public var destination: URL
    /// 要和目标在同一个宗卷里，对换才是一瞬间的事。
    var makeStagingFolder: @Sendable () throws -> URL
    /// 复制得全不全，签名还对不对。
    var isIntact: @Sendable (URL) -> Bool
    /// 停稳了才返回。本来就没在跑也算停好了。
    var stop: @Sendable () async throws -> Void
    /// 打开「应用程序」里的那一份，确认它真的跑起来了才返回。
    var open: @Sendable () async throws -> Void
    var trash: @Sendable (URL) throws -> Void
    /// 没移成时，要不要马上叫旧的回来。被控端要，不然外面就连不进来了；主控端先把原因告诉人，再去打开旧的。
    var reopensOld = true

    /// 「应用程序」里现在那一份的版本。
    public var installedVersion: String? {
        NSDictionary(contentsOf: destination.appending(path: "Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
    }

    @concurrent public func move() async throws {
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
                if hasOld, reopensOld { try? await open() }
                throw error
            }
            isDisposable = !hasOld
            do { try await open() } catch {
                try? await stop()
                try swap(spare, replacing: hasOld, isUndoing: true)
                isDisposable = true
                if hasOld, reopensOld { try? await open() }
                throw error
            }
            if hasOld, (try? trash(spare)) != nil { isDisposable = true }
        } catch { throw explain(error) }
    }

    /// 不用移，打开「应用程序」里现在的那一份。
    @concurrent public func openInstalled() async throws {
        // 人自己拖进去的那一份，系统打开时还要拦一次。一模一样的这一份他刚放行过，不用拦第二次。
        if Self.isHeldBack(destination), let own = Self.signature(of: source), own == Self.signature(of: destination) { try? Self.removeQuarantine(from: destination) }
        try await open()
    }

    /// 有旧版就两份对换；没有就放上去，反悔时再拿下来。
    private func swap(_ spare: URL, replacing hasOld: Bool, isUndoing: Bool = false) throws {
        let status = hasOld ? renamex_np(spare.path, destination.path, UInt32(RENAME_SWAP))
            : isUndoing ? rename(destination.path, spare.path) : renamex_np(spare.path, destination.path, UInt32(RENAME_EXCL))
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// 从网上下载的应用带着这个标记，系统会从一个临时位置运行它。只去掉「应用程序」里的这一份。
    static func removeQuarantine(from copy: URL) throws {
        let inside = FileManager.default.enumerator(at: copy, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        for file in [copy] + inside where removexattr(file.path, "com.apple.quarantine", XATTR_NOFOLLOW) != 0 && errno != ENOATTR {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// 没有权限有两种，人要做的事不一样。
    private func explain(_ error: any Error) -> any Error {
        let system = error as NSError, cause = system.underlyingErrors.first.map { $0 as NSError } ?? system
        guard cause.domain == NSPOSIXErrorDomain else { return error }
        return switch Int32(cause.code) {
        case EPERM: Failure(String(localized: "系统不让 \(destination.deletingPathExtension().lastPathComponent) 换掉「应用程序」里的旧版。到「系统设置 → 隐私与安全性 → App 管理」里允许它，再试一次。"))
        case EACCES, EROFS: Failure(String(localized: "现在登录的账号不能往「应用程序」里放东西。"))
        case ENOSPC: Failure(String(localized: "硬盘满了。"))
        default: error
        }
    }
}

extension AppMover {
    /// 真的复制、对换、放进废纸篓。怎么停下、怎么打开，两个应用不一样。
    public init(to destination: URL, reopensOld: Bool = true, stop: @escaping @Sendable () async throws -> Void, open: @escaping @Sendable () async throws -> Void) {
        self.init(
            source: Bundle.main.bundleURL, destination: destination,
            makeStagingFolder: {
                try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination.deletingLastPathComponent(), create: true)
            },
            isIntact: Self.isIntact, stop: stop, open: open, trash: { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }, reopensOld: reopensOld)
    }

    /// 签名只认内容有没有变，不管是谁签的。
    @Sendable public static func isIntact(_ copy: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(copy as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode), nil) == errSecSuccess
    }

    /// 系统会不会拦下它：是下载来的，人又还没放行过。
    private static func isHeldBack(_ copy: URL) -> Bool {
        var mark = [CChar](repeating: 0, count: 256)
        guard getxattr(copy.path, "com.apple.quarantine", &mark, mark.count - 1, 0, XATTR_NOFOLLOW) > 0 else { return false }
        // 第一段是十六进制的标志，放行过的带着 0x40。
        return strtoul(mark, nil, 16) & 0x40 == 0
    }

    /// 内容一样，这个就一样。没签过名的是 nil。
    private static func signature(of copy: URL) -> Data? {
        var code: SecStaticCode?, facts: CFDictionary?
        guard SecStaticCodeCreateWithPath(copy as CFURL, [], &code) == errSecSuccess, let code, SecCodeCopySigningInformation(code, [], &facts) == errSecSuccess else { return nil }
        return (facts as? [CFString: Any])?[kSecCodeInfoUnique] as? Data
    }

    /// 那里已经有一份时，先说清楚会怎么换。
    public static func replacement(of old: String, with new: String?) -> String {
        old == new ? String(localized: "「应用程序」里已经有一份 \(old) 版。旧的放进废纸篓。")
            : new.map { String(localized: "「应用程序」里现在是 \(old) 版，会换成 \($0) 版。旧的放进废纸篓。") } ?? String(localized: "「应用程序」里现在是 \(old) 版。旧的放进废纸篓。")
    }
}
