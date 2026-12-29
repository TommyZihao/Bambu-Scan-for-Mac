// Standalone AppKit renderer for the S1 helper. All geometry uses a 1024-point, top-left canvas.
import AppKit
import CoreGraphics

typealias Point = CGPoint
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func ink(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255,
            alpha: alpha).cgColor
}
func pt(_ x: CGFloat, _ y: CGFloat) -> Point { Point(x: x, y: y) }
func path(_ vertices: [Point], round: CGFloat = 0) -> CGPath {
    let p = CGMutablePath()
    let last = vertices.last!, first = vertices.first!
    p.move(to: pt((first.x + last.x) / 2, (first.y + last.y) / 2))
    for i in vertices.indices {
        p.addArc(tangent1End: vertices[i], tangent2End: vertices[(i+1) % vertices.count], radius: round)
    }
    p.closeSubpath()
    return p
}

func draw(into c: CGContext, pixels: Int) {
    let small = CGFloat(min(1, max(0, (80 - Double(pixels))/64)))
    let scale = CGFloat(c.width) / 1024
    c.translateBy(x: 0, y: CGFloat(c.height))
    c.scaleBy(x: scale, y: -scale)
    c.setLineJoin(.round)
    c.setLineCap(.round)

    func gradient(_ colors: [CGColor], _ start: Point, _ end: Point, in shape: CGPath) {
        c.saveGState()
        c.addPath(shape)
        c.clip()
        let grad = CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: nil)!
        c.drawLinearGradient(grad, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        c.restoreGState()
    }
    func light(_ hex: Int, _ opacity: CGFloat, _ center: Point, _ width: CGFloat, _ height: CGFloat) {
        let colors = [ink(hex, opacity), ink(hex, opacity * 0.38), ink(hex, 0)]
        c.saveGState()
        c.translateBy(x: center.x, y: center.y)
        c.scaleBy(x: width, y: height)
        let grad = CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: nil)!
        c.drawRadialGradient(grad, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1, options: [])
        c.restoreGState()
    }
    func stroke(_ line: CGPath, _ hex: Int, _ opacity: CGFloat, _ weight: CGFloat) {
        c.addPath(line)
        c.setLineWidth(weight)
        c.setStrokeColor(ink(hex, opacity))
        c.strokePath()
    }
    func line(_ from: Point, _ to: Point) -> CGPath {
        let p = CGMutablePath()
        p.move(to: from)
        p.addLine(to: to)
        return p
    }

    // A superellipse-like silhouette gives the tile continuous curvature at the corners.
    let tile = CGMutablePath()
    let left: CGFloat = 92 - 30 * small
    let right = 1024 - left
    let r: CGFloat = 240
    let b: CGFloat = 76
    tile.move(to: pt(left + r, left))
    tile.addLine(to: pt(right - r, left))
    tile.addCurve(to: pt(right, left + r), control1: pt(right - b, left), control2: pt(right, left + b))
    tile.addLine(to: pt(right, right - r))
    tile.addCurve(to: pt(right - r, right), control1: pt(right, right - b), control2: pt(right - b, right))
    tile.addLine(to: pt(left + r, right))
    tile.addCurve(to: pt(left, right - r), control1: pt(left + b, right), control2: pt(left, right - b))
    tile.addLine(to: pt(left, left + r))
    tile.addCurve(to: pt(left + r, left), control1: pt(left, left + b), control2: pt(left + b, left))
    tile.closeSubpath()
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 22 * scale, color: ink(0x020a19, 0.34))
    c.addPath(tile)
    c.setFillColor(ink(0x081729))
    c.fillPath()
    c.restoreGState()
    gradient([ink(0x163556), ink(0x0d203c), ink(0x050d1d)], pt(315,86), pt(730,930), in: tile)
    c.saveGState()
    c.addPath(tile)
    c.clip()
    light(0x248cb2, 0.36, pt(295,77), 610,486)
    light(0x234ee3, 0.34, pt(551,598), 380,425)
    light(0x22eed6, 0.2, pt(702,425), 340,340)
    stroke(tile, 0xb3ddff, 0.20, 9)
    stroke(tile, 0xe1ffff, 0.33, 3)
    c.restoreGState()

    // Three polished faces share one rounded outline; the seam positions never depend on pixels.
    let top = pt(512,243)
    let a = pt(280,374), btmA = pt(280,640)
    let b1 = pt(744,374), btmB = pt(744,640)
    let bottom = pt(512,775), middle = pt(512,508)
    let block = path([top,b1,btmB,bottom,btmA,a], round: 24)
    let lid = path([top,b1,middle,a], round: 0)
    let rightFace = path([b1,middle,bottom,btmB], round: 0)
    light(0x06122d, 0.84, pt(511,762), 318,76)
    c.saveGState()
    c.addPath(block)
    c.clip()
    gradient([ink(0x23b5ff),ink(0x1168e8),ink(0x193ebc)], pt(278,399), pt(504,744), in:block)
    gradient([ink(0x48f2d3),ink(0x03b4bd),ink(0x0763aa)], pt(730,378), pt(520,766), in:rightFace)
    gradient([ink(0x9cfff3),ink(0x55e4ef),ink(0x3aafff)], pt(586,263),pt(450,495),in:lid)
    light(0xffffff,0.26,pt(424,293),195,137)
    light(0x05316a,0.34,pt(513,760),230,200)
    stroke(line(a,middle),0xd4fbff,0.9,5)
    stroke(line(middle,b1),0xbffff9,0.91,5)
    stroke(line(middle,bottom),0xa2ffff,0.54,5)
    stroke(block,0xd4ffff,0.53,8)
    // Soft edge light at the active scan plane.
    light(0xa6fff3,0.65,pt(510,550),464,65)
    c.restoreGState()

    // Four corner reticles.
    let brackets = CGMutablePath()
    let inset = CGFloat(220) - 27 * small
    let length: CGFloat = 93 + 15 * small
    for dx: CGFloat in [-1,1] {
        for dy: CGFloat in [-1,1] {
            let x = 512 + (512 - inset) * dx
            let y = 512 + (512 - inset) * dy
            brackets.move(to:pt(x - dx * length,y))
            brackets.addArc(tangent1End: pt(x,y), tangent2End: pt(x,y - dy * length),radius:37)
            brackets.addLine(to: pt(x,y - dy * length))
        }
    }
    stroke(brackets,0x8eeadc,0.13,34 + small * 26)
    stroke(brackets,0xacedf1,1,23 + small * 26)

    // Mint line with a bright center and a dark lower edge so it survives a 16px export.
    c.saveGState()
    c.addPath(tile)
    c.clip()
    let beam = line(pt(192,553),pt(832,553))
    light(0x16ffca,0.5,pt(512,553),410,58)
    light(0x12faca,0.6,pt(286,553),145,56)
    light(0x12faca,0.6,pt(738,553),145,56)
    stroke(line(pt(202,564 + small*12),pt(822,564 + small*12)),0x002f4a,0.39,20 + small*33)
    stroke(beam,0x04f9b8,0.25,38 + small*30)
    stroke(beam,0x5cffc4,1,21 + small*33)
    stroke(beam,0xccfff0,0.98,10 + small*19)
    c.restoreGState()
}

func image(_ size: Int) -> Data {
    let sample = size < 256 ? 4 : 1
    let side = size * sample
    func context(_ dimension: Int) -> CGContext {
        CGContext(data:nil, width:dimension,height:dimension,bitsPerComponent:8,
                  bytesPerRow:0,space:rgb,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    }
    let c = context(side)
    draw(into:c,pixels:size)
    let final: CGImage
    if sample > 1 {
        let smaller = context(size)
        smaller.interpolationQuality = .high
        smaller.draw(c.makeImage()!, in: CGRect(x:0,y:0,width:size,height:size))
        final = smaller.makeImage()!
    } else {
        final = c.makeImage()!
    }
    return NSBitmapImageRep(cgImage: final).representation(using:.png,properties:[:])!
}

let dest = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
try FileManager.default.createDirectory(at:dest,withIntermediateDirectories:true)
for n in [16,32,128,256,512] {
    for k in 1...2 {
        let name = "icon_\(n)x\(n)" + (k == 1 ? "" : "@2x") + ".png"
        try image(n*k).write(to:dest.appendingPathComponent(name),options:.atomic)
    }
}
