import PeaceDeskCore
import Foundation

/// 检查要用到的事实。只读，不会弹窗。查不出来的是 nil，不猜。
struct HostFacts: Equatable, Sendable {
    enum RemoteLogin: Equatable, Sendable {
        case off, keysOnly, acceptsPassword
        /// 开着，但没问出它收什么。
        case on
    }

    /// 接着电源时闲置多久睡眠，0 是从不。
    var idleSleepMinutesOnAC: Int?
    var isFileVaultOn: Bool?
    var isAutoLoginOn: Bool?
    var isLockCallAvailable: Bool
    var remoteLogin: RemoteLogin?
    var isRemoteLoginOn: Bool { remoteLogin != nil && remoteLogin != .off }
    var isScreenSharingListening: Bool?
    var publicIPv6: [String]?
    var system: String
    var freeDiskBytes: Int64?
}

extension HostFacts {
    @concurrent
    static func read(remoteLoginPort: UInt16 = 22, screenSharingPort: UInt16 = 5900,
                     run: @escaping SystemCommand.Runner = { await SystemCommand.run($0, $1) }) async -> HostFacts {
        async let sleepSettings = run("/usr/bin/pmset", ["-g", "custom"])
        async let fileVault = run("/usr/bin/fdesetup", ["isactive"])
        async let remoteLogin = readRemoteLogin(on: remoteLoginPort, run)
        return await HostFacts(
            idleSleepMinutesOnAC: idleSleepMinutesOnAC(sleepSettings.output), isFileVaultOn: isFileVaultOn(fileVault.output),
            isAutoLoginOn: readAutoLogin(),
            isLockCallAvailable: ScreenLock.isSystemCallAvailable,
            remoteLogin: remoteLogin, isScreenSharingListening: isListening(on: screenSharingPort),
            publicIPv6: readPublicIPv6(), system: describeSystem(), freeDiskBytes: readFreeDiskBytes())
    }

    /// 读不出来是 nil。
    static func readAutoLogin() -> Bool? { NSDictionary(contentsOfFile: "/Library/Preferences/com.apple.loginwindow.plist").map { $0["autoLoginUser"] != nil } }

    /// `pmset -g custom` 按供电方式分段，每行是名字加数值。
    static func idleSleepMinutesOnAC(_ output: String) -> Int? {
        let lines = output.split(separator: "\n").drop { !$0.hasPrefix("AC Power") }.dropFirst().prefix { $0.hasPrefix(" ") }
        let sleep = lines.map { $0.split(separator: " ") }.first { $0.first == "sleep" }
        return sleep?.dropFirst().first.flatMap { Int($0) }
    }

    static func isFileVaultOn(_ output: String) -> Bool? { Bool(output.trimmingCharacters(in: .whitespacesAndNewlines)) }

    /// 不带凭证去连，对方会在拒绝时说明自己收哪些：`Permission denied (publickey,password,keyboard-interactive).`
    static func remoteLogin(_ output: String) -> RemoteLogin {
        guard let methods = output.firstMatch(of: /Permission denied \(([^)]*)\)/)?.1.split(separator: ",") else { return .on }
        // keyboard-interactive 也是输密码，只是换了个名字。
        return methods.contains("password") || methods.contains("keyboard-interactive") ? .acceptsPassword : .keysOnly
    }

    /// 2000::/3 是全球可达的地址段。
    static func isPublicIPv6(_ bytes: [UInt8]) -> Bool { bytes.count == 16 && bytes[0] & 0xE0 == 0x20 }

    private static func readRemoteLogin(on port: UInt16, _ run: SystemCommand.Runner) async -> RemoteLogin? {
        guard let isOn = isListening(on: port) else { return nil }
        guard isOn else { return .off }
        // 不读你的 ssh 配置、密钥和代理，免得代理弹窗；主机钥匙也不记。
        let options = ["BatchMode=yes", "PreferredAuthentications=none", "IdentityFile=none", "IdentityAgent=none", "StrictHostKeyChecking=no",
                       "UserKnownHostsFile=/dev/null", "GlobalKnownHostsFile=/dev/null", "ConnectTimeout=5"]
        return remoteLogin(await run("/usr/bin/ssh", ["-F", "none", "-p", "\(port)"] + options.flatMap { ["-o", $0] } + ["127.0.0.1", "true"]).output)
    }

    /// 只连本机，连上就断，不发任何内容。
    private static func isListening(on port: UInt16) -> Bool? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let status = withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var failure = status == 0 ? 0 : errno
        if failure == EINPROGRESS {
            var waiting = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0), size = socklen_t(MemoryLayout<Int32>.size)
            guard poll(&waiting, 1, 1_000) == 1, getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &failure, &size) == 0 else { return nil }
        }
        return failure == 0 ? true : failure == ECONNREFUSED ? false : nil
    }

    private static func readPublicIPv6() -> [String]? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        return sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap { entry -> String? in
            guard let entry = entry?.pointee, entry.ifa_flags & UInt32(IFF_UP) != 0, let address = entry.ifa_addr, address.pointee.sa_family == AF_INET6 else { return nil }
            var bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } }
            guard isPublicIPv6(bytes) else { return nil }
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            return inet_ntop(AF_INET6, &bytes, &text, socklen_t(text.count)).map { String(cString: $0) }
        }
    }

    private static func describeSystem() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let number = "\(version.majorVersion).\(version.minorVersion)" + (version.patchVersion > 0 ? ".\(version.patchVersion)" : "")
        return String(localized: "macOS \(number)（\(sysctl("kern.osversion"))），\(sysctl("hw.model"))，\(sysctl("machdep.cpu.brand_string"))")
    }

    private static func sysctl(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0 else { return String(localized: "未知") }
        var value = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return String(localized: "未知") }
        return String(decoding: value.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func readFreeDiskBytes() -> Int64? {
        try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }
}
