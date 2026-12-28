import Foundation

/// 「反馈问题…」里写到的一台 Mac：应用的版本、系统、机型、芯片。
///
/// 这段文字会公开贴在网上，有几样还是另一台 Mac 发来的。不去抹名字和地址：抹漏一个就公开了。反过来，长得不像版本、系统、机型、芯片的，一概不要。
public struct ReportedMac: Equatable, Sendable {
    private let version: String?
    private let system: String?
    private let model: String?
    private let chip: String?

    /// - Parameters:
    ///   - system: 里面有「macOS 26.4」就行，前后别的字不要。
    ///   - model: `hw.model`，例如「Mac16,10」。
    public init(version: String?, system: String?, model: String?, chip: String? = nil) {
        // 最多三段。四段的是地址，不是版本。
        self.version = version?.wholeMatch(of: /\d{1,4}(?:\.\d{1,4}){0,2}/).map { String($0.output) }
        self.system = system?.firstMatch(of: /macOS \d{2,3}(?:\.\d{1,3}){0,2}(?![\d.])/).map { String($0.output) }
        self.model = model?.wholeMatch(of: /(?:Virtual|i)?Mac(?:BookPro|BookAir|mini|Pro)?\d{1,2},\d{1,2}/).map { String($0.output) }
        self.chip = chip?.wholeMatch(of: /Apple [AM]\d{1,2}(?: (?:Pro|Max|Ultra))?/).map { String($0.output) }
    }

    /// 这台 Mac 和正在运行的这个应用。
    public static var current: ReportedMac {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        return ReportedMac(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                           system: "macOS \(system.majorVersion).\(system.minorVersion)" + (system.patchVersion > 0 ? ".\(system.patchVersion)" : ""), model: MacModel.current, chip: MacModel.chip)
    }

    /// 「PeaceDesk 1.2，macOS 26.7.1，Mac16,5，Apple M4 Max」。
    public func described(running application: String) -> String {
        ["\(application) \(version ?? String(localized: "版本不知道"))", system ?? String(localized: "系统不知道"), model ?? String(localized: "机型不知道"), chip].compactMap(\.self).joined(separator: String(localized: "，"))
    }
}
