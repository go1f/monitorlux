import Foundation
import AppKit
import CoreGraphics

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: make-icon.swift <output.iconset>\n", stderr)
    exit(1)
}
let outDir = URL(fileURLWithPath: args[1])
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func renderIcon(px: Int, to url: URL) throws {
    let size = CGSize(width: px, height: px)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return }

    let s = CGFloat(px)
    let inset = s * 0.09
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let corner = rect.width * 0.225
    let path = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)

    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()

    // 柔和极简 macOS 深空灰银渐变
    let bgColors = [
        CGColor(red: 0.16, green: 0.17, blue: 0.20, alpha: 1.0),
        CGColor(red: 0.10, green: 0.11, blue: 0.14, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: s), end: CGPoint(x: 0, y: 0), options: [])
    }

    // 中央柔和纯白光晕
    let center = CGPoint(x: s * 0.5, y: s * 0.53)
    let glowColors = [
        CGColor(red: 1.0, green: 0.98, blue: 0.92, alpha: 0.36),
        CGColor(red: 1.0, green: 0.96, blue: 0.88, alpha: 0.0)
    ] as CFArray
    if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: s * 0.34, options: [])
    }

    // 极简太阳圆核 + 8 道干净光芒
    ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.96))
    let coreR = s * 0.125
    ctx.fillEllipse(in: CGRect(x: center.x - coreR, y: center.y - coreR, width: coreR * 2, height: coreR * 2))

    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.92))
    ctx.setLineWidth(max(1.4, s * 0.032))
    ctx.setLineCap(.round)
    for i in 0..<8 {
        let angle = CGFloat(i) * (.pi / 4.0)
        let r1 = s * 0.185
        let r2 = s * 0.255
        ctx.move(to: CGPoint(x: center.x + cos(angle) * r1, y: center.y + sin(angle) * r1))
        ctx.addLine(to: CGPoint(x: center.x + cos(angle) * r2, y: center.y + sin(angle) * r2))
        ctx.strokePath()
    }

    // 底部 Control Center 风格纯白胶囊滑块点缀
    let barW = s * 0.48
    let barH = s * 0.085
    let barX = (s - barW) / 2
    let barY = inset + s * 0.095
    let trackPath = CGPath(roundedRect: CGRect(x: barX, y: barY, width: barW, height: barH), cornerWidth: barH / 2, cornerHeight: barH / 2, transform: nil)
    ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22))
    ctx.addPath(trackPath)
    ctx.fillPath()

    let fillW = barW * 0.68
    let fillPath = CGPath(roundedRect: CGRect(x: barX, y: barY, width: fillW, height: barH), cornerWidth: barH / 2, cornerHeight: barH / 2, transform: nil)
    ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.92))
    ctx.addPath(fillPath)
    ctx.fillPath()

    ctx.restoreGState()

    ctx.addPath(path)
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.16))
    ctx.setLineWidth(max(1, s * 0.012))
    ctx.strokePath()

    if let cgImg = ctx.makeImage() {
        let rep = NSBitmapImageRep(cgImage: cgImg)
        rep.size = size
        if let png = rep.representation(using: .png, properties: [:]) {
            try png.write(to: url)
        }
    }
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
]

for (name, px) in specs {
    try renderIcon(px: px, to: outDir.appendingPathComponent(name))
}
