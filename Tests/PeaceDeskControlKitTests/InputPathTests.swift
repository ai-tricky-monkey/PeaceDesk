import AppKit
import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
import PeaceDeskLink
import PeaceDeskListener
@testable import PeaceDeskShare
import PeaceDeskTestKit
import Foundation
import Synchronization
import XCTest

/// 键鼠从主控端经过假网络到被控端，注入用替身接住。
final class InputPathTests: XCTestCase {
    final class Injector: InputInjecting {
        struct Log { var events: [InputEvent] = [], moves: [PointerPosition] = [], drags = 0, cancelledDrags: [PointerPosition] = [] }
        let log = Mutex(Log())
        func aim(at display: UInt32) {}
        func movePointer(to position: PointerPosition, heldButtons: [UInt8]) {
            log.withLock {
                $0.moves.append(position)
                if !heldButtons.isEmpty { $0.drags += 1 }
            }
        }
        func inject(_ event: InputEvent) { log.withLock { $0.events.append(event) } }
        func cancelDrag(releasingAt start: PointerPosition) { log.withLock { $0.cancelledDrags.append(start) } }
    }

    struct Path {
        let network: WeakNetwork, sender: InputSender, receiver: InputReceiver, injector = Injector()
        private let links: [RealtimeLink]

        init(_ conditions: WeakNetwork.Conditions, seed: UInt64 = 1, drags: DragWatch? = nil) throws {
            let secret = RealtimeLink.makeSecret()
            let host = try RealtimeLink.host(on: SocketAddress(host: "127.0.0.1", port: 0)!, secret: secret)
            network = try WeakNetwork(to: host.localPort, conditions: conditions, seed: seed)
            let controller = try RealtimeLink.controller(to: SocketAddress(host: "127.0.0.1", port: network.port)!, secret: secret)
            let sender = InputSender(link: controller), receiver = InputReceiver(link: host, injector: injector, drags: drags)
            (self.sender, self.receiver, links) = (sender, receiver, [host, controller])
            host.start { _ = receiver.handle($0) }
            controller.start { sender.handle($0) }
        }

        func stop() {
            sender.stop()
            network.stop()
            links.forEach { $0.close() }
        }
    }

    private func key(_ code: UInt16, _ isDown: Bool) -> InputEvent { .key(code: code, isDown: isDown, isRepeat: false, flags: []) }

    private func wait(upTo seconds: Double, until done: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while !done() {
            guard Date() < deadline else { return false }
            usleep(2_000)
        }
        return true
    }

    func testEveryKeyArrivesOnceAndInOrderOnALossyNetwork() throws {
        let path = try Path(.init(roundTrip: 40, jitter: 10, loss: 0.1), seed: 4)
        defer { path.stop() }
        // 只用前 50 个键码：57 是大写锁定，走另一种事件，HeldInputs 会拦下它。
        let typed = (0..<100).flatMap { stroke -> [InputEvent] in
            let code = UInt16(stroke % 50)
            return [key(code, true), key(code, false)]
        }
        for event in typed {
            path.sender.send(event)
            usleep(3_000)
        }
        XCTAssertTrue(wait(upTo: 2) { path.injector.log.withLock { $0.events.count } >= typed.count })
        let arrived = path.injector.log.withLock { $0.events }
        let firstDifference = zip(arrived, typed).enumerated().first { $0.element.0 != $0.element.1 }?.offset
        XCTAssertTrue(arrived == typed, "到了 \(arrived.count) 个，第一处不同在 \(firstDifference.map(String.init) ?? "末尾")")
    }

    func testPointerEndsUpWhereItStoppedEvenWhenPacketsAreLost() throws {
        for seed in 1...8 as ClosedRange<UInt64> {
            let path = try Path(.init(roundTrip: 10, loss: 0.3), seed: seed)
            defer { path.stop() }
            // 主控端先说话，被控端才知道往哪里回。
            for step in 1...30 as ClosedRange<UInt32> {
                path.sender.movePointer(to: PointerPosition(sequence: step, x: Float(step) / 30, y: 0.5))
                usleep(1_000)
            }
            XCTAssertTrue(wait(upTo: 2) { path.injector.log.withLock { $0.moves.last?.sequence } == 30 }, "第 \(seed) 组")
            let sequences = path.injector.log.withLock { $0.moves.map(\.sequence) }
            XCTAssertEqual(sequences, sequences.sorted())
        }
    }

    func testMovingWithAButtonHeldIsADrag() throws {
        let path = try Path(.init())
        defer { path.stop() }
        path.sender.send(.button(0, isDown: true, clickCount: 1, at: PointerPosition(sequence: 1, x: 0.1, y: 0.1), flags: []))
        XCTAssertTrue(wait(upTo: 1) { path.injector.log.withLock { $0.events.count } == 1 })
        path.sender.movePointer(to: PointerPosition(sequence: 2, x: 0.2, y: 0.2))
        XCTAssertTrue(wait(upTo: 1) { path.injector.log.withLock { $0.drags } > 0 })
        XCTAssertTrue(path.receiver.releaseAll())
        XCTAssertEqual(path.injector.log.withLock { $0.events.last }, .button(0, isDown: false, clickCount: 1, at: PointerPosition(sequence: 2, x: 0.2, y: 0.2), flags: []))
        XCTAssertFalse(path.receiver.releaseAll())
    }

    /// 正拖着文件时断了线、停下了、主控端接过去了：先取消，不能在鼠标所在的地方松手，访达会把文件移走。
    func testADragOfFilesIsCancelledNotDroppedUnlessTheUserLetsGo() throws {
        let pasteboard = NSPasteboard.Name("peacedesk-test-\(UUID().uuidString)"), file = URL(filePath: "/tmp/peacedesk-没有这个文件"), copies = Copies()
        let path = try Path(.init(), drags: DragWatch(pasteboard: pasteboard, picked: PickedFiles()) { copies.add($0) }), injector = path.injector
        defer {
            path.stop()
            NSPasteboard.withExclusiveUse(of: pasteboard) { $0.releaseGlobally() }
        }
        var sequence: UInt32 = 0, starts: [PointerPosition] = []
        func position() -> PointerPosition {
            sequence += 1
            return PointerPosition(sequence: sequence, x: Float(sequence) / 100, y: 0.5)
        }
        /// 按下、移动、拖起了文件。
        func beginDrag() throws -> FileCopy {
            let start = position(), before = copies.all.count
            path.sender.send(.button(0, isDown: true, clickCount: 1, at: start, flags: []))
            XCTAssertTrue(wait(upTo: 2) { injector.log.withLock { $0.events.last } == .button(0, isDown: true, clickCount: 1, at: start, flags: []) })
            NSPasteboard.withExclusiveUse(of: pasteboard) {
                $0.clearContents()
                $0.writeObjects([file as NSURL])
            }
            path.sender.movePointer(to: position())
            XCTAssertTrue(wait(upTo: 2) { copies.all.count > before })
            starts.append(start)
            return try XCTUnwrap(copies.all.last)
        }
        let releases = { injector.log.withLock { $0.events.filter { if case .button(0, isDown: false, _, _, _) = $0 { true } else { false } } } }

        _ = try beginDrag()
        XCTAssertTrue(path.receiver.releaseAll())
        XCTAssertEqual(injector.log.withLock { $0.cancelledDrags }, starts)
        XCTAssertFalse(path.receiver.releaseAll(), "已经松开了")

        _ = try beginDrag()
        path.sender.send(.releaseAll)
        XCTAssertTrue(wait(upTo: 2) { injector.log.withLock { $0.cancelledDrags } == starts }, "主控端说全部抬起")

        let taken = try beginDrag()
        path.receiver.takeDrag(UUID())
        XCTAssertEqual(injector.log.withLock { $0.cancelledDrags.count }, 2, "说的不是这一次")
        path.receiver.takeDrag(taken.id)
        XCTAssertEqual(injector.log.withLock { $0.cancelledDrags }, starts)
        XCTAssertEqual(releases(), [])

        // 人自己放下的照常，之后再说接过去也不动。
        let dropped = try beginDrag()
        path.sender.send(.button(0, isDown: false, clickCount: 1, at: position(), flags: []))
        XCTAssertTrue(wait(upTo: 2) { releases().count == 1 })
        path.receiver.takeDrag(dropped.id)
        XCTAssertEqual(injector.log.withLock { $0.cancelledDrags.count }, 3)

        _ = try beginDrag()
        path.receiver.stop()
        XCTAssertEqual(injector.log.withLock { $0.cancelledDrags.count }, 4)
        XCTAssertEqual(releases().count, 1)
    }

    private final class Copies: Sendable {
        private let copies = Mutex<[FileCopy]>([])
        var all: [FileCopy] { copies.withLock { $0 } }
        func add(_ copy: FileCopy) { copies.withLock { $0.append(copy) } }
    }

    func testNothingIsInjectedOnceItHasStopped() throws {
        let path = try Path(.init())
        defer { path.stop() }
        path.sender.send(key(13, true))
        XCTAssertTrue(wait(upTo: 1) { path.injector.log.withLock { $0.events.count } == 1 })
        path.receiver.stop()
        XCTAssertEqual(path.injector.log.withLock { $0.events }, [key(13, true), key(13, false)])
        path.sender.send(key(0, true))
        path.sender.movePointer(to: PointerPosition(sequence: 1, x: 0.2, y: 0.2))
        usleep(200_000)
        XCTAssertEqual(path.injector.log.withLock { $0.events.count }, 2)
        XCTAssertTrue(path.injector.log.withLock { $0.moves.isEmpty })
    }
}
