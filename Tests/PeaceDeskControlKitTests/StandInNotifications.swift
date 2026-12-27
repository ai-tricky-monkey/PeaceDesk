import AppKit
@testable import PeaceDeskControlKit

/// 系统通知的替身：不弹、不问、不碰通知中心，只记下要它做什么。时间自己拨。
@MainActor final class StandInNotifications {
    typealias Notice = SystemNotifications.Notice

    var permission = SystemNotifications.Permission.granted
    var isAppInFront = false
    weak var currentWindow: NSWindow?
    var now = ContinuousClock.now
    var choices = NotificationChoices()

    /// 弹出来过的，按先后。
    private(set) var posted: [Notice] = []
    /// 现在还留在通知中心里的。同一个标识的，新的顶掉旧的。
    private(set) var center: [String: Notice] = [:]
    private(set) var saved: [NotificationChoices] = []
    private(set) var timesAsked = 0, bounces = 0, activations = 0
    /// 人点了哪一条。
    private(set) var click: @MainActor (String) -> Void = { _ in }
    private var question: CheckedContinuation<Bool, Never>?

    var system: SystemNotifications {
        .init(choices: choices, saveChoices: { self.saved.append($0) }, permission: { self.permission }, askPermission: { await self.ask() },
              post: {
                  self.posted.append($0)
                  self.center[$0.id] = $0
              },
              withdraw: { self.center[$0] = nil }, listen: { self.click = $0 }, bounceIcon: { self.bounces += 1 }, activate: { self.activations += 1 },
              isAppInFront: { self.isAppInFront }, currentWindow: { self.currentWindow }, now: { self.now }, wait: { [weak self] in await self?.wait($0) })
    }

    /// 等到时间拨过去，或者不用等了。没有人拨的，测试完了也不能一直等下去。
    private func wait(_ time: Duration) async {
        let end = now + time, patience = ContinuousClock.now + .seconds(30)
        while now < end, !Task.isCancelled, .now < patience { try? await Task.sleep(for: .milliseconds(2)) }
    }

    private func ask() async -> Bool {
        timesAsked += 1
        return await withCheckedContinuation { question = $0 }
    }

    /// 系统正问着「要不要让 PeaceDesk 发通知」，人答了。
    func answer(_ allows: Bool) {
        permission = allows ? .granted : .denied
        question?.resume(returning: allows)
        question = nil
    }
}
