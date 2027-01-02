// 布置磁盘映像打开以后的那个窗口：swift scripts/dmg-window.swift PeaceDesk|PeaceDeskHost|PeaceDeskDemo <要做成映像的文件夹>
// 往文件夹里放两样：.background/window.tiff 是背景，.DS_Store 记着窗口多大、图标在哪。
// 不去指挥访达：那要人点授权，窗口还会在屏幕上闪。
// 背景在哪也自己写。系统生成的书签会把这台电脑的账号名和路径一起带出去。

import AppKit
import UniformTypeIdentifiers

struct Window {
    var volume: String
    var icons: [(name: String, center: CGPoint)]
    var title: [String]
    /// 每条先中文后英文，粗的一行，细的一行。
    var notes: [[(String, String)]]
}

let size = CGSize(width: 640, height: 452), iconSize = 112.0, row = 206.0
let drag = (left: 178.0, right: 462.0)
// 送去公证的包，系统只问一句；没公证的会被拦下。
let isNotarized = !(ProcessInfo.processInfo.environment["PEACEDESK_NOTARY_PROFILE"] ?? "").isEmpty
let firstLaunch = isNotarized
    ? [("第一次打开", "系统会问你要不要打开，点「打开」。"), ("First launch", "macOS asks if you want to open an app from the internet. Click Open.")]
    : [("第一次打开会被系统拦下", "点「完成」，再到「系统设置 → 隐私与安全性」，往下拉到「安全性」，点「仍要打开」。"), ("macOS blocks the first launch", "Click Done. Go to System Settings → Privacy & Security, scroll down and click Open Anyway.")]
let updating = [("更新", "不用拖。双击图标，它会问你要不要换掉旧的。"), ("Updating", "Don’t drag it. Double-click the icon, and it offers to replace the old copy.")]

func installer(_ name: String, _ title: [String]) -> Window {
    Window(volume: name, icons: [("\(name).app", CGPoint(x: drag.left, y: row)), ("Applications", CGPoint(x: drag.right, y: row))], title: title, notes: [firstLaunch, updating])
}

let windows = [
    "PeaceDesk": installer("PeaceDesk", ["装在你拿来控制另一台的 Mac 上", "For the Mac you control from"]),
    "PeaceDeskHost": installer("PeaceDeskHost", ["装在要被控制的 Mac 上", "For the Mac to be controlled"]),
    "PeaceDeskDemo": Window(volume: "PeaceDesk Demo", icons: [("PeaceDeskDemo.app", CGPoint(x: size.width / 2, y: row))], title: ["双击就能试，不用安装", "Double-click to try it. Nothing to install."],
                            notes: [firstLaunch, [("锁屏密码", "那台假的 Mac，密码是 1234。"), ("Password", "The pretend Mac’s password is 1234.")]]),
]

// MARK: 背景

let picture = "window.tiff"

func gray(_ white: CGFloat) -> NSColor { NSColor(srgbRed: white, green: white, blue: white, alpha: 1) }

func draw(_ window: Window) {
    NSGradient(starting: NSColor(srgbRed: 0.985, green: 0.988, blue: 0.996, alpha: 1), ending: NSColor(srgbRed: 0.925, green: 0.941, blue: 0.972, alpha: 1))!.draw(in: CGRect(origin: .zero, size: size), angle: 90)
    func write(_ text: String, _ font: NSFont, _ color: NSColor, in box: CGRect, _ alignment: NSTextAlignment = .left) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        (text as NSString).draw(with: box, options: [.usesLineFragmentOrigin], attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }
    write(window.title[0], .systemFont(ofSize: 20, weight: .semibold), gray(0.11), in: CGRect(x: 20, y: 38, width: size.width - 40, height: 28), .center)
    write(window.title[1], .systemFont(ofSize: 14), gray(0.36), in: CGRect(x: 20, y: 67, width: size.width - 40, height: 20), .center)

    if window.icons.count == 2 {
        let arrow = NSBezierPath(), middle = size.width / 2
        arrow.move(to: CGPoint(x: middle - 34, y: row))
        arrow.line(to: CGPoint(x: middle + 34, y: row))
        arrow.move(to: CGPoint(x: middle + 17, y: row - 17))
        arrow.line(to: CGPoint(x: middle + 34, y: row))
        arrow.line(to: CGPoint(x: middle + 17, y: row + 17))
        (arrow.lineWidth, arrow.lineCapStyle, arrow.lineJoinStyle) = (5, .round, .round)
        NSColor(srgbRed: 0.62, green: 0.68, blue: 0.78, alpha: 1).setStroke()
        arrow.stroke()
    }

    let margin = 36.0, gap = 28.0, column = (size.width - 2 * margin - gap) / 2
    var y = 322.0
    NSColor(srgbRed: 0.80, green: 0.84, blue: 0.90, alpha: 1).setFill()
    CGRect(x: margin, y: y, width: size.width - 2 * margin, height: 1).fill()
    y += 16
    for note in window.notes {
        for (index, (heading, text)) in note.enumerated() {
            let x = margin + Double(index) * (column + gap)
            write(heading, .systemFont(ofSize: 11, weight: .semibold), gray(0.20), in: CGRect(x: x, y: y, width: column, height: 15))
            write(text, .systemFont(ofSize: 11), gray(0.36), in: CGRect(x: x, y: y + 15, width: column, height: 30))
        }
        y += 50
    }
}

/// 一倍和两倍的放在同一个文件里，访达按屏幕自己挑。
func writePicture(_ window: Window, to file: URL) {
    let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.tiff.identifier as CFString, 2, nil)!
    for scale in [1, 2] {
        let context = CGContext(data: nil, width: Int(size.width) * scale, height: Int(size.height) * scale, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.translateBy(x: 0, y: size.height * CGFloat(scale))
        context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        draw(window)
        CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImagePropertyDPIWidth: 72 * scale, kCGImagePropertyDPIHeight: 72 * scale, kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]] as CFDictionary)
    }
    precondition(CGImageDestinationFinalize(destination), "背景写不出来")
}

// MARK: .DS_Store

extension Data {
    mutating func add<Number: FixedWidthInteger>(_ number: Number) { Swift.withUnsafeBytes(of: number.bigEndian) { append(contentsOf: $0) } }
    mutating func add(_ text: String) { append(contentsOf: text.utf8) }
    /// 第一个字节是长度，后面补零补到这么宽。
    mutating func add(_ text: String, width: Int) {
        append(UInt8(text.utf8.count))
        add(text)
        append(Data(count: width - 1 - text.utf8.count))
    }
}

/// 背景在哪，新式的写法。只写路径和宗卷名：编号每次做都不一样，不写，访达就按路径找。
func bookmark(volume: String, folder: String, file: String) -> Data {
    var items = Data(count: 4), places: [(key: UInt32, offset: UInt32)] = []
    func little(_ number: some FixedWidthInteger) -> Data { Swift.withUnsafeBytes(of: number.littleEndian) { Data($0) } }
    func put(_ kind: UInt32, _ body: Data) -> UInt32 {
        let offset = UInt32(items.count)
        items += little(UInt32(body.count)) + little(kind) + body + Data(count: (4 - body.count % 4) % 4)
        return offset
    }
    func text(_ value: String) -> UInt32 { put(0x0101, Data(value.utf8)) }
    func flags(_ value: UInt64, of known: UInt64) -> UInt32 { put(0x0201, little(value) + little(known) + little(UInt64(0))) }
    let path = ["Volumes", volume, folder, file].map(text)
    places.append((0x1004, put(0x0601, path.reduce(Data()) { $0 + little($1) })))
    places.append((0x1010, flags(1, of: 0xF))) // 是个文件
    places.append((0x2002, text("/Volumes/\(volume)")))
    places.append((0x2005, put(0x0901, Data(URL(filePath: "/Volumes/\(volume)", directoryHint: .isDirectory).absoluteString.utf8))))
    places.append((0x2010, text(volume)))
    places.append((0x2020, flags(0x1_0000_0081, of: 0x1_0000_13EF))) // 本机的盘
    places.append((0x2030, put(0x0500, Data()))) // 不是启动盘
    places.append((0xC001, put(0x0303, little(UInt32(2))))) // 上一级是路径里的第几个
    places.append((0xD010, put(0x0303, little(UInt32(512)))))
    let table = places.reduce(Data()) { $0 + little($1.key) + little($1.offset) + little(UInt32(0)) }
    items.replaceSubrange(0..<4, with: little(UInt32(items.count)))
    let index = little(UInt32(table.count + 12)) + little(UInt32(0xFFFF_FFFE)) + little(UInt32(1)) + little(UInt32(0)) + little(UInt32(places.count))
    let head = 48, whole = UInt32(head + items.count + index.count + table.count)
    return Data("book".utf8) + little(whole) + little(UInt32(0x1004_0000)) + little(UInt32(head)) + Data(count: 32) + items + index + table
}

/// 同一件事，老式的写法。编号和日期都留空，访达就按名字找。
func alias(volume: String, folder: String, file: String) -> Data {
    var record = Data(), tags = Data()
    func tag(_ kind: Int16, _ body: Data) {
        tags.add(kind)
        tags.add(UInt16(body.count))
        tags.append(body)
        if body.count % 2 == 1 { tags.append(0) }
    }
    func wide(_ text: String) -> Data {
        var data = Data()
        data.add(UInt16(text.utf16.count))
        for unit in text.utf16 { data.add(unit) }
        return data
    }
    tag(0, Data(folder.utf8))
    tag(2, Data("\(volume):\(folder):\(file)".utf8))
    tag(14, wide(file))
    tag(15, wide(volume))
    tag(18, Data("/\(folder)/\(file)".utf8))
    tag(19, Data("/Volumes/\(volume)".utf8))

    record.add(UInt16(0)) // 是个文件
    record.add(volume, width: 28)
    record.add(UInt32(0))
    record.add("H+")
    record.add(UInt16(5)) // 能推出的盘
    record.add(UInt32.max)
    record.add(file, width: 64)
    record.add(UInt32.max)
    record.add(UInt32(0))
    record.append(Data(count: 8))
    record.add(Int16(-1))
    record.add(Int16(-1))
    record.append(Data(count: 16))
    record.append(tags)
    record.add(Int16(-1))
    record.add(UInt16(0))

    var whole = Data(count: 4)
    whole.add(UInt16(record.count + 8))
    whole.add(UInt16(2))
    return whole + record
}

func plist(_ values: [String: Any]) -> Data { try! PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0) }

func settings(_ window: Window) -> Data {
    var entries: [(name: String, code: String, type: String, body: Data)] = []
    func blob(_ name: String, _ code: String, _ data: Data) {
        var body = Data()
        body.add(UInt32(data.count))
        entries.append((name, code, "blob", body + data))
    }
    blob(".", "bwsp", plist(["ShowStatusBar": false, "ShowToolbar": false, "ShowTabView": false, "ShowPathbar": false, "ShowSidebar": false, "ContainerShowSidebar": false, "PreviewPaneVisibility": false, "SidebarWidth": 0,
                             "WindowBounds": "{{200, 160}, {\(Int(size.width)), \(Int(size.height) + 28)}}"]))
    entries.append((".", "icvl", "type", Data("icnv".utf8)))
    blob(".", "icvp", plist(["viewOptionsVersion": 1, "arrangeBy": "none", "iconSize": iconSize, "textSize": 13.0, "labelOnBottom": true, "showIconPreview": true, "showItemInfo": false,
                             "gridSpacing": 100.0, "gridOffsetX": 0.0, "gridOffsetY": 0.0, "scrollPositionX": 0.0, "scrollPositionY": 0.0,
                             "backgroundType": 2, "backgroundColorRed": 1.0, "backgroundColorGreen": 1.0, "backgroundColorBlue": 1.0,
                             "backgroundImageAlias": alias(volume: window.volume, folder: ".background", file: picture)]))
    blob(".", "pBBk", bookmark(volume: window.volume, folder: ".background", file: picture))
    var one = Data()
    one.add(UInt32(1))
    entries.append((".", "vSrn", "long", one))
    // 开着「显示隐藏文件」的人，也别在图标中间看见它们。
    for (name, center) in window.icons + [(".background", CGPoint(x: 120, y: 900)), (".DS_Store", CGPoint(x: 320, y: 900)), (".VolumeIcon.icns", CGPoint(x: 520, y: 900))] {
        var place = Data()
        for number in [UInt32(center.x), UInt32(center.y), 0xFFFF_FFFF, 0xFFFF_0000] { place.add(number) }
        blob(name, "Iloc", place)
    }
    // 按文件名排，不分大小写，同名的再按代号。
    entries.sort { ($0.name.lowercased(), $0.code) < ($1.name.lowercased(), $1.code) }

    // 一共三块：总目录在 2048，说明在 32，唯一的一页在 4096。位置的最低五位写的是大小，2 的几次方。
    let index = 2048 | 11, summary = 32 | 5, page = 4096 | 12
    var leaf = Data()
    leaf.add(UInt32(0))
    leaf.add(UInt32(entries.count))
    for entry in entries {
        leaf.add(UInt32(entry.name.utf16.count))
        for unit in entry.name.utf16 { leaf.add(unit) }
        leaf.add(entry.code)
        leaf.add(entry.type)
        leaf.append(entry.body)
    }
    precondition(leaf.count <= 4096, "一页放不下")

    var about = Data()
    for number in [2, 0, entries.count, 1, 4096] { about.add(UInt32(number)) }

    var directory = Data()
    directory.add(UInt32(3))
    directory.add(UInt32(0))
    for place in [index, summary, page] { directory.add(UInt32(place)) }
    directory.append(Data(count: 4 * (256 - 3)))
    directory.add(UInt32(1))
    directory.append(4)
    directory.add("DSDB")
    directory.add(UInt32(1))
    for power in 0..<32 {
        let isFree = power > 5 && power < 31 && power != 11 && power != 12
        directory.add(UInt32(isFree ? 1 : 0))
        if isFree { directory.add(UInt32(1 << power)) }
    }

    var file = Data()
    file.add(UInt32(1))
    file.add("Bud1")
    for number in [2048, 2048, 2048] { file.add(UInt32(number)) }
    file.append(Data(count: 4 + 8192 - file.count))
    for (place, block) in [(32, about), (2048, directory), (4096, leaf)] { file.replaceSubrange(4 + place..<4 + place + block.count, with: block) }
    return file
}

// MARK: 开始

let arguments = CommandLine.arguments
guard arguments.count == 3, var window = windows[arguments[1]] else {
    FileHandle.standardError.write(Data("用法：swift scripts/dmg-window.swift PeaceDesk|PeaceDeskHost|PeaceDeskDemo <文件夹>\n".utf8))
    exit(2)
}
let folder = URL(filePath: arguments[2], directoryHint: .isDirectory), background = folder.appending(path: ".background")
// 名字里带上版本。两版同时打开着，访达按名字找背景，才不会拿到旧的那张。
window.volume += " " + (NSDictionary(contentsOf: folder.appending(path: "\(arguments[1]).app/Contents/Info.plist"))!["CFBundleShortVersionString"] as! String)
try FileManager.default.createDirectory(at: background, withIntermediateDirectories: true)
writePicture(window, to: background.appending(path: picture))
try settings(window).write(to: folder.appending(path: ".DS_Store"))
print(window.volume)
