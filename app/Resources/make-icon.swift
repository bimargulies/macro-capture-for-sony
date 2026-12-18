// Draws the app icon: the eye of a peacock feather, on a dark squircle with the feather's barbs fanning out behind it.
// Run: swift Resources/make-icon.swift <out.png>   (1024x1024; make-icon.sh turns it into AppIcon.icns)
import AppKit
import CoreGraphics

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat((hex >> 16) & 0xff) / 255, CGFloat((hex >> 8) & 0xff) / 255,
                                            CGFloat(hex & 0xff) / 255, a])!
}

func ellipse(_ c: CGPoint, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h) }
func fillRadial(_ rect: CGRect, _ colors: [CGColor], _ locations: [CGFloat]) {
    ctx.saveGState()
    ctx.addEllipse(in: rect); ctx.clip()
    let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)!
    let c = CGPoint(x: rect.midX, y: rect.midY)
    ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: max(rect.width, rect.height) / 2,
                           options: [])
    ctx.restoreGState()
}

// Apple's icon grid: an 824-pt rounded square centred in 1024, corner radius about 185.
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)

// Soft drop shadow under the tile.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0x000000, 0.45))
ctx.addPath(tilePath); ctx.setFillColor(rgb(0x06141a)); ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(tilePath); ctx.clip()

// Background: deep teal at the top to near-black navy at the bottom.
let bg = CGGradient(colorsSpace: space, colors: [rgb(0x0f3b3f), rgb(0x081a2a), rgb(0x050b16)] as CFArray,
                    locations: [0, 0.55, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

// The eye sits a little above centre; the shaft (rachis) runs up to it from the bottom.
let eye = CGPoint(x: 512, y: 548)
let rx: CGFloat = 200, ry: CGFloat = 236    // the eye's outer radii

// The shaft.
ctx.setLineCap(.round)
ctx.beginPath(); ctx.move(to: CGPoint(x: 512, y: 60)); ctx.addLine(to: CGPoint(x: 512, y: eye.y - ry + 20))
ctx.setStrokeColor(rgb(0xd8c47a, 0.85)); ctx.setLineWidth(9); ctx.strokePath()

// Barbs: fine filaments radiating from the eye in every direction, curving slightly, iridescent green, gold and
// bronze, fading towards the tile's edge.
var seed: UInt64 = 0x5eed
func random() -> CGFloat { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return CGFloat(seed >> 33) / CGFloat(1 << 31) }
let barbColors: [UInt32] = [0x45a84c, 0x2f8f5a, 0xc8b440, 0x3fb38a, 0xa86c30]
for i in 0..<260 {
    let a = CGFloat(i) / 260 * 2 * .pi + random() * 0.02
    let dir = CGPoint(x: cos(a), y: sin(a))
    let from = CGPoint(x: eye.x + dir.x * rx * 0.9, y: eye.y + dir.y * ry * 0.9)
    let len = 330 + random() * 160
    let bend: CGFloat = (dir.x >= 0 ? 1 : -1) * 0.25    // curl upwards and outwards, like barbs towards the tip
    let to = CGPoint(x: from.x + dir.x * len, y: from.y + dir.y * len + abs(dir.x) * len * bend * (dir.x >= 0 ? 1 : -1))
    let ctl = CGPoint(x: from.x + dir.x * len * 0.5, y: from.y + dir.y * len * 0.5)
    let g = CGGradient(colorsSpace: space, colors: [rgb(barbColors[i % barbColors.count], 0.9),
                                                    rgb(barbColors[i % barbColors.count], 0)] as CFArray,
                       locations: [0, 1])!
    ctx.saveGState()
    ctx.beginPath(); ctx.move(to: from); ctx.addQuadCurve(to: to, control: ctl)
    ctx.setLineWidth(i % 4 == 0 ? 4.5 : 3)
    ctx.replacePathWithStrokedPath(); ctx.clip()
    ctx.drawLinearGradient(g, start: from, end: to, options: [])
    ctx.restoreGState()
}

// The eye: one elliptical radial gradient, so the rings blend as on a real feather. From the centre out:
// turquoise, gold-green, bronze, green-gold, then fading into the barbs.
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 30, color: rgb(0x9fd24a, 0.5))
ctx.addEllipse(in: CGRect(x: eye.x - rx, y: eye.y - ry, width: 2 * rx, height: 2 * ry))
ctx.setFillColor(rgb(0x6f8a26, 0.6)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.translateBy(x: eye.x, y: eye.y); ctx.scaleBy(x: 1, y: ry / rx)
let rings = CGGradient(colorsSpace: space, colors: [
    rgb(0x52dccf), rgb(0x18a3a5), rgb(0x0f878d),
    rgb(0xd9c650), rgb(0xc1aa38),
    rgb(0xb8702e), rgb(0x7c4318),
    rgb(0xa3bd3e), rgb(0x6f8a26), rgb(0x6f8a26, 0),
] as CFArray, locations: [0, 0.48, 0.6, 0.64, 0.71, 0.75, 0.84, 0.88, 0.96, 1])!
ctx.drawRadialGradient(rings, startCenter: CGPoint(x: -18, y: 22), startRadius: 0, endCenter: .zero, endRadius: rx,
                       options: [])
ctx.restoreGState()

// The heart: a rounded dark blue oval in the upper part of the turquoise.
let hc = CGPoint(x: eye.x, y: eye.y + 4)
let heart = CGPath(ellipseIn: CGRect(x: hc.x - 92, y: hc.y - 104, width: 184, height: 208), transform: nil)
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 14, color: rgb(0x0a2a5a, 0.9))
ctx.addPath(heart); ctx.setFillColor(rgb(0x0b1550)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(heart); ctx.clip()
let blue = CGGradient(colorsSpace: space, colors: [rgb(0x3d5ad6), rgb(0x18288a), rgb(0x0a1244)] as CFArray,
                      locations: [0, 0.5, 1])!
ctx.drawRadialGradient(blue, startCenter: CGPoint(x: hc.x - 30, y: hc.y + 36), startRadius: 0,
                       endCenter: hc, endRadius: 140, options: [.drawsAfterEndLocation])
ctx.restoreGState()

// A glint, as on a lens or an eye.
fillRadial(ellipse(CGPoint(x: hc.x - 38, y: hc.y + 40), 56, 38), [rgb(0xffffff, 0.8), rgb(0xffffff, 0)], [0, 1])

ctx.restoreGState()

// Thin light rim around the tile.
ctx.addPath(tilePath); ctx.setStrokeColor(rgb(0xffffff, 0.08)); ctx.setLineWidth(3); ctx.strokePath()

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
