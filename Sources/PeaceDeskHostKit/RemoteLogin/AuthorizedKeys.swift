import CryptoKit
import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 终端免密登录的名单：authorized_keys 里每台设备占一行，别人的行一个字节都不动。
public struct AuthorizedKeys: Sendable {
    private let url: URL

    public init(url: URL) { self.url = url }

    public static var ofCurrentUser: AuthorizedKeys {
        AuthorizedKeys(url: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/authorized_keys"))
    }

    /// 让这台设备免密登录，也能映射端口。它原来有一行就替换掉，一台设备只留一把钥匙。
    /// - Parameter publicKeyLine: 主控端的 `TerminalKey.publicKeyLine`。
    public func authorize(_ publicKeyLine: String, for device: DeviceID) throws {
        let key = try Self.reassembled(publicKeyLine)
        try replaceLines(of: device, with: Data("restrict,pty,port-forwarding \(key) ".utf8) + Self.mark(of: device))
    }

    public func revoke(_ device: DeviceID) throws { try replaceLines(of: device, with: nil) }

    /// 还有钥匙在里面的那几台，名单里早就没有的也算。
    public func devices() throws -> [DeviceID] {
        try Self.lines(of: Self.read(url) ?? Data()).compactMap { line in
            let digits = Array((Self.fields(of: line).last ?? Data()).dropFirst("peacedesk:".utf8.count))
            let raw = stride(from: 0, to: digits.count, by: 2).compactMap { UInt8(String(decoding: digits[$0..<min($0 + 2, digits.count)], as: UTF8.self), radix: 16) }
            // 是不是它的，和撤销时用同一个办法认。
            guard let device = DeviceID(broadcast: Data(raw).base64EncodedString()), Self.belongs(line, to: device) else { return nil }
            return device
        }
    }

    /// 这台设备现在能用哪把钥匙免密登录，格式和 `TerminalKey.publicKeyLine` 相同，可以直接比较。
    /// 主控端换过钥匙时两者不相等，要当作没有授权。
    public func authorizedKey(for device: DeviceID) throws -> String? {
        try authorizedLine(for: device)?.suffix(3).prefix(2).map { String(decoding: $0, as: UTF8.self) }.joined(separator: " ")
    }

    /// 那把钥匙还能不能用来映射端口。旧版写的是 `restrict,pty`，只能开终端，再授权一次才换成新的。
    /// 不自动替它换：用户可能自己给那一行加过限制。
    public func allowsForwarding(for device: DeviceID) throws -> Bool {
        guard let fields = try authorizedLine(for: device) else { return false }
        // 和系统读得一样：从左到右，后写的说了算。
        return fields.dropLast(3).joined().split(separator: UInt8(ascii: ",")).reduce(true) { isAllowed, option in
            switch String(decoding: option, as: UTF8.self).lowercased() {
            case "restrict", "no-port-forwarding": false
            case "port-forwarding": true
            default: isAllowed
            }
        }
    }

    private func authorizedLine(for device: DeviceID) throws -> [Data]? {
        try Self.lines(of: Self.read(url) ?? Data()).lazy.filter { Self.belongs($0, to: device) }.map(Self.fields).first { $0.count >= 3 }
    }

    private func replaceLines(of device: DeviceID, with replacement: Data?) throws {
        let file = try realFile(), folder = file.deletingLastPathComponent(), manager = FileManager.default
        if replacement != nil { try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        // 应用和 `PeaceDeskHost --remove-device` 可能同时在改，后写的不能把先写的盖掉。
        let lock = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard lock >= 0 else {
            if errno == ENOENT { return }
            throw LinkError.socket(String(localized: "打开 \(folder.path)"), errno)
        }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw LinkError.socket(String(localized: "锁定 \(folder.path)"), errno) }

        let existing = try Self.read(file)
        if existing == nil, replacement == nil { return }
        let lines = Self.lines(of: existing ?? Data())
        var updated: [Data] = [], pending = replacement
        for line in lines {
            guard Self.belongs(line, to: device) else { updated.append(line); continue }
            if let line = pending { updated.append(line); pending = nil }
        }
        if let line = pending { updated.append(line) }
        guard updated != lines else { return }
        let mode = existing == nil ? nil : try manager.attributesOfItem(atPath: file.path)[.posixPermissions]
        try PrivateFile.write(updated.reduce(into: Data()) { $0 += $1 + [0x0A] }, to: file)
        if let mode { try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path) }
    }

    /// 是符号链接就改它指向的文件：把链接换成普通文件，用户的 dotfiles 仓库从此就和它脱节了。
    /// `resolvingSymlinksInPath` 不够用，目标还不存在时它会原样返回链接本身。
    private func realFile() throws -> URL {
        var file = url
        for _ in 0..<Int(MAXSYMLINKS) {
            let folder = file.deletingLastPathComponent().resolvingSymlinksInPath()
            file = folder.appendingPathComponent(file.lastPathComponent)
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: file.path) else { return file }
            file = target.hasPrefix("/") ? URL(fileURLWithPath: target) : folder.appendingPathComponent(target)
        }
        throw LinkError.socket(String(localized: "打开 \(url.path)"), ELOOP)
    }

    /// 只有「文件不存在」算空。读不了要报错，否则写回去时用户原有的钥匙就全没了。
    private static func read(_ file: URL) throws -> Data? {
        do { return try Data(contentsOf: file) } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    /// 按字节切，不转成字符串：备注可能不是 UTF-8。
    private static func lines(of content: Data) -> [Data] {
        var lines = content.split(separator: 0x0A, omittingEmptySubsequences: false).map { Data($0) }
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }

    private static func fields(of line: Data) -> [Data] {
        line.split { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }.map { Data($0) }
    }

    /// 只看行尾的编号：用户给这行加过选项、复制过一份，撤销时也要一起删掉。
    private static func belongs(_ line: Data, to device: DeviceID) -> Bool {
        let fields = fields(of: line)
        return fields.last == mark(of: device) && fields.first?.first != UInt8(ascii: "#")
    }

    private static func mark(of device: DeviceID) -> Data {
        Data(("peacedesk:" + device.raw.map { String(format: "%02x", $0) }.joined()).utf8)
    }

    /// 解出公钥再重新拼装。对方给的字符串原样写进去的话，夹一个换行或选项就能多开一扇门。
    private static func reassembled(_ line: String) throws -> String {
        let type = "ecdsa-sha2-nistp256", header = Data([0, 0, 0, 19]) + Data(type.utf8) + Data([0, 0, 0, 8]) + Data("nistp256".utf8) + Data([0, 0, 0, 65])
        let fields = line.split(separator: " ")
        guard line.utf8.count <= 1024, !line.unicodeScalars.contains(where: { $0.value < 0x20 }), fields.count >= 2, fields[0] == type,
              let blob = Data(base64Encoded: String(fields[1])), blob.starts(with: header), blob.count == header.count + 65,
              let key = try? P256.Signing.PublicKey(x963Representation: blob.suffix(65)) else {
            throw LinkError.malformed(String(localized: "终端公钥"))
        }
        return "\(type) \((header + key.x963Representation).base64EncodedString())"
    }
}
