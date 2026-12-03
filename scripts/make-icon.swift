// Renders the OpenEQ app icon. Usage: xcrun swift scripts/make-icon.swift <output.png>
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.png"

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// Squircle body (macOS icon grid: 824pt body centred in 1024)
let inset: CGFloat = 100
let body = CGRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let radius: CGFloat = 185
let shape = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: NSColor.black.withAlphaComponent(0.35).cgColor)
ctx.addPath(shape)
ctx.setFillColor(NSColor.black.cgColor)
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(shape)
ctx.clip()
let colors = [NSColor(red: 0.07, green: 0.09, blue: 0.20, alpha: 1).cgColor,
              NSColor(red: 0.16, green: 0.10, blue: 0.36, alpha: 1).cgColor,
              NSColor(red: 0.33, green: 0.14, blue: 0.52, alpha: 1).cgColor] as CFArray
let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.55, 1])!
ctx.drawLinearGradient(grad, start: CGPoint(x: body.minX, y: body.minY), end: CGPoint(x: body.maxX, y: body.maxY), options: [])

// Spectrum bars
let bars = 18
let barW = body.width / CGFloat(bars)
for i in 0..<bars {
    let t = CGFloat(i) / CGFloat(bars - 1)
    let h = body.height * (0.18 + 0.34 * pow(sin(t * .pi * 0.92 + 0.25), 2) * (1 - 0.45 * t))
    let r = CGRect(x: body.minX + CGFloat(i) * barW + barW * 0.18, y: body.minY, width: barW * 0.64, height: h)
    ctx.setFillColor(NSColor(red: 0.45, green: 0.55, blue: 1.0, alpha: 0.16 + 0.10 * (1 - t)).cgColor)
    ctx.fill(r)
}

// Grid line at 0 dB
ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.14).cgColor)
ctx.setLineWidth(4)
ctx.move(to: CGPoint(x: body.minX, y: body.midY))
ctx.addLine(to: CGPoint(x: body.maxX, y: body.midY))
ctx.strokePath()

// EQ curve
func curveY(_ x: CGFloat) -> CGFloat {
    let u = (x - body.minX) / body.width
    let bass = 0.20 / (1 + pow(u / 0.16, 4))
    let dip = -0.10 * exp(-pow((u - 0.47) / 0.10, 2))
    let air = 0.16 / (1 + pow(0.80 / max(u, 0.01), 6))
    return body.midY + body.height * (bass + dip + air)
}
let curve = CGMutablePath()
var x = body.minX
curve.move(to: CGPoint(x: x, y: curveY(x)))
while x <= body.maxX { x += 4; curve.addLine(to: CGPoint(x: x, y: curveY(x))) }

let fill = curve.mutableCopy()!
fill.addLine(to: CGPoint(x: body.maxX, y: body.midY))
fill.addLine(to: CGPoint(x: body.minX, y: body.midY))
fill.closeSubpath()
ctx.addPath(fill)
ctx.setFillColor(NSColor(red: 0.55, green: 0.80, blue: 1.0, alpha: 0.22).cgColor)
ctx.fillPath()

ctx.setShadow(offset: .zero, blur: 28, color: NSColor(red: 0.5, green: 0.85, blue: 1, alpha: 0.9).cgColor)
ctx.addPath(curve)
ctx.setStrokeColor(NSColor(red: 0.80, green: 0.95, blue: 1.0, alpha: 1).cgColor)
ctx.setLineWidth(26)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.strokePath()

// Band handles
for u: CGFloat in [0.12, 0.47, 0.86] {
    let px = body.minX + body.width * u
    let p = CGPoint(x: px, y: curveY(px))
    ctx.setShadow(offset: .zero, blur: 0, color: nil)
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fillEllipse(in: CGRect(x: p.x - 34, y: p.y - 34, width: 68, height: 68))
    ctx.setFillColor(NSColor(red: 0.36, green: 0.30, blue: 0.85, alpha: 1).cgColor)
    ctx.fillEllipse(in: CGRect(x: p.x - 18, y: p.y - 18, width: 36, height: 36))
}
ctx.restoreGState()

// Subtle rim
ctx.addPath(shape)
ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.12).cgColor)
ctx.setLineWidth(3)
ctx.strokePath()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
