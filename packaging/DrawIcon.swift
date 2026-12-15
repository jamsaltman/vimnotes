// Run `swift packaging/DrawIcon.swift` from the repository root on macOS.
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

private func color(_ hex: UInt32, opacity: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: opacity)
}

// Draw in top-down 1024-point coordinates. Rasterize separately at each icon size.
private func icon(_ pixels: Int) -> CGImage {
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: CGFloat(pixels) / 1024, y: -CGFloat(pixels) / 1024)
    let scale = CGFloat(pixels) / 1024

    func gradient(_ path: CGPath, _ top: UInt32, _ bottom: UInt32) {
        let bounds = path.boundingBoxOfPath
        let fill = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                              colors: [color(top), color(bottom)] as CFArray, locations: [0, 1])!
        context.saveGState()
        context.addPath(path)
        context.clip()
        context.drawLinearGradient(fill, start: CGPoint(x: bounds.midX, y: bounds.minY),
                                   end: CGPoint(x: bounds.midX, y: bounds.maxY), options: [])
        context.restoreGState()
    }

    func silhouette(_ path: CGPath, shadow: CGFloat, drop: CGFloat, opacity: CGFloat) {
        context.saveGState()
        // Quartz expresses shadows in device space, independently of the drawing transform.
        context.setShadow(offset: CGSize(width: 0, height: -drop * scale),
                          blur: shadow * scale, color: color(0x121E1B, opacity: opacity))
        context.addPath(path)
        context.setFillColor(color(0x232322))
        context.fillPath()
        context.restoreGState()
    }

    func roundRect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath {
        CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h),
               cornerWidth: r, cornerHeight: r, transform: nil)
    }

    // The tile silhouette has the gradual corner transition of a macOS icon.
    let tile = CGMutablePath()
    tile.move(to: CGPoint(x: 509, y: 97))
    tile.addCurve(to: CGPoint(x: 928, y: 509), control1: CGPoint(x: 892, y: 97), control2: CGPoint(x: 928, y: 97))
    tile.addCurve(to: CGPoint(x: 509, y: 919), control1: CGPoint(x: 928, y: 883), control2: CGPoint(x: 928, y: 919))
    tile.addCurve(to: CGPoint(x: 97, y: 509), control1: CGPoint(x: 136, y: 919), control2: CGPoint(x: 97, y: 919))
    tile.addCurve(to: CGPoint(x: 509, y: 97), control1: CGPoint(x: 97, y: 136), control2: CGPoint(x: 97, y: 97))
    tile.closeSubpath()
    silhouette(tile, shadow: 15, drop: 9, opacity: 0.30)
    gradient(tile, 0x2C2B28, 0x101111)
    context.addPath(tile)
    context.setLineWidth(2.4)
    context.setStrokeColor(color(0xDDC799, opacity: 0.38))
    context.strokePath()

    // A smaller amber jot peeks from behind the primary sheet.
    context.saveGState()
    context.translateBy(x: 652, y: 493)
    context.rotate(by: 0.15)
    let jot = roundRect(-95, -152, 200, 304, 14)
    silhouette(jot, shadow: 12, drop: 7, opacity: 0.27)
    gradient(jot, 0xF6CE91, 0xD98C4D)
    for (offset, width) in [(0, 63), (23, 44)] {
        context.addPath(roundRect(11, CGFloat(-100 + offset), CGFloat(width), 6, 3))
        context.setFillColor(color(0x744622, opacity: 0.76))
        context.fillPath()
    }
    context.restoreGState()

    context.saveGState()
    context.translateBy(x: 465, y: 498)
    context.rotate(by: -0.078)
    let paper = roundRect(-194, -220, 388, 440, 16)
    silhouette(paper, shadow: 19, drop: 15, opacity: 0.35)
    gradient(paper, 0xFFFCED, 0xE8E5D5)
    context.addPath(paper)
    context.setStrokeColor(color(0xFFFFF4, opacity: 0.8))
    context.setLineWidth(2)
    context.strokePath()

    // A cut serif V with an insertion caret set at its baseline.
    let v = CGMutablePath()
    let vertices: [(CGFloat, CGFloat)] = [(-123,-70), (-35,-70), (-35,-59), (-53,-55),
                                          (3,66), (47,-55), (29,-59), (29,-70), (94,-70),
                                          (94,-59), (75,-54), (11,103), (-15,103), (-92,-55), (-123,-59)]
    v.move(to: CGPoint(x: vertices[0].0, y: vertices[0].1))
    for (x,y) in vertices.dropFirst() { v.addLine(to: CGPoint(x: x, y: y)) }
    v.closeSubpath()
    context.addPath(v)
    context.setFillColor(color(0x222323))
    context.fillPath()
    context.addPath(roundRect(60, 77, 58, 25, 2))
    context.setFillColor(color(0xCB843B))
    context.fillPath()
    context.restoreGState()
    return context.makeImage()!
}

// ICNS stores a sequence of typed, big-endian length-prefixed PNG images.
func fieldLength(_ n: Int) -> Data {
    var value = UInt32(n).bigEndian
    return withUnsafeBytes(of: &value) { Data($0) }
}
var representations = Data()
for (tag, pixels) in [("icp4",16), ("ic11",32), ("icp5",32), ("ic12",64),
                      ("ic07",128), ("ic13",256), ("ic08",256), ("ic14",512),
                      ("ic09",512), ("ic10",1024)] {
    let png = NSMutableData()
    let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, icon(pixels), nil)
    precondition(CGImageDestinationFinalize(destination))
    representations.append(Data(tag.utf8))
    representations.append(fieldLength(png.length + 8))
    representations.append(png as Data)
}
var file = Data("icns".utf8)
file.append(fieldLength(8 + representations.count))
file.append(representations)
try file.write(to: URL(fileURLWithPath: "packaging/Vimnotes.icns"), options: .atomic)
