#!/usr/bin/env swift
// 產生 PikminSend 專屬 AppIcon.icns
// 用法：swift scripts/make_icon.swift [來源 PNG/APNG] [輸出 .icns]
// 預設以 Resources/pikmin_idle.png 第一格（三隻皮克敏＋野餐籃）合成在 macOS 圓角方形草地背景上。
import AppKit
import Foundation

let args = CommandLine.arguments
let sourcePath = args.count > 1 ? args[1] : "Resources/pikmin_idle.png"
let outputPath = args.count > 2 ? args[2] : "Resources/AppIcon.icns"

guard let sourceImage = NSImage(contentsOfFile: sourcePath),
      let sourceCG = sourceImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("無法讀取來源圖片：\(sourcePath)\n", stderr)
    exit(1)
}

/// 找出非透明像素的範圍，裁掉多餘留白
func alphaBoundingBox(_ image: CGImage) -> CGRect {
    let w = image.width, h = image.height
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(
        data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    var minX = w, minY = h, maxX = 0, maxY = 0
    for y in 0..<h {
        for x in 0..<w where pixels[(y * w + x) * 4 + 3] > 12 {
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, y); maxY = max(maxY, y)
        }
    }
    guard maxX > minX, maxY > minY else { return CGRect(x: 0, y: 0, width: w, height: h) }
    // 點陣記憶體第 0 列即影像最上方，與 CGImage.cropping 的座標一致
    return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
}

let bbox = alphaBoundingBox(sourceCG)
guard let cropped = sourceCG.cropping(to: bbox) else {
    fputs("裁切失敗\n", stderr)
    exit(1)
}

func renderIcon(size: Int) -> Data? {
    let s = CGFloat(size)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return nil }
    ctx.interpolationQuality = .high

    // macOS Big Sur 以後的圖示格線：1024 畫布內 824 圓角方形、圓角約 185
    let inset = s * 100 / 1024
    let tile = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = tile.width * 0.2237
    let tilePath = CGPath(roundedRect: tile, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // 陰影
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03,
                  color: NSColor.black.withAlphaComponent(0.35).cgColor)
    ctx.addPath(tilePath)
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()

    // 天空漸層
    let sky = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: [
            NSColor(red: 0.62, green: 0.86, blue: 1.00, alpha: 1).cgColor,
            NSColor(red: 0.90, green: 0.97, blue: 1.00, alpha: 1).cgColor
        ] as CFArray,
        locations: [0, 1]
    )!
    ctx.drawLinearGradient(sky, start: CGPoint(x: 0, y: tile.maxY), end: CGPoint(x: 0, y: tile.minY + tile.height * 0.3), options: [])

    // 草地（微微隆起的山丘）
    let grassTop = tile.minY + tile.height * 0.34
    let hill = CGMutablePath()
    hill.move(to: CGPoint(x: tile.minX, y: grassTop))
    hill.addQuadCurve(to: CGPoint(x: tile.maxX, y: grassTop),
                      control: CGPoint(x: tile.midX, y: grassTop + tile.height * 0.12))
    hill.addLine(to: CGPoint(x: tile.maxX, y: tile.minY))
    hill.addLine(to: CGPoint(x: tile.minX, y: tile.minY))
    hill.closeSubpath()
    ctx.addPath(hill)
    ctx.clip()
    let grass = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: [
            NSColor(red: 0.47, green: 0.80, blue: 0.33, alpha: 1).cgColor,
            NSColor(red: 0.27, green: 0.62, blue: 0.24, alpha: 1).cgColor
        ] as CFArray,
        locations: [0, 1]
    )!
    ctx.drawLinearGradient(grass, start: CGPoint(x: 0, y: grassTop + tile.height * 0.12), end: CGPoint(x: 0, y: tile.minY), options: [])
    ctx.restoreGState()

    // 皮克敏與野餐籃
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()
    let maxW = tile.width * 0.80
    let maxH = tile.height * 0.70
    let aspect = CGFloat(cropped.width) / CGFloat(cropped.height)
    var drawW = maxW
    var drawH = drawW / aspect
    if drawH > maxH {
        drawH = maxH
        drawW = drawH * aspect
    }
    let drawRect = CGRect(
        x: tile.midX - drawW / 2,
        y: tile.minY + tile.height * 0.16,
        width: drawW,
        height: drawH
    )
    // 腳下的影子
    ctx.setFillColor(NSColor.black.withAlphaComponent(0.16).cgColor)
    ctx.fillEllipse(in: CGRect(x: drawRect.minX + drawW * 0.04, y: drawRect.minY - drawH * 0.03,
                               width: drawW * 0.92, height: drawH * 0.07))
    ctx.draw(cropped, in: drawRect)
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let fm = FileManager.default
let iconsetURL = fm.temporaryDirectory.appendingPathComponent("PikminSend_\(UUID().uuidString).iconset")
try? fm.createDirectory(at: iconsetURL, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: iconsetURL) }

let specs: [(name: String, size: Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024)
]
for spec in specs {
    guard let data = renderIcon(size: spec.size) else {
        fputs("產生 \(spec.name) 失敗\n", stderr)
        exit(1)
    }
    try data.write(to: iconsetURL.appendingPathComponent("\(spec.name).png"))
}
// 另存一張 1024 預覽圖，方便 README / DMG 使用
if let preview = renderIcon(size: 1024) {
    let previewPath = (outputPath as NSString).deletingPathExtension + "_1024.png"
    try preview.write(to: URL(fileURLWithPath: previewPath))
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconsetURL.path, "-o", outputPath]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else {
    fputs("iconutil 失敗 (\(iconutil.terminationStatus))\n", stderr)
    exit(1)
}
print("已產生 \(outputPath)")
