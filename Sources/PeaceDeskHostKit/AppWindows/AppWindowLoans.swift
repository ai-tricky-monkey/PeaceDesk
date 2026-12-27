import CoreGraphics
import PeaceDeskLink
import Foundation
import Synchronization

/// 从一个应用那里借来的窗口原来在哪。
struct AppWindowLoan: Codable, Equatable, Sendable {
    var id = UUID()
    /// 换一个标签页，就换成那一个的编号。
    var window: CGWindowID
    var process: pid_t
    /// 进程号会再拿来用，启动的时刻也一样，才是同一个应用。
    var startedAt: UInt64
    var screen: AppWindowSystem.Screen
    var frame: CGRect

    /// 那块屏在桌面上挪了位置，就跟着挪。拔掉了就放进主屏，大小不一样时别露在外面。
    func home(on screens: [AppWindowSystem.Screen]) -> CGRect? {
        guard let now = screens.first(where: { $0.id == screen.id }) ?? screens.first(where: { $0.frame.origin == .zero }) else { return nil }
        var frame = frame.offsetBy(dx: now.frame.minX - screen.frame.minX, dy: now.frame.minY - screen.frame.minY)
        guard now.frame.size != screen.frame.size else { return frame }
        frame.origin.x = max(now.frame.minX, min(frame.minX, now.frame.maxX - frame.width))
        frame.origin.y = max(now.frame.minY, min(frame.minY, now.frame.maxY - frame.height))
        return frame
    }
}

/// 借着还没还的窗口，在盘上也记一份：被控端崩了，或者来不及收尾就退了，下次启动时照着送回去。
final class AppWindowLoans: Sendable {
    private let url: URL?
    private let loans: Mutex<[AppWindowLoan]>

    /// - Parameter url: 测试时可以不落盘。
    init(url: URL? = nil) {
        self.url = url
        loans = Mutex(url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([AppWindowLoan].self, from: $0) } ?? [])
    }

    var all: [AppWindowLoan] { loans.withLock(\.self) }

    /// 存不下来就抛错，记着的不变。
    func save(_ loan: AppWindowLoan) throws { try change { $0 = $0.filter { $0.id != loan.id } + [loan] } }
    func remove(_ loan: AppWindowLoan) { try? change { $0.removeAll { $0.id == loan.id } } }

    private func change(_ change: (inout [AppWindowLoan]) -> Void) throws {
        try loans.withLock { loans in
            var new = loans
            change(&new)
            if let url {
                if new.isEmpty { unlink(url.path) } else { try PrivateFile.write(JSONEncoder().encode(new), to: url) }
            }
            loans = new
        }
    }
}
