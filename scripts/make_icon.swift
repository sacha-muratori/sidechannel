// Draws the Sidechannel app icon and writes it as a 1024 x 1024 PNG.
// Usage: swift scripts/make_icon.swift out.png   (`make icon` turns it into app/AppIcon.icns)
//
// The picture: three topic rows with a status dot each (raised, debating, answered),
// which is what the app shows. Drawn in code, so it uses no artwork from anyone else.
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

// The macOS icon shape: a rounded square of 824 points in a 1024 canvas, with a soft shadow.
let plate = NSRect(x: 100, y: 100, width: 824, height: 824)
let shape = NSBezierPath(roundedRect: plate, xRadius: 186, yRadius: 186)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
color(0x1B1F3B).setFill()
shape.fill()
ctx.restoreGState()
NSGradient(colors: [color(0x2B3170), color(0x12142B)])!.draw(in: shape, angle: -90)

// Three rows, each a status dot and a bar. The bars get shorter, like a list of topics.
let rows: [(dot: UInt32, width: CGFloat)] = [(0xFF5A52, 420), (0xF5B941, 330), (0x3DDC97, 240)]
let dotSize: CGFloat = 92, barHeight: CGFloat = 76, gap: CGFloat = 76
let left = plate.minX + 132
var y = plate.midY + (barHeight + gap) - barHeight / 2
for row in rows {
    color(row.dot).setFill()
    NSBezierPath(ovalIn: NSRect(x: left, y: y + (barHeight - dotSize) / 2, width: dotSize, height: dotSize)).fill()
    color(0xFFFFFF, 0.92).setFill()
    NSBezierPath(roundedRect: NSRect(x: left + dotSize + 48, y: y, width: row.width, height: barHeight),
                 xRadius: barHeight / 2, yRadius: barHeight / 2).fill()
    y -= barHeight + gap
}

NSGraphicsContext.current = nil
guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
do { try png.write(to: URL(fileURLWithPath: out)) } catch { print(error); exit(1) }
