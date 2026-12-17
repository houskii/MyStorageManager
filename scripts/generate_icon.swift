import AppKit
import Foundation

// 磁盘环形占比图：几段圆弧是按路径统计的占比，琥珀色那段向外移出，代表可回收的空间。
// 配色与 App 内占比条一致。

guard CommandLine.arguments.count == 2 else {
    fputs("usage: generate_icon.swift OUTPUT_PNG\n", stderr)
    exit(2)
}

let size = 1024
guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
) else { exit(1) }
rep.size = NSSize(width: size, height: size)

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

/// 顺时针、从 12 点方向起算的角度 → AppKit 的数学角度。
func appKitAngle(_ clockwiseFromTop: CGFloat) -> CGFloat { 90 - clockwiseFromTop }

func ringSegment(center: NSPoint, inner: CGFloat, outer: CGFloat, from start: CGFloat, to end: CGFloat) -> NSBezierPath {
    let path = NSBezierPath()
    path.appendArc(withCenter: center, radius: outer, startAngle: appKitAngle(start), endAngle: appKitAngle(end), clockwise: true)
    path.appendArc(withCenter: center, radius: inner, startAngle: appKitAngle(end), endAngle: appKitAngle(start), clockwise: false)
    path.close()
    return path
}

func sparkle(center: NSPoint, long: CGFloat, short: CGFloat) -> NSBezierPath {
    let path = NSBezierPath()
    for index in 0..<8 {
        let radius = index.isMultiple(of: 2) ? long : short
        let angle = CGFloat(index) * .pi / 4 + .pi / 2
        let point = NSPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
        if index == 0 { path.move(to: point) } else { path.line(to: point) }
    }
    path.close()
    return path
}

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSGraphicsContext.current?.imageInterpolation = .high

// 底板：macOS 图标模板的 824pt 圆角方块，带投影。
let plate = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
NSGraphicsContext.saveGraphicsState()
let plateShadow = NSShadow()
plateShadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
plateShadow.shadowBlurRadius = 30
plateShadow.shadowOffset = NSSize(width: 0, height: -12)
plateShadow.set()
rgb(22, 34, 84).setFill()
plate.fill()
NSGraphicsContext.restoreGraphicsState()

NSGraphicsContext.saveGraphicsState()
plate.addClip()
NSGradient(colors: [rgb(44, 72, 170), rgb(24, 38, 104), rgb(12, 20, 58)], atLocations: [0, 0.55, 1], colorSpace: .sRGB)?
    .draw(in: plate.bounds, angle: -90)
// 左上角的柔光，让底板有一点体积感。
NSGradient(colors: [rgb(120, 170, 255, 0.32), rgb(120, 170, 255, 0)])?
    .draw(fromCenter: NSPoint(x: 330, y: 820), radius: 0, toCenter: NSPoint(x: 330, y: 820), radius: 560, options: [])
NSGraphicsContext.restoreGraphicsState()

let center = NSPoint(x: 512, y: 500)
let outer: CGFloat = 282
let inner: CGFloat = 158
let gap: CGFloat = 2.2

// (起止角度, 颜色)：最后一段是可回收的部分。
let segments: [(CGFloat, CGFloat, NSColor)] = [
    (0, 138, rgb(64, 140, 255)),
    (138, 226, rgb(48, 204, 196)),
    (226, 284, rgb(92, 214, 120)),
    (284, 318, rgb(170, 132, 255))
]

// 圆环底下的一层阴影。
NSGraphicsContext.saveGraphicsState()
let ringShadow = NSShadow()
ringShadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
ringShadow.shadowBlurRadius = 22
ringShadow.shadowOffset = NSSize(width: 0, height: -10)
ringShadow.set()
for (start, end, color) in segments {
    color.setFill()
    ringSegment(center: center, inner: inner, outer: outer, from: start + gap, to: end - gap).fill()
}
NSGraphicsContext.restoreGraphicsState()

// 每段加一道从外到内的亮度渐变，避免太平。
for (start, end, color) in segments {
    let path = ringSegment(center: center, inner: inner, outer: outer, from: start + gap, to: end - gap)
    NSGraphicsContext.saveGraphicsState()
    path.addClip()
    NSGradient(colors: [color.blended(withFraction: 0.18, of: .white) ?? color, color.blended(withFraction: 0.12, of: .black) ?? color])?
        .draw(fromCenter: center, radius: outer, toCenter: center, radius: inner, options: [])
    NSGraphicsContext.restoreGraphicsState()
}

// 可回收的那一段：沿角平分线向外移出。
let pulledStart: CGFloat = 318
let pulledEnd: CGFloat = 360
let bisector = (90 - (pulledStart + pulledEnd) / 2) * .pi / 180
let offset: CGFloat = 34
let pulledCenter = NSPoint(x: center.x + cos(bisector) * offset, y: center.y + sin(bisector) * offset)
let pulled = ringSegment(center: pulledCenter, inner: inner, outer: outer + 10, from: pulledStart + gap, to: pulledEnd - gap)
NSGraphicsContext.saveGraphicsState()
let pulledShadow = NSShadow()
pulledShadow.shadowColor = rgb(255, 170, 60, 0.55)
pulledShadow.shadowBlurRadius = 34
pulledShadow.set()
rgb(255, 182, 72).setFill()
pulled.fill()
NSGraphicsContext.restoreGraphicsState()
NSGraphicsContext.saveGraphicsState()
pulled.addClip()
NSGradient(colors: [rgb(255, 214, 120), rgb(255, 150, 54)])?
    .draw(fromCenter: pulledCenter, radius: outer + 10, toCenter: pulledCenter, radius: inner, options: [])
NSGraphicsContext.restoreGraphicsState()

// 中心：磁盘主轴。
let hub = NSBezierPath(ovalIn: NSRect(x: center.x - 58, y: center.y - 58, width: 116, height: 116))
NSGraphicsContext.saveGraphicsState()
hub.addClip()
NSGradient(colors: [rgb(236, 242, 255), rgb(176, 192, 230)])?.draw(in: hub.bounds, angle: -90)
NSGraphicsContext.restoreGraphicsState()
rgb(22, 34, 84).setFill()
NSBezierPath(ovalIn: NSRect(x: center.x - 20, y: center.y - 20, width: 40, height: 40)).fill()

// 移出那段旁边的星点：清理。
rgb(255, 255, 255, 0.96).setFill()
sparkle(center: NSPoint(x: 262, y: 806), long: 62, short: 13).fill()
rgb(255, 255, 255, 0.75).setFill()
sparkle(center: NSPoint(x: 196, y: 712), long: 30, short: 7).fill()

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
