#if DEBUG
import AppKit
import PeaceDeskCore
import PeaceDeskTestKit

/// 把假桌面画成图片，检查和配图用。不连接，也不开窗口。
enum DemoPictures {
    /// 和现在几点无关，每次画出来都一样。
    private static let time = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 6, day: 9, hour: 9, minute: 41))!

    @MainActor static func write(to folder: URL) -> Never {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let home = folder.appending(path: "home"), files = try DemoFiles.make(in: home), received = home.appending(path: String(localized: "下载/PeaceDesk"))
            try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)
            let machine = FakeHostMachine(width: 64, height: 64)
            machine.setDisplays([DemoHost.builtIn, DemoHost.external])
            let desktop = DemoDesktop(machine: machine, clipboard: .init("io.peacedesk.demo.pictures"), drag: .init("io.peacedesk.demo.pictures.drag"), files: files, received: received,
                                      keyboard: DemoDesktop.readKeyboard(), time: { time })
            let painter = DemoPainter(desktop: desktop)
            func save(_ name: String, _ bitmap: NSBitmapImageRep?) throws {
                guard let png = bitmap?.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
                try png.write(to: folder.appending(path: name + ".png"))
            }
            func bitmap(of display: UInt32, scale: CGFloat) -> NSBitmapImageRep? {
                // 前面排着的键鼠都要先处理完。
                desktop.queue.sync {
                    desktop.look()
                    return desktop.screen(display).flatMap { painter.image(of: $0, pixels: CGSize(width: $0.pixels.width * scale, height: $0.pixels.height * scale)) }
                }.map(NSBitmapImageRep.init)
            }
            func save(_ name: String, _ display: UInt32 = 1, scale: CGFloat = 1) throws { try save(name, bitmap(of: display, scale: scale)) }
            func at(_ x: Float, _ y: Float, _ display: UInt32 = 0) -> PointerPosition { PointerPosition(sequence: 0, x: x, y: y, display: display) }
            func click(_ place: PointerPosition, times: UInt8 = 1) { for isDown in [true, false] { desktop.take(.button(0, isDown: isDown, clickCount: times, at: place, flags: [])) } }
            func press(_ codes: [UInt16], _ flags: ModifierFlags = []) { for code in codes { desktop.take(.key(code: code, isDown: true, isRepeat: false, flags: flags)) } }
            func draw(from x: Float, _ y: Float, on display: UInt32 = 0) {
                desktop.take(.button(0, isDown: true, clickCount: 1, at: at(x, y, display), flags: []))
                for step in 0..<40 { desktop.move(to: at(x + Float(step) * 0.005, y + 0.05 * sin(Float(step) * 0.3), display)) }
                desktop.take(.button(0, isDown: false, clickCount: 1, at: at(x + 0.2, y, display), flags: []))
            }
            desktop.lookAtFolders()
            try save("desktop")
            let untouched = bitmap(of: 1, scale: 0.5)?.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
            // 在画板上画一道，打几个字，滚一段。
            draw(from: 0.06, 0.74)
            press([4, 14, 37, 37, 31, 49])
            desktop.take(.scroll(ScrollDelta(x: 0, y: -700, isPrecise: true), at: at(0.6, 0.4), flags: []))
            click(at(0.39, 0.67))
            press([48], .command)
            try save("used")
            click(at(0.1, 0.2), times: 3)
            try save("selected")
            machine.setScreen(.locked)
            press([18, 19, 20])
            try save("locked")
            machine.setScreen(.unlocked)
            // 第二块屏，和主控端另外加的一块。两块屏各记各的。
            try save("external", DemoDesktop.externalDisplay)
            draw(from: 0.08, 0.3, on: DemoDesktop.externalDisplay)
            press([4, 14, 37, 37, 31])
            for _ in 0..<3 { click(at(0.365, 0.65, DemoDesktop.externalDisplay)) }
            try save("external-used", DemoDesktop.externalDisplay)
            let added = FakeHostMachine.display(FakeHostMachine.virtualDisplayID + 1, name: "PeaceDesk 2", width: 3_024, height: 1_890, isVirtual: true)
            machine.setDisplays([DemoHost.builtIn, DemoHost.external, added])
            try save("added", added.id)
            // 主控端要一块和自己一样大的屏，桌面就挪到那一块上。
            machine.setDisplays([DemoHost.builtIn, FakeHostMachine.display(FakeHostMachine.virtualDisplayID, name: String(localized: "虚拟屏"), width: 3_456, height: 2_158, isVirtual: true)])
            try save("wide", FakeHostMachine.virtualDisplayID, scale: 0.5)

            // 站在它前面看到的：平时、遮着、熄着。
            machine.setDisplays([DemoHost.builtIn])
            NSApplication.shared.appearance = NSAppearance(named: .aqua)
            let front = DemoFrontWindow { _ in }
            front.picture.minute = { 0 }
            for (name, seen) in [("front", DemoFront(picture: untouched)), ("front-covered", DemoFront(isCovered: true)), ("front-asleep", DemoFront(isAsleep: true))] {
                front.picture.show(seen)
                guard let frame = front.window?.contentView?.superview else { continue }
                frame.layoutSubtreeIfNeeded()
                let drawn = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)
                if let drawn { frame.cacheDisplay(in: frame.bounds, to: drawn) }
                try save(name, drawn)
            }
            exit(EXIT_SUCCESS)
        } catch {
            print(String(localized: "没画成：\(String(describing: error))"))
            exit(EXIT_FAILURE)
        }
    }
}
#endif
