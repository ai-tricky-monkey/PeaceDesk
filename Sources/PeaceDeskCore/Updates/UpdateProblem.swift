import Foundation

/// 为什么没查到最新的是哪一版。
public enum UpdateProblem: Error, Equatable, Sendable {
    /// 这台 Mac 没有联网。
    case offline
    /// 有网，但是连不上 GitHub，或者它一直不回答。
    case unreachable
    /// GitHub 按网络地址限次数，同一个网络里的人合用一份。
    case askedTooOften
    /// 还没有发布过，或者只有草稿和试用版。
    case nothingPublished
    /// 回答读不懂、太大，或者 GitHub 自己出了问题。
    case unreadable

    /// - Parameter status: 回答的状态码。200 不是问题，返回 nil。
    init?(status: Int) {
        switch status {
        case 200: return nil
        case 403, 429: self = .askedTooOften
        case 404: self = .nothingPublished
        default: self = .unreadable
        }
    }

    init(_ error: any Error) {
        switch (error as? URLError)?.code {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: self = .offline
        case nil, .badServerResponse, .cannotParseResponse, .cannotDecodeRawData, .cannotDecodeContentData: self = .unreadable
        // 剩下的都是没说上话：找不到、等太久、中途断了，或者被别人挡在中间，证书对不上。
        default: self = .unreachable
        }
    }

    /// 手动查的时候说给人听。
    var explanation: String {
        switch self {
        case .offline: String(localized: "这台 Mac 没有联网，连上再试。")
        case .unreachable: String(localized: "现在连不上 GitHub，过一会儿再试。")
        case .askedTooOften: String(localized: "从这个网络问 GitHub 问得太勤了，过一小时再试。")
        case .nothingPublished: String(localized: "GitHub 上还没有发布过。")
        case .unreadable: String(localized: "GitHub 没有给出看得懂的回答，过一会儿再试。")
        }
    }
}
