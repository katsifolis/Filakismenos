// SPDX-License-Identifier: GPL-2.0-or-later
// Draws the app icon, a barred window with light behind it: swift app/icon.swift <out.iconset>
import AppKit

let out = URL(filePath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for (points, scale) in [16, 32, 128, 256, 512].flatMap({ [($0, 1), ($0, 2)] }) {
    let px = points * scale
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current!.cgContext.scaleBy(x: Double(px) / 1024, y: Double(px) / 1024)
    let wall = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(starting: NSColor(red: 0.16, green: 0.25, blue: 0.29, alpha: 1), ending: NSColor(red: 0.07, green: 0.11, blue: 0.14, alpha: 1))!.draw(in: wall, angle: -90)
    // the window: an arch, lit from outside
    let arch = NSBezierPath()
    arch.move(to: NSPoint(x: 312, y: 252))
    arch.line(to: NSPoint(x: 312, y: 572))
    arch.appendArc(withCenter: NSPoint(x: 512, y: 572), radius: 200, startAngle: 180, endAngle: 0, clockwise: true)
    arch.line(to: NSPoint(x: 712, y: 252))
    arch.close()
    NSGradient(starting: NSColor(red: 1, green: 0.93, blue: 0.74, alpha: 1), ending: NSColor(red: 0.87, green: 0.58, blue: 0.3, alpha: 1))!.draw(in: arch, angle: -90)
    arch.addClip()
    NSColor(red: 0.07, green: 0.11, blue: 0.14, alpha: 1).setFill()
    for x in [392, 494, 596] { NSRect(x: x, y: 240, width: 36, height: 560).fill() }
    NSRect(x: 300, y: 480, width: 424, height: 36).fill()
    try rep.representation(using: .png, properties: [:])!.write(to: out.appending(path: "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
}
