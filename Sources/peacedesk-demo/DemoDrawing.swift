#if DEBUG
import Accelerate
import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskMedia
import PeaceDeskTestKit

/// 把 `DemoDesktop` 画成一张张画面，一路采集一个。只在它的 `queue` 上用。
final class DemoPainter {
    private struct Background { var screen: DemoScreen, pixels: CGSize, isLocked: Bool, image: CGImage }

    private let desktop: DemoDesktop
    /// 正在画的这块屏。
    private var screen: DemoScreen
    private var context: CGContext?
    private var background: Background?
    private var pool: (size: CGSize, pool: CVPixelBufferPool)?
    private let conversion: vImage_ARGBToYpCbCr = {
        var range = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235, CbCrRangeMax: 240, YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16), result = vImage_ARGBToYpCbCr()
        // BT.709。系统也给了一份，但那是个可变的全局量，Swift 6 不让用。
        var matrix = vImage_ARGBToYpCbCrMatrix(R_Yp: 0.2126, G_Yp: 0.7152, B_Yp: 0.0722, R_Cb: -0.114572, G_Cb: -0.385428, B_Cb_R_Cr: 0.5, G_Cr: -0.454153, B_Cr: -0.045847)
        vImageConvert_ARGBToYpCbCr_GenerateConversion(&matrix, &range, &result, kvImageARGB8888, kvImage420Yp8_CbCr8, vImage_Flags(kvImageNoFlags))
        return result
    }()

    init(desktop: DemoDesktop) { (self.desktop, screen) = (desktop, desktop.home) }

    /// - Parameter pixels: 画成多少像素，两边都是偶数。
    func frame(of screen: DemoScreen, pixels: CGSize) -> VideoFrame? {
        guard let bitmap = draw(screen, pixels: pixels), let source = bitmap.data, let target = buffer(pixels) else { return nil }
        PictureColor.standard.tag(target)
        CVPixelBufferLockBaseAddress(target, [])
        defer { CVPixelBufferUnlockBaseAddress(target, []) }
        func plane(_ index: Int) -> vImage_Buffer {
            vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(target, index), height: vImagePixelCount(CVPixelBufferGetHeightOfPlane(target, index)),
                          width: vImagePixelCount(CVPixelBufferGetWidthOfPlane(target, index)), rowBytes: CVPixelBufferGetBytesPerRowOfPlane(target, index))
        }
        var from = vImage_Buffer(data: source, height: vImagePixelCount(bitmap.height), width: vImagePixelCount(bitmap.width), rowBytes: bitmap.bytesPerRow)
        var luma = plane(0), chroma = plane(1), info = conversion
        let order: [UInt8] = [3, 2, 1, 0]
        guard vImageConvert_ARGB8888To420Yp8_CbCr8(&from, &luma, &chroma, &info, order, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        return VideoFrame(pixels: target, capturedAt: LinkClock.now())
    }

    /// 画好的一张图。
    func image(of screen: DemoScreen, pixels: CGSize) -> CGImage? { draw(screen, pixels: pixels)?.makeImage() }

    private func buffer(_ pixels: CGSize) -> CVPixelBuffer? {
        if pool?.size != pixels {
            var created: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey: PictureColor.standard.pixelFormat, kCVPixelBufferWidthKey: Int(pixels.width), kCVPixelBufferHeightKey: Int(pixels.height),
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true
            ] as CFDictionary, &created)
            pool = created.map { (pixels, $0) }
        }
        var buffer: CVPixelBuffer?
        if let pool { CVPixelBufferPoolCreatePixelBuffer(nil, pool.pool, &buffer) }
        return buffer
    }

    // MARK: 画

    private func makeContext(_ pixels: CGSize) -> CGContext? {
        CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    private func draw(_ screen: DemoScreen, pixels: CGSize) -> CGContext? {
        self.screen = screen
        if context?.width != Int(pixels.width) || context?.height != Int(pixels.height) { context = makeContext(pixels) }
        guard let context else { return nil }
        let isLocked = desktop.machine.now.screen != .unlocked
        if background?.pixels != pixels || background?.screen != screen || background?.isLocked != isLocked {
            guard let still = makeContext(pixels) else { return nil }
            inPoints(still, size: screen.size, pixels: pixels) { drawStill(isLocked: isLocked) }
            background = still.makeImage().map { Background(screen: screen, pixels: pixels, isLocked: isLocked, image: $0) }
        }
        if let background { context.draw(background.image, in: CGRect(origin: .zero, size: pixels)) }
        inPoints(context, size: screen.size, pixels: pixels) {
            if isLocked { drawLockScreen() } else if screen.isHome { drawDesktop() } else { drawSide() }
            drawMenuBar()
        }
        return context
    }

    /// 左上角是原点，单位是点。
    private func inPoints(_ context: CGContext, size: CGSize, pixels: CGSize, _ body: () -> Void) {
        context.saveGState()
        context.translateBy(x: 0, y: pixels.height)
        context.scaleBy(x: pixels.width / size.width, y: -pixels.height / size.height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        body()
        NSGraphicsContext.restoreGraphicsState()
        context.restoreGState()
    }

    /// 不会变的：桌面背景、窗口的边框和阴影、程序坞。阴影最费工夫，每张都画的话，几块屏一起动就画不过来。
    private func drawStill(isLocked: Bool) {
        let size = screen.size, colors: [NSColor]
        if screen.isHome {
            colors = [NSColor(srgbRed: 0.13, green: 0.17, blue: 0.36, alpha: 1), NSColor(srgbRed: 0.45, green: 0.36, blue: 0.58, alpha: 1), NSColor(srgbRed: 0.93, green: 0.62, blue: 0.50, alpha: 1)]
        } else {
            // 每块一个颜色，几个窗口摆在一起分得清。
            let hue = [0.36, 0.94, 0.47, 0.60][screen.number % 4]
            colors = [NSColor(hue: hue, saturation: 0.58, brightness: 0.24, alpha: 1), NSColor(hue: hue, saturation: 0.48, brightness: 0.46, alpha: 1)]
        }
        NSGradient(colors: colors)?.draw(in: CGRect(origin: .zero, size: size), angle: 60)
        // 几道起伏的山，免得背景太空。
        for (index, alpha) in [0.10, 0.14, 0.20].enumerated() {
            let hill = NSBezierPath(), base = size.height * (0.66 + CGFloat(index) * 0.11)
            hill.move(to: CGPoint(x: 0, y: size.height))
            for step in 0...48 {
                let x = size.width * CGFloat(step) / 48
                hill.line(to: CGPoint(x: x, y: base + sin(CGFloat(step) * 0.24 + CGFloat(index) * 2.1) * size.height * 0.05 + cos(CGFloat(step) * 0.11 + CGFloat(index)) * size.height * 0.03))
            }
            hill.line(to: CGPoint(x: size.width, y: size.height))
            NSColor(srgbRed: 0.05, green: 0.06, blue: 0.18, alpha: alpha).setFill()
            hill.fill()
        }
        guard screen.isHome, !isLocked else { return }
        drawWindow(screen.note, String(localized: "备忘录"))
        drawWindow(screen.page, String(localized: "一页长文"))
        drawWindow(screen.board, String(localized: "画板"))
        drawButton(String(localized: "清空"), screen.clearButton, isOn: false)
        drawWindow(screen.panel, String(localized: "试一试"))
        drawDock()
    }

    private func drawMenuBar() {
        let bar = screen.menuBar, isLocked = desktop.machine.now.screen != .unlocked
        if !isLocked {
            NSColor(white: 1, alpha: 0.22).setFill()
            bar.fill(using: .sourceOver)
            var x: CGFloat = 16
            for (index, title) in [String(localized: "演示 Mac"), String(localized: "文件（菜单）", defaultValue: "文件"), String(localized: "编辑"), String(localized: "显示（菜单）", defaultValue: "显示"), String(localized: "窗口"), String(localized: "帮助")].enumerated() {
                let text = string(title, 13, index == 0 ? .bold : .medium, .white)
                text.draw(at: CGPoint(x: x, y: 5))
                x += text.size().width + 20
            }
        }
        let clock = string(time(.dateTime.month().day().weekday().hour().minute()), 13, .medium, .white)
        clock.draw(at: CGPoint(x: bar.maxX - clock.size().width - 16, y: 5))
        let input = string(desktop.machine.now.inputSource, 12, .medium, .white)
        input.draw(at: CGPoint(x: bar.maxX - clock.size().width - input.size().width - 36, y: 6))
    }

    private func drawDesktop() {
        for (index, file) in desktop.files.enumerated() {
            let count = desktop.counts[index].map { String(localized: "（\($0) 项）") } ?? ""
            drawIcon(file.lastPathComponent + count, file.hasDirectoryPath ? "folder.fill" : "photo.fill", in: screen.icon(index), isLifted: desktop.draggedFile == index)
        }
        let names = desktop.receivedNames
        drawIcon(names.isEmpty ? String(localized: "下载（空的）") : String(localized: "下载（\(names.count) 项）"), names.isEmpty ? "tray" : "tray.full.fill", in: screen.icon(desktop.files.count), isLifted: false)
        if let last = names.last {
            let text = string(String(localized: "收到了 \(last)"), 11, .regular, .white), icon = screen.icon(desktop.files.count)
            text.draw(in: CGRect(x: icon.minX, y: icon.maxY + 2, width: icon.width, height: 44))
        }
        drawNote()
        drawPage()
        drawBoard()
        drawTrials()
        drawHeard()
    }

    private func drawNote() {
        let area = screen.textArea, selection = desktop.selection
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: area.insetBy(dx: -4, dy: -2)).addClip()
        let glyphs = desktop.layout.glyphRange(forBoundingRect: CGRect(origin: .zero, size: area.size), in: desktop.container)
        if selection.length > 0 {
            NSColor.systemBlue.withAlphaComponent(0.28).setFill()
            desktop.layout.enumerateEnclosingRects(forGlyphRange: desktop.layout.glyphRange(forCharacterRange: selection, actualCharacterRange: nil),
                                                   withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: desktop.container) { rect, _ in
                rect.offsetBy(dx: area.minX, dy: area.minY).fill(using: .sourceOver)
            }
        } else {
            NSColor.systemBlue.setFill()
            desktop.caretRect.fill()
        }
        desktop.layout.drawGlyphs(forGlyphRange: glyphs, at: area.origin)
        NSGraphicsContext.restoreGraphicsState()
    }

    private static let words = [String(localized: "滚动试试"), String(localized: "这一页很长"), String(localized: "看字清不清楚"), String(localized: "快滑慢滑都可以"), String(localized: "远程的画面"), String(localized: "一行一行往下走"), String(localized: "松手以后还会滑一段"), String(localized: "每一行颜色不一样")]

    private func drawPage() {
        let area = screen.pageArea, height = DemoDesktop.pageLineHeight
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: area).addClip()
        let first = max(0, Int((desktop.scrolled - 16) / height)), last = min(DemoDesktop.pageLines - 1, Int((desktop.scrolled + area.height) / height))
        if first <= last {
            for line in first...last {
                let y = area.minY + 16 + CGFloat(line) * height - desktop.scrolled
                string("\(line + 1)", 12, .regular, NSColor(white: 0.62, alpha: 1)).draw(at: CGPoint(x: area.minX + 16, y: y + 2))
                let color = NSColor(hue: CGFloat(line % 12) / 12, saturation: 0.75, brightness: 0.55, alpha: 1)
                string(String(localized: "\(Self.words[line % Self.words.count])，第 \(line + 1) 行。\(Self.words[(line * 5 + 3) % Self.words.count])。"), 14, line % 8 == 0 ? .semibold : .regular, color)
                    .draw(at: CGPoint(x: area.minX + 54, y: y))
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        let share = area.height / desktop.pageLength, bar = CGRect(x: area.maxX - 9, y: area.minY + 3 + (area.height - 6) * desktop.scrolled / desktop.pageLength, width: 6, height: max(24, (area.height - 6) * share))
        NSColor(white: 0, alpha: 0.25).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3).fill()
    }

    private func drawBoard() {
        if desktop.marks(on: screen).strokes.isEmpty {
            string(String(localized: "按住左键画几笔"), 13, .regular, NSColor(white: 0.6, alpha: 1)).draw(at: CGPoint(x: screen.boardArea.minX + 16, y: screen.boardArea.minY + 12))
        }
        drawStrokes(brightness: 0.8)
    }

    private func drawStrokes(brightness: CGFloat) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: screen.boardArea).addClip()
        for stroke in desktop.marks(on: screen).strokes {
            let path = NSBezierPath()
            path.lineWidth = 4
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.move(to: screen.fromBoard(stroke.points[0]))
            for point in stroke.points.dropFirst() { path.line(to: screen.fromBoard(point)) }
            if stroke.points.count == 1 { path.line(to: screen.fromBoard(stroke.points[0])) }
            NSColor(hue: stroke.hue, saturation: 1.6 - brightness, brightness: brightness, alpha: 1).setStroke()
            path.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// 两个按钮和一个来回跑的球，看画面顺不顺。
    private func drawTrials() {
        let marks = desktop.marks(on: screen), track = screen.track
        drawButton(String(localized: "点了 \(marks.clicks) 次"), screen.countButton, isOn: false)
        drawButton(marks.rollingSince == nil ? String(localized: "让球动起来") : String(localized: "停下"), screen.animationButton, isOn: marks.rollingSince != nil)
        NSColor(white: screen.isHome ? 0 : 1, alpha: screen.isHome ? 0.06 : 0.14).setFill()
        NSBezierPath(roundedRect: track, xRadius: track.height / 2, yRadius: track.height / 2).fill()
        // 一秒半跑一趟。照时间算，画得慢的时候也不会变慢。
        let rolled = marks.rolled + (marks.rollingSince.map { LinkClock.now() - $0 } ?? 0), turn = CGFloat(rolled) / 1_500_000
        let side = track.height - 8, travel = track.width - side - 8, x = track.minX + 4 + travel * (0.5 - 0.5 * cos(turn * .pi))
        NSColor.systemOrange.setFill()
        NSBezierPath(ovalIn: CGRect(x: x, y: track.minY + 4, width: side, height: side)).fill()
    }

    private func drawDock() {
        let size = screen.size, symbols = ["face.smiling", "safari", "envelope.fill", "calendar", "photo.on.rectangle", "music.note", "terminal", "gearshape.fill"]
        let side: CGFloat = 48, width = CGFloat(symbols.count) * (side + 10) + 14, dock = CGRect(x: (size.width - width) / 2, y: size.height - 74, width: width, height: 66)
        NSColor(white: 1, alpha: 0.28).setFill()
        NSBezierPath(roundedRect: dock, xRadius: 18, yRadius: 18).fill()
        for (index, name) in symbols.enumerated() {
            let tile = CGRect(x: dock.minX + 12 + CGFloat(index) * (side + 10), y: dock.minY + 9, width: side, height: side)
            NSColor(hue: CGFloat(index) / CGFloat(symbols.count), saturation: 0.55, brightness: 0.85, alpha: 1).setFill()
            NSBezierPath(roundedRect: tile, xRadius: 11, yRadius: 11).fill()
            drawSymbol(name, 24, .white, centeredIn: tile)
        }
    }

    /// 按了一个这边没有用处的键，说一声送到了。
    private func drawHeard() {
        guard let heard = desktop.heard, heard.display == screen.id else { return }
        let label = string(heard.text, 22, .semibold, .white), size = label.size()
        let box = CGRect(x: (screen.size.width - size.width) / 2 - 24, y: screen.size.height * 0.42, width: size.width + 48, height: size.height + 28)
        NSColor(white: 0.1, alpha: 0.82).setFill()
        NSBezierPath(roundedRect: box, xRadius: 16, yRadius: 16).fill()
        label.draw(at: CGPoint(x: box.minX + 24, y: box.minY + 14))
    }

    /// 桌面之外的屏：看得出是第几块、多大，也点得动、画得上、打得了字。
    private func drawSide() {
        let unit = screen.unit, marks = desktop.marks(on: screen)
        func line(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight, at y: CGFloat, alpha: CGFloat = 1) {
            let text = string(text, size * unit, weight, NSColor(white: 1, alpha: alpha))
            text.draw(at: CGPoint(x: (screen.size.width - text.size().width) / 2, y: screen.size.height * y))
        }
        line(time(Self.bigClock), 88, .thin, at: 0.13)
        line(String(localized: "第 \(screen.number) 块屏"), 24, .semibold, at: 0.35)
        line(String(localized: "\(screen.name)，\(Int(screen.pixels.width)) × \(Int(screen.pixels.height))"), 15, .regular, at: 0.42, alpha: 0.75)
        line(marks.typed.isEmpty ? String(localized: "点一下这里，画几笔，再打几个字") : marks.typed, 18, .medium, at: 0.515, alpha: marks.typed.isEmpty ? 0.6 : 1)
        drawTrials()
        drawButton(String(localized: "清空"), screen.clearButton, isOn: false)
        drawStrokes(brightness: 1)
        drawHeard()
    }

    private func drawLockScreen() {
        let size = screen.size, now = desktop.machine.now
        NSColor(white: 0, alpha: 0.35).setFill()
        CGRect(origin: .zero, size: size).fill(using: .sourceOver)
        let clock = string(time(Self.bigClock), 96, .semibold, NSColor(white: 1, alpha: 0.9))
        clock.draw(at: CGPoint(x: (size.width - clock.size().width) / 2, y: size.height * 0.12))
        let face = CGRect(x: size.width / 2 - 36, y: size.height * 0.50, width: 72, height: 72)
        NSColor(white: 1, alpha: 0.25).setFill()
        NSBezierPath(ovalIn: face).fill()
        drawSymbol("person.fill", 34, .white, centeredIn: face)
        let field = screen.passwordField, count = max(desktop.typedPassword.count, now.passwordField.count)
        NSColor(white: 1, alpha: 0.25).setFill()
        NSBezierPath(roundedRect: field, xRadius: 16, yRadius: 16).fill()
        string(count == 0 ? String(localized: "输入密码") : String(repeating: "●", count: min(count, 16)), count == 0 ? 14 : 11, .regular, NSColor(white: 1, alpha: count == 0 ? 0.6 : 1)).draw(at: CGPoint(x: field.minX + 14, y: field.minY + (count == 0 ? 7 : 9)))
        let hint = string(desktop.isPasswordWrong ? String(localized: "密码不对，再试一次。演示的密码是 \(DemoDesktop.password)") : String(localized: "演示的密码是 \(DemoDesktop.password)，打完按回车"), 13, .regular, NSColor(white: 1, alpha: 0.85))
        hint.draw(at: CGPoint(x: (size.width - hint.size().width) / 2, y: field.maxY + 14))
    }

    // MARK: 零件

    /// 分钟变了才重画，所以不写秒。
    private func time(_ style: Date.FormatStyle) -> String { desktop.time().formatted(style.locale(.interface)) }

    /// 大时钟和 macOS 锁屏上的一样，不写上午下午。
    private static let bigClock = Date.FormatStyle.dateTime.hour(.defaultDigits(amPM: .omitted)).minute()

    private func string(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
    }

    private func drawWindow(_ rect: CGRect, _ title: String) {
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(white: 0, alpha: 0.35)
        shadow.shadowBlurRadius = 18
        shadow.shadowOffset = NSSize(width: 0, height: -6)
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 11, yRadius: 11).fill()
        NSGraphicsContext.restoreGraphicsState()
        for (index, color) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
            color.setFill()
            NSBezierPath(ovalIn: CGRect(x: rect.minX + 13 + CGFloat(index) * 20, y: rect.minY + 13, width: 12, height: 12)).fill()
        }
        let text = string(title, 13, .semibold, NSColor(white: 0.25, alpha: 1))
        text.draw(at: CGPoint(x: rect.midX - text.size().width / 2, y: rect.minY + 11))
        NSColor(white: 0, alpha: 0.08).setFill()
        CGRect(x: rect.minX, y: rect.minY + 37, width: rect.width, height: 1).fill(using: .sourceOver)
    }

    private func drawButton(_ title: String, _ rect: CGRect, isOn: Bool) {
        (isOn ? NSColor.systemBlue : NSColor(white: 0.92, alpha: 1)).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
        let text = string(title, rect.height > 26 ? max(13, rect.height * 0.4) : 12, .medium, isOn ? .white : NSColor(white: 0.15, alpha: 1)), size = text.size()
        text.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
    }

    private func drawIcon(_ title: String, _ symbol: String, in rect: CGRect, isLifted: Bool) {
        let picture = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 60)
        drawSymbol(symbol, 44, isLifted ? .systemYellow : NSColor(srgbRed: 0.62, green: 0.82, blue: 1, alpha: 1), centeredIn: picture)
        let text = string(title, 12, .medium, .white), size = text.size()
        text.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.minY + 64))
    }

    private var symbols: [String: NSImage] = [:]

    private func drawSymbol(_ name: String, _ size: CGFloat, _ color: NSColor, centeredIn rect: CGRect) {
        let key = "\(name) \(size) \(color)"
        if symbols[key] == nil {
            symbols[key] = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: .regular).applying(.init(paletteColors: [color])))
        }
        guard let image = symbols[key] else { return }
        image.draw(in: CGRect(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2, width: image.size.width, height: image.size.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}
#endif
