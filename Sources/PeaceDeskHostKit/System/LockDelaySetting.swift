import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 主动断开后多久锁屏，秒。主控端改的，记在被控机上，重启也还在。
///
/// 单独放一个文件：`HostSettings` 由界面那边整份存，两边各写各的会互相盖掉。
struct LockDelaySetting: Sendable {
    let url: URL

    /// 没记过、读不出来、不是那几种的，都是马上锁。
    var seconds: Int {
        guard let text = try? String(contentsOf: url, encoding: .utf8), let saved = Int(text), AutoLockPolicy.delayChoices.contains(saved) else { return 0 }
        return saved
    }

    /// 没写成就还是原来的，主控端看到的也是原来的。
    func save(_ seconds: Int) { try? PrivateFile.write(Data(String(seconds).utf8), to: url) }
}
