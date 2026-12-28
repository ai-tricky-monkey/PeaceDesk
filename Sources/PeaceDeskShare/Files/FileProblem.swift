import PeaceDeskCore
import Foundation

/// 一个文件没传成，或整件事做不下去的原因。会从对方传过来，也直接显示给用户。
public struct FileProblem: Error, Equatable, Sendable {
    public enum Kind: String, Sendable {
        case notFound, noPermission, blockedByPrivacy, outsideRoots, notAFolder
        case symbolicLink, specialFile, illegalName, unfinishedTransfer, tooManyItems
        case noSpace, keepsChanging, wrongSize, wrongContent, disk
        case noAnswer, unsupported
        /// 传来的要放上剪贴板，而这期间那台 Mac 上又复制了别的。
        case clipboardChanged
        /// 那台 Mac 报来的 `blockedByPrivacy`，收到时才换成它：要去的是另一台 Mac，那边的应用也不叫这个名字。
        case blockedByPrivacyThere
        /// 对方的版本更新，报了这边不认识的原因。
        case other
    }

    public var kind: Kind
    public var detail: String

    public init(_ kind: Kind, _ detail: String = "") {
        self.kind = kind
        self.detail = detail
    }

    /// 换一个文件也一样会失败，整件事只能停下。
    var stopsTransfer: Bool { kind == .noSpace || kind == .noAnswer }

    init(code: Int32, _ action: String) {
        switch code {
        case ENOENT: self.init(.notFound)
        case EACCES, EROFS: self.init(.noPermission)
        // 隐私保护拦下来的是 EPERM，普通权限拦下来的是 EACCES，要去不同的地方解决。
        case EPERM: self.init(.blockedByPrivacy)
        case ENOTDIR: self.init(.notAFolder)
        case ELOOP: self.init(.symbolicLink)
        case EOPNOTSUPP: self.init(.specialFile)
        case ENAMETOOLONG: self.init(.illegalName, String(localized: "太长"))
        case ENOSPC, EDQUOT: self.init(.noSpace)
        default: self.init(.disk, String(localized: "\(action)：\(String(cString: strerror(code)))"))
        }
    }

    /// 系统框架抛出的错误，尽量换成底下的错误号。
    init(_ error: Error, _ action: String) {
        if let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            self.init(code: Int32(truncatingIfNeeded: underlying.code), action)
        } else {
            self.init(.disk, String(localized: "\(action)：\(error.localizedDescription)"))
        }
    }
}

extension FileProblem: LocalizedError {
    public var errorDescription: String? {
        let reason = switch kind {
        case .notFound: String(localized: "找不到，可能已被移走或改名")
        case .noPermission: String(localized: "没有权限")
        case .blockedByPrivacy: String(localized: "系统没有放行。请在这台 Mac 的「系统设置 → 隐私与安全性 → 文件与文件夹」里允许 PeaceDesk 访问")
        case .blockedByPrivacyThere: String(localized: "那台 Mac 的系统没有放行。请在那台 Mac 的「系统设置 → 隐私与安全性 → 文件与文件夹」里允许 PeaceDeskHost 访问")
        case .outsideRoots: String(localized: "不在允许访问的范围内")
        case .notAFolder: String(localized: "不是文件夹")
        case .symbolicLink: String(localized: "符号链接不传")
        case .specialFile: String(localized: "不是普通文件")
        case .illegalName: String(localized: "名字不能用")
        case .unfinishedTransfer: String(localized: "是没传完的临时文件")
        case .tooManyItems: String(localized: "文件太多")
        case .noSpace: String(localized: "磁盘空间不足")
        case .keepsChanging: String(localized: "传输期间内容一直在变")
        case .wrongSize: String(localized: "实际大小和说好的不一致")
        case .wrongContent: String(localized: "校验不一致，收到的内容已删除，请重新传")
        case .disk: String(localized: "读写出错")
        case .noAnswer: String(localized: "那台 Mac 一直没有答复，它的屏幕上可能弹出了授权提示")
        case .unsupported: String(localized: "那台 Mac 上的版本还不会做这件事")
        case .clipboardChanged: String(localized: "那台 Mac 上又复制了别的")
        case .other: String(localized: "那台 Mac 报告了一个错误")
        }
        return detail.isEmpty ? reason : String(localized: "\(reason)（\(detail)）")
    }
}

extension FileProblem: Codable {
    private enum CodingKeys: CodingKey { case kind, detail }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let reported = Kind(rawValue: try fields.decode(String.self, forKey: .kind)) ?? .other
        kind = reported == .blockedByPrivacy ? .blockedByPrivacyThere : reported
        // 说明会原样显示，去掉控制字符并限制长度，免得对方在提示里伪造内容。
        let visible = try fields.decode(String.self, forKey: .detail).unicodeScalars.filter { !$0.canDisguiseText }
        detail = String(String(String.UnicodeScalarView(visible)).prefix(200))
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(kind.rawValue, forKey: .kind)
        try fields.encode(detail, forKey: .detail)
    }
}
