#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

let outIcns = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "assets/AppIcon.icns"
let iconsetPath = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("SpaceSnap_\(ProcessInfo.processInfo.processIdentifier).iconset")

try? FileManager.default.removeItem(at: iconsetPath)
try FileManager.default.createDirectory(at: iconsetPath, withIntermediateDirectories: true)

func renderIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!

    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    // macOS squircle inset (824 / 1024 standard Apple icon grid)
    let pad = s * 0.095
    let rect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let radius = rect.width * 0.225

    // Soft outer shadow
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -s * 0.02), blur: s * 0.045, color: NSColor(calibratedWhite: 0, alpha: 0.38).cgColor)
    let bgPath = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    NSColor(calibratedRed: 0.05, green: 0.08, blue: 0.16, alpha: 1.0).setFill()
    bgPath.fill()
    cg.restoreGState()

    // Clip squircle for rich midnight-blue gradient
    cg.saveGState()
    bgPath.addClip()
    let cs = CGColorSpaceCreateDeviceRGB()
    let colors = [
        CGColor(red: 0.07, green: 0.13, blue: 0.28, alpha: 1.0),
        CGColor(red: 0.04, green: 0.07, blue: 0.15, alpha: 1.0),
    ] as CFArray
    let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 1.0])!
    cg.drawLinearGradient(grad, start: CGPoint(x: rect.minX, y: rect.maxY), end: CGPoint(x: rect.maxX, y: rect.minY), options: [])

    // Inner subtle border
    NSColor(calibratedWhite: 1.0, alpha: 0.16).setStroke()
    bgPath.lineWidth = s * 0.008
    bgPath.stroke()

    // Left 55% Electric Blue Workspace Pane
    let innerPad = rect.width * 0.145
    let gap = rect.width * 0.042
    let contentW = rect.width - innerPad * 2
    let contentH = rect.height - innerPad * 2
    let leftW = contentW * 0.54 - gap * 0.5
    let rightW = contentW * 0.46 - gap * 0.5
    let paneY = rect.minY + innerPad
    let leftX = rect.minX + innerPad
    let rightX = leftX + leftW + gap

    let leftPane = NSBezierPath(roundedRect: CGRect(x: leftX, y: paneY, width: leftW, height: contentH), xRadius: s * 0.048, yRadius: s * 0.048)
    let leftGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 0.96),
            CGColor(red: 0.15, green: 0.38, blue: 0.92, alpha: 0.96),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    cg.saveGState()
    leftPane.addClip()
    cg.drawLinearGradient(leftGrad, start: CGPoint(x: leftX, y: paneY + contentH), end: CGPoint(x: leftX, y: paneY), options: [])
    cg.restoreGState()

    // Right Top + Bottom Split Panes (Emerald + Cyan)
    let topH = contentH * 0.52 - gap * 0.5
    let botH = contentH * 0.48 - gap * 0.5
    let rightTop = NSBezierPath(roundedRect: CGRect(x: rightX, y: paneY + botH + gap, width: rightW, height: topH), xRadius: s * 0.044, yRadius: s * 0.044)
    NSColor(calibratedRed: 0.12, green: 0.80, blue: 0.56, alpha: 0.95).setFill()
    rightTop.fill()

    let rightBot = NSBezierPath(roundedRect: CGRect(x: rightX, y: paneY, width: rightW, height: botH), xRadius: s * 0.044, yRadius: s * 0.044)
    NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.92).setFill()
    rightBot.fill()

    // Crisp white Snapshot Viewfinder Reticle Corners around the workspace layout!
    let rOut = s * 0.032
    let fx0 = leftX - rOut
    let fy0 = paneY - rOut
    let fx1 = rightX + rightW + rOut
    let fy1 = paneY + contentH + rOut
    let arm = s * 0.065
    let lw = max(1.5, s * 0.018)

    cg.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
    cg.setLineWidth(lw)
    cg.setLineCap(.round)
    cg.setLineJoin(.round)

    let corners: [(CGPoint, CGPoint, CGPoint)] = [
        (CGPoint(x: fx0, y: fy1 - arm), CGPoint(x: fx0, y: fy1), CGPoint(x: fx0 + arm, y: fy1)),
        (CGPoint(x: fx1 - arm, y: fy1), CGPoint(x: fx1, y: fy1), CGPoint(x: fx1, y: fy1 - arm)),
        (CGPoint(x: fx0, y: fy0 + arm), CGPoint(x: fx0, y: fy0), CGPoint(x: fx0 + arm, y: fy0)),
        (CGPoint(x: fx1 - arm, y: fy0), CGPoint(x: fx1, y: fy0), CGPoint(x: fx1, y: fy0 + arm)),
    ]
    for (a, b, c) in corners {
        cg.move(to: a)
        cg.addLine(to: b)
        cg.addLine(to: c)
        cg.strokePath()
    }

    cg.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let specs: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png"),
]

for (px, name) in specs {
    let data = renderIcon(size: px)
    try data.write(to: iconsetPath.appendingPathComponent(name))
}

let outURL = URL(fileURLWithPath: outIcns)
try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetPath.path, "-o", outURL.path]
try proc.run()
proc.waitUntilExit()
try? FileManager.default.removeItem(at: iconsetPath)

if proc.terminationStatus != 0 {
    fputs("iconutil failed\n", stderr)
    exit(1)
}
print("Generated \(outURL.path)")
