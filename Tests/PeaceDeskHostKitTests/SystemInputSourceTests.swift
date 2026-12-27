import AppKit
import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 只用替身。唯一碰真系统的是读一次输入法列表，不切换、不投递。
@MainActor
final class SystemInputSourceTests: XCTestCase {
    private final class FakeMac: Sendable {
        struct State {
            var sources: [InputSourceSwitcher.Source] = [.abc(isCurrent: true), .pinyin(isCurrent: false)]
            var isSelectionRefused = false
            var isCapsLockSwitching = false
            var log: [String] = []
            var onChange: (@Sendable () -> Void)?
        }
        let state = Mutex(State())

        var log: [String] { state.withLock { $0.log } }
        func add(_ entry: String) { state.withLock { $0.log.append(entry) } }
    }

    private let mac = FakeMac()

    private func switcher(hotKeys: @escaping @Sendable () -> [String: Any] = { [:] }) -> InputSourceSwitcher {
        let system = InputSourceSwitcher.System(
            readHotKeys: hotKeys,
            sources: { [mac] in mac.state.withLock { $0.sources } },
            select: { [mac] id in
                mac.add("select \(id)")
                return mac.state.withLock { !$0.isSelectionRefused }
            },
            bounceFocus: { [mac] in mac.add("bounce") },
            isCapsLockSwitching: { [mac] in mac.state.withLock { $0.isCapsLockSwitching } },
            toggleCapsLock: { [mac] in mac.add("toggle") },
            observeChanges: { [mac] onChange in
                mac.state.withLock { $0.onChange = onChange }
                return { [mac] in mac.state.withLock { $0.onChange = nil } }
            }
        )
        return InputSourceSwitcher(system: system) { [mac] event in
            guard case .key(let code, let isDown, _, let flags) = event else { return XCTFail("只该按键") }
            mac.add("\(code) \(isDown ? "down" : "up") \(String(flags.rawValue, radix: 16))")
        } post: { [mac] event in
            mac.add("caps \(String(event.getIntegerValueField(CGEventField(rawValue: 149)!), radix: 16))")
        }
    }

    nonisolated private static func hotKey(_ enabled: Any, _ parameters: [Any]) -> [String: Any] {
        ["enabled": enabled, "value": ["parameters": parameters, "type": "standard"]]
    }

    // MARK: 切换

    /// 数值取自一台真机：⌘⇧空格选上一个输入法，另一个关掉了。
    func testPressesTheShortcutTheUserSet() async {
        let outcome = await switcher { ["60": Self.hotKey(true, [32, 49, 1_179_648]), "61": Self.hotKey(false, [32, 49, 1_179_648])] }.switchToNext()
        XCTAssertEqual(outcome, .pressedShortcut)
        XCTAssertEqual(mac.log, ["56 down 20000", "55 down 120000", "49 down 120000", "49 up 120000", "55 up 20000", "56 up 0"])
    }

    func testReadsBothShortcutsAndTheirDefaults() {
        let read = InputSourceSwitcher.shortcut
        let controlSpace = SystemShortcut(code: 49, flags: .control), controlOptionSpace = SystemShortcut(code: 49, flags: [.control, .option])
        XCTAssertEqual(read([:]), controlSpace, "没动过这项设置时，偏好里没有它")
        XCTAssertEqual(read(["60": ["enabled": 1]]), controlSpace, "只记了开关，没记按键")
        XCTAssertEqual(read(["60": Self.hotKey(false, [32, 49, 262_144])]), controlOptionSpace)
        XCTAssertEqual(read(["60": Self.hotKey(0, []), "61": Self.hotKey(1, [65_535, 105, 8_388_608])]), SystemShortcut(code: 105, flags: .function), "开关可能存成数字")
        XCTAssertNil(read(["60": Self.hotKey(false, []), "61": Self.hotKey(false, [])]))
    }

    /// 偏好文件里什么都可能有：认不出的跳过，不能崩溃，也不能按错键。
    func testUnusableShortcutsAreSkipped() {
        let off = Self.hotKey(false, [])
        for parameters: [Any] in [[], [32, 49], [32, 65_535, 262_144], [32, 70_000, 0], [32, -1, 0], [32, 49, -5], ["a", "b", "c"]] {
            XCTAssertNil(InputSourceSwitcher.shortcut(in: ["60": Self.hotKey(true, parameters), "61": off]), "\(parameters)")
        }
    }

    func testSelectsDirectlyOnlyWhenBothShortcutsAreOff() async {
        let off: @Sendable () -> [String: Any] = { ["60": Self.hotKey(false, []), "61": Self.hotKey(false, [])] }
        var outcome = await switcher(hotKeys: off).switchToNext()
        XCTAssertEqual(outcome, .selected("简体拼音"))
        XCTAssertEqual(mac.log, ["select pinyin", "bounce"], "从英文布局选中输入法后常常不生效，要让焦点走一个来回")

        mac.state.withLock { $0 = .init(sources: [.abc(isCurrent: false), .pinyin(isCurrent: true)]) }
        outcome = await switcher(hotKeys: off).switchToNext()
        XCTAssertEqual(outcome, .selected("ABC"), "到底了从头来")
        XCTAssertEqual(mac.log, ["select abc"], "键盘布局选中就生效，不必打扰焦点")

        mac.state.withLock { $0.isSelectionRefused = true }
        outcome = await switcher(hotKeys: off).switchToNext()
        XCTAssertEqual(outcome, .refused)
    }

    /// 只有一个输入法时系统不拦这个快捷键，按下去会落进前台应用。
    func testDoesNothingWithASingleSource() async {
        mac.state.withLock { $0.sources = [.abc(isCurrent: true)] }
        let outcome = await switcher().switchToNext()
        XCTAssertEqual(outcome, .nothingToSwitchTo)
        XCTAssertEqual(mac.log, [])
    }

    func testCurrentNameFollowsTheSystem() {
        XCTAssertEqual(switcher().currentName, "ABC")
        mac.state.withLock { $0.sources = [] }
        XCTAssertNil(switcher().currentName)
    }

    /// 按被控机自己的快捷键换的，也要报出来。
    func testReportsTheNameHoweverItWasChanged() async {
        let watching = Task { [switcher = switcher()] in
            var names: [String] = []
            for await name in switcher.names() {
                names.append(name)
                if names.count == 2 { break }
                mac.state.withLock { $0.sources = [.abc(isCurrent: false), .pinyin(isCurrent: true)] }
                mac.state.withLock { $0.onChange }?()
            }
            return names
        }
        // 不报出来的话会一直等下去。
        let limit = Task {
            try await Task.sleep(for: .seconds(5))
            watching.cancel()
        }
        let names = await watching.value
        limit.cancel()
        XCTAssertEqual(names, ["ABC", "简体拼音"])
        XCTAssertNil(mac.state.withLock { $0.onChange }, "没人看了就别再听")
    }

    // MARK: 大写锁定

    func testCapsLockIsHandedToTheSystemWhenItSwitchesInputSources() {
        mac.state.withLock { $0.isCapsLockSwitching = true }
        let switcher = switcher()
        switcher.refreshCapsLockSetting()
        switcher.pressCapsLock(isDown: true, isScreenLocked: false)
        XCTAssertEqual(mac.log, ["caps 40a00"], "短按切换、长按锁定由系统看间隔决定，按下当时就要投递")
        switcher.pressCapsLock(isDown: false, isScreenLocked: false)
        XCTAssertEqual(mac.log, ["caps 40a00", "caps 40b00"])
    }

    func testCapsLockTogglesOnPressOtherwise() {
        let switcher = switcher()
        switcher.refreshCapsLockSetting()
        switcher.pressCapsLock(isDown: true, isScreenLocked: false)
        switcher.pressCapsLock(isDown: false, isScreenLocked: false)
        XCTAssertEqual(mac.log, ["toggle"])
    }

    /// 「用大写锁定键切换输入法」是登录用户自己的设置，锁屏界面不认。
    func testCapsLockTogglesOnTheLockScreen() {
        mac.state.withLock { $0.isCapsLockSwitching = true }
        let switcher = switcher()
        switcher.refreshCapsLockSetting()
        switcher.pressCapsLock(isDown: true, isScreenLocked: true)
        switcher.pressCapsLock(isDown: false, isScreenLocked: true)
        XCTAssertEqual(mac.log, ["toggle"])
    }

    /// 主控端可能重复报按下；断线时调用方会不管三七二十一补一次抬起。
    func testCapsLockPressesAreAlwaysPaired() {
        mac.state.withLock { $0.isCapsLockSwitching = true }
        let switcher = switcher()
        switcher.refreshCapsLockSetting()
        switcher.pressCapsLock(isDown: false, isScreenLocked: false)
        XCTAssertEqual(mac.log, [])
        for _ in 0..<3 { switcher.pressCapsLock(isDown: true, isScreenLocked: false) }
        // 按住的时候锁了屏：按下走的是哪条路，抬起就走哪条，否则系统以为一直按着。
        for _ in 0..<3 { switcher.pressCapsLock(isDown: false, isScreenLocked: true) }
        XCTAssertEqual(mac.log, ["caps 40a00", "caps 40b00"])
    }

    func testCapsLockSwitchingNeedsTheSettingAndSomethingToSwitchTo() {
        let both: [InputSourceSwitcher.Source] = [.abc(isCurrent: true), .pinyin(isCurrent: false)]
        let decide = InputSourceSwitcher.capsLockSwitchesInputSource
        XCTAssertTrue(decide(true, true, nil, both))
        XCTAssertTrue(decide(nil, nil, true, both), "找不到系统的查询函数时看偏好")
        XCTAssertFalse(decide(true, false, true, both), "以系统的回答为准")
        XCTAssertFalse(decide(false, true, true, both), "系统说这组输入法不适用")
        XCTAssertFalse(decide(nil, nil, nil, both), "都读不到就当普通的大写锁定")
        XCTAssertFalse(decide(true, true, true, [.abc(isCurrent: true)]))
    }

    /// 写的是 CGEvent 的私有字段。拿 AppKit 造的同一个事件对照，系统升级改了编号会在这里发现。
    func testCapsLockEventMatchesTheOneAppKitMakes() throws {
        for (isDown, phase) in [(true, 0xA00), (false, 0xB00)] {
            let mine = try XCTUnwrap(InputSourceSwitcher.capsLockEvent(isDown: isDown))
            let reference = try XCTUnwrap(NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(phase)), timestamp: 0,
                windowNumber: 0, context: nil, subtype: 8, data1: 4 << 16 | phase, data2: -1)?.cgEvent)
            XCTAssertEqual(mine.type, reference.type)
            XCTAssertEqual(mine.flags, reference.flags)
            for field: UInt32 in [83, 149, 150] {
                let field = try XCTUnwrap(CGEventField(rawValue: field))
                XCTAssertEqual(mine.getIntegerValueField(field), reference.getIntegerValueField(field), "字段 \(field.rawValue)")
            }
        }
    }

    // MARK: 这台机器上能只读验证的部分

    func testRealInputSourcesAreReadable() {
        let sources = InputSourceSwitcher.System.live.sources()
        XCTAssertEqual(sources.filter(\.isCurrent).count, 1)
        XCTAssertFalse(sources.contains { $0.id.isEmpty || $0.name.isEmpty })
    }
}

private extension InputSourceSwitcher.Source {
    static func abc(isCurrent: Bool) -> Self { .init(id: "abc", name: "ABC", kind: .romanLayout, isCurrent: isCurrent) }
    static func pinyin(isCurrent: Bool) -> Self { .init(id: "pinyin", name: "简体拼音", kind: .inputMethod, isCurrent: isCurrent) }
}
