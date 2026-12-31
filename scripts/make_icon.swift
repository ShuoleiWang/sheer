// Draws the app icon: a dark tile whose play mark is a window onto a picture.
//
//   swift scripts/make_icon.swift <picture.png> <icon-1024.png>
//
// The picture in the repository's icon comes from scripts/make_demo.swift.
import AppKit

guard CommandLine.arguments.count == 3,
      let source = NSImage(contentsOfFile: CommandLine.arguments[1])?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    print("usage: make_icon.swift <picture.png> <icon-1024.png>")
    exit(1)
}
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.interpolationQuality = .high

func gradient(_ stops: [(CGFloat, CGFloat, CGFloat, CGFloat)], _ at: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map { CGColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: $0.3) } as CFArray, locations: at)!
}

// The standard macOS shape: an 824-point rounded square centred in a 1024 canvas.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let tile = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: CGColor(gray: 0, alpha: 0.38))
ctx.addPath(tile)
ctx.setFillColor(CGColor(gray: 0, alpha: 1))
ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(tile)
ctx.clip()
ctx.drawLinearGradient(gradient([(0.135, 0.140, 0.165, 1), (0.030, 0.032, 0.042, 1)], [0, 1]),
                       start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

// The play mark, with rounded corners, nudged right so it looks centred.
let centre = CGPoint(x: 512 + 34, y: 512), radius: CGFloat = 338
let p = (0..<3).map { i -> CGPoint in
    let a = CGFloat(i) * 2 * .pi / 3
    return CGPoint(x: centre.x + radius * cos(a), y: centre.y + radius * sin(a))
}
let mark = CGMutablePath()
mark.move(to: CGPoint(x: (p[0].x + p[1].x) / 2, y: (p[0].y + p[1].y) / 2))
for (a, b) in [(1, 2), (2, 0), (0, 1)] { mark.addArc(tangent1End: p[a], tangent2End: p[b], radius: 62) }
mark.closeSubpath()
let box = mark.boundingBoxOfPath

// Light from the picture spills onto the tile around it.
ctx.drawRadialGradient(gradient([(0.93, 0.55, 0.50, 0.36), (0.45, 0.40, 0.75, 0.13), (0, 0, 0, 0)], [0, 0.55, 1]),
                       startCenter: CGPoint(x: box.midX, y: box.midY), startRadius: 0,
                       endCenter: CGPoint(x: box.midX, y: box.midY), endRadius: 470, options: [])
ctx.saveGState()
ctx.addPath(mark)
ctx.clip()
let side = max(box.width, box.height) * 1.02
ctx.draw(source, in: CGRect(x: box.midX - side / 2, y: box.midY - side / 2, width: side, height: side))
ctx.restoreGState()
ctx.addPath(mark)
ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.30))
ctx.setLineWidth(3)
ctx.strokePath()
ctx.restoreGState()

// A hairline so the dark tile keeps its shape on dark wallpapers.
ctx.addPath(CGPath(roundedRect: body.insetBy(dx: 1.5, dy: 1.5), cornerWidth: 184.5, cornerHeight: 184.5, transform: nil))
ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.15))
ctx.setLineWidth(3)
ctx.strokePath()

let png = NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
try! png.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
