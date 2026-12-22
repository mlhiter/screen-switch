#!/usr/bin/env swift
import AppKit
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <output-iconset-dir>\n", stderr)
    exit(1)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

func renderIcon(pixelSize: Int) -> Data {
    let size = NSSize(width: pixelSize, height: pixelSize)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = size

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let scale = CGFloat(pixelSize) / 1024.0
    let bounds = NSRect(x: 0, y: 0, width: CGFloat(pixelSize), height: CGFloat(pixelSize))
    NSColor.clear.setFill()
    bounds.fill()

    // 圆角渐变背景（macOS Big Sur+ 风格 squircle）
    let inset = 86.0 * scale
    let cardRect = bounds.insetBy(dx: inset, dy: inset)
    let cornerRadius = 210.0 * scale
    let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: cornerRadius, yRadius: cornerRadius)

    let gradient = NSGradient(
        starting: NSColor(calibratedRed: 0.10, green: 0.16, blue: 0.30, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.17, green: 0.42, blue: 0.78, alpha: 1.0)
    )!
    gradient.draw(in: cardPath, angle: 55.0)

    // 柔和内高光描边
    NSColor(calibratedWhite: 1.0, alpha: 0.16).setStroke()
    cardPath.lineWidth = max(1.0, 6.0 * scale)
    cardPath.stroke()

    // 左侧横屏主显示器（实白卡片质感）
    let primaryRect = NSRect(x: 200 * scale, y: 360 * scale, width: 390 * scale, height: 270 * scale)
    let primaryPath = NSBezierPath(roundedRect: primaryRect, xRadius: 34 * scale, yRadius: 34 * scale)
    NSColor(calibratedWhite: 1.0, alpha: 0.95).setFill()
    primaryPath.fill()

    // 主屏底座
    let standPath = NSBezierPath(
        roundedRect: NSRect(x: 315 * scale, y: 295 * scale, width: 160 * scale, height: 26 * scale),
        xRadius: 13 * scale,
        yRadius: 13 * scale
    )
    NSColor(calibratedWhite: 1.0, alpha: 0.85).setFill()
    standPath.fill()

    // 右侧竖屏副显示器（半透明玻璃描边，象征双屏/镜像切换）
    let secondaryRect = NSRect(x: 642 * scale, y: 280 * scale, width: 184 * scale, height: 425 * scale)
    let secondaryPath = NSBezierPath(roundedRect: secondaryRect, xRadius: 34 * scale, yRadius: 34 * scale)
    NSColor(calibratedWhite: 1.0, alpha: 0.24).setFill()
    secondaryPath.fill()
    NSColor(calibratedWhite: 1.0, alpha: 0.90).setStroke()
    secondaryPath.lineWidth = max(1.0, 22 * scale)
    secondaryPath.stroke()

    // 主屏内部装饰点（远程/切换信号）
    let dotRect = NSRect(x: 360 * scale, y: 460 * scale, width: 70 * scale, height: 70 * scale)
    NSColor(calibratedRed: 0.16, green: 0.48, blue: 0.88, alpha: 1.0).setFill()
    NSBezierPath(ovalIn: dotRect).fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let specs: [(name: String, pixels: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for spec in specs {
    let data = renderIcon(pixelSize: spec.pixels)
    let outURL = iconsetURL.appendingPathComponent(spec.name)
    try data.write(to: outURL)
}
