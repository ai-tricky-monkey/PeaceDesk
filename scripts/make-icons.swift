// 画两个应用的图标：swift scripts/make-icons.swift
// 图形全是自己画的，不用系统符号：SF Symbols 的许可不允许拿来做应用图标。

import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

let resources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources")

struct Icon {
    var name: String
    var top: CGColor
    var bottom: CGColor
    /// 屏幕里画什么。坐标是 1024 的画布，原点在左上角。
    var draw: (_ context: CGContext, _ lineWidth: CGFloat) -> Void
}

func color(_ hex: UInt32) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
}

let screen = CGRect(x: 252, y: 300, width: 520, height: 344)

let icons = [
    // 主控端：屏幕里有一个指针。
    Icon(name: "PeaceDesk", top: color(0x4C9BFF), bottom: color(0x1450D8)) { context, _ in
        let outline: [(CGFloat, CGFloat)] = [(0, 0), (0, 17), (3.9, 13.3), (6.6, 19.5), (9.4, 18.3), (6.8, 12.2), (12.2, 12.2)]
        context.addLines(between: outline.map { CGPoint(x: 448 + $0.0 * 11.5, y: 362 + $0.1 * 11.5) })
        context.closePath()
        context.setLineWidth(18)
        context.drawPath(using: .fillStroke)
    },
    // 被控端：屏幕里是一个往外发的信号。
    Icon(name: "PeaceDeskHost", top: color(0x3BCFA4), bottom: color(0x08766A)) { context, lineWidth in
        let center = CGPoint(x: screen.midX, y: 556)
        context.fillEllipse(in: CGRect(x: center.x - 32, y: center.y - 32, width: 64, height: 64))
        context.setLineWidth(lineWidth)
        for radius in [96.0, 172] {
            context.addArc(center: center, radius: radius, startAngle: -.pi * 0.78, endAngle: -.pi * 0.22, clockwise: false)
            context.strokePath()
        }
    },
]

func picture(_ icon: Icon, pixels: Int) -> CGImage {
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(pixels) / 1_024
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: scale, y: -scale)

    let body = RoundedRectangle(cornerRadius: 185, style: .continuous).path(in: CGRect(x: 100, y: 100, width: 824, height: 824)).cgPath
    context.saveGState()
    // 阴影不受坐标变换影响，偏移按像素算，往下为负。
    context.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 20 * scale, color: CGColor(gray: 0, alpha: 0.3))
    context.addPath(body)
    context.setFillColor(icon.bottom)
    context.fillPath()
    context.restoreGState()
    context.saveGState()
    context.addPath(body)
    context.clip()
    context.drawLinearGradient(CGGradient(colorsSpace: nil, colors: [icon.top, icon.bottom] as CFArray, locations: nil)!, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])
    context.restoreGState()

    // 小尺寸里线太细会糊成一片，至少留 1.4 个像素。
    let lineWidth = max(44, 1.4 / scale)
    context.setStrokeColor(.white)
    context.setFillColor(.white)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.setLineWidth(lineWidth)
    context.addPath(CGPath(roundedRect: screen, cornerWidth: 56, cornerHeight: 56, transform: nil))
    context.strokePath()
    context.addLines(between: [CGPoint(x: 400, y: 744), CGPoint(x: 624, y: 744)])
    context.strokePath()
    icon.draw(context, lineWidth)
    return context.makeImage()!
}

for icon in icons {
    let folder = FileManager.default.temporaryDirectory.appending(path: "\(icon.name)-\(UUID().uuidString).iconset")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for points in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let file = folder.appending(path: "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png")
            let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, picture(icon, pixels: points * scale), nil)
            guard CGImageDestinationFinalize(destination) else { fatalError("写不了 \(file.path)") }
        }
    }
    let output = resources.appending(path: "\(icon.name).icns")
    let iconutil = try Process.run(URL(filePath: "/usr/bin/iconutil"), arguments: ["-c", "icns", folder.path, "-o", output.path])
    iconutil.waitUntilExit()
    guard iconutil.terminationStatus == 0 else { exit(1) }
    print(output.path)
}
