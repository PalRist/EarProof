import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum Layer { case back, middle, front }

func render(_ layer: Layer, w: Int, h: Int, to url: URL) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    // top-left origin, art authored on 1280x768
    ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1)
    let s = CGFloat(h) / 768
    let tx = (CGFloat(w) - 1280 * s) / 2
    func col(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: cs, components: [CGFloat((hex >> 16) & 255) / 255, CGFloat((hex >> 8) & 255) / 255, CGFloat(hex & 255) / 255, a])!
    }
    switch layer {
    case .back:
        let g = CGGradient(colorsSpace: cs, colors: [col(0x4c1d95), col(0x1e1b4b)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: CGFloat(w) * 0.3, y: CGFloat(h)), options: [.drawsAfterEndLocation, .drawsBeforeStartLocation])
    case .middle:
        ctx.translateBy(x: tx, y: 0); ctx.scaleBy(x: s, y: s)
        ctx.setLineCap(.round); ctx.setLineJoin(.round)
        // soft shadow gives parallax depth
        ctx.setShadow(offset: CGSize(width: 0, height: 14), blur: 30, color: col(0x000000, 0.35))
        ctx.setStrokeColor(col(0xddd6fe)); ctx.setLineWidth(34)
        let ear = CGMutablePath()
        // open outer rim: lobe -> left side -> top -> right side -> down into the canal
        ear.move(to: CGPoint(x: 700, y: 690))
        ear.addCurve(to: CGPoint(x: 590, y: 660), control1: CGPoint(x: 650, y: 710), control2: CGPoint(x: 610, y: 700))
        ear.addCurve(to: CGPoint(x: 440, y: 420), control1: CGPoint(x: 500, y: 600), control2: CGPoint(x: 440, y: 520))
        ear.addCurve(to: CGPoint(x: 680, y: 100), control1: CGPoint(x: 430, y: 230), control2: CGPoint(x: 540, y: 100))
        ear.addCurve(to: CGPoint(x: 880, y: 360), control1: CGPoint(x: 810, y: 100), control2: CGPoint(x: 890, y: 230))
        ear.addCurve(to: CGPoint(x: 760, y: 560), control1: CGPoint(x: 870, y: 450), control2: CGPoint(x: 780, y: 480))
        ctx.addPath(ear); ctx.strokePath()
        // inner curl hugging the spectrum
        ctx.setLineWidth(26); ctx.setStrokeColor(col(0xc4b5fd))
        let inner = CGMutablePath()
        inner.move(to: CGPoint(x: 600, y: 540))
        inner.addCurve(to: CGPoint(x: 560, y: 380), control1: CGPoint(x: 560, y: 500), control2: CGPoint(x: 540, y: 440))
        inner.addCurve(to: CGPoint(x: 680, y: 220), control1: CGPoint(x: 570, y: 290), control2: CGPoint(x: 610, y: 220))
        inner.addCurve(to: CGPoint(x: 780, y: 330), control1: CGPoint(x: 740, y: 220), control2: CGPoint(x: 780, y: 270))
        ctx.addPath(inner); ctx.strokePath()
    case .front:
        ctx.translateBy(x: tx, y: 0); ctx.scaleBy(x: s, y: s)
        ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 24, color: col(0x000000, 0.4))
        let heights: [CGFloat] = [60, 130, 220, 170, 270, 190, 120, 150, 60]
        let g = CGGradient(colorsSpace: cs, colors: [col(0xf0abfc), col(0x818cf8)] as CFArray, locations: [0, 1])!
        for (i, hh) in heights.enumerated() {
            let x = CGFloat(612 + i * 20) , y = 400 - hh / 2
            let r = CGRect(x: x, y: y, width: 13, height: hh)
            ctx.saveGState()
            ctx.addPath(CGPath(roundedRect: r, cornerWidth: 6.5, cornerHeight: 6.5, transform: nil)); ctx.clip()
            ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: r.minY), end: CGPoint(x: 0, y: r.maxY), options: [])
            ctx.restoreGState()
        }
    }
    let img = ctx.makeImage()!
    let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
}

let root = URL(fileURLWithPath: CommandLine.arguments[1])
let brand = root.appendingPathComponent("App Icon & Top Shelf Image.brandassets")
let fm = FileManager.default
try? fm.removeItem(at: brand)

func write(_ s: String, _ u: URL) { try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try! s.write(to: u, atomically: true, encoding: .utf8) }
let info = "\"info\" : { \"author\" : \"xcode\", \"version\" : 1 }"

write("{ \"info\" : { \"author\" : \"xcode\", \"version\" : 1 } }", root.appendingPathComponent("Contents.json"))

func stack(_ name: String, _ w: Int, _ h: Int) {
    let st = brand.appendingPathComponent("\(name).imagestack")
    write("{ \"layers\" : [ { \"filename\" : \"Front.imagestacklayer\" }, { \"filename\" : \"Middle.imagestacklayer\" }, { \"filename\" : \"Back.imagestacklayer\" } ], \(info) }", st.appendingPathComponent("Contents.json"))
    for (n, l) in [("Front", Layer.front), ("Middle", .middle), ("Back", .back)] {
        let ly = st.appendingPathComponent("\(n).imagestacklayer")
        write("{ \(info) }", ly.appendingPathComponent("Contents.json"))
        let set = ly.appendingPathComponent("Content.imageset")
        write("{ \"images\" : [ { \"idiom\" : \"tv\", \"filename\" : \"\(n).png\", \"scale\" : \"1x\" }, { \"idiom\" : \"tv\", \"filename\" : \"\(n)@2x.png\", \"scale\" : \"2x\" } ], \(info) }", set.appendingPathComponent("Contents.json"))
        render(l, w: w, h: h, to: set.appendingPathComponent("\(n).png"))
        render(l, w: w * 2, h: h * 2, to: set.appendingPathComponent("\(n)@2x.png"))
    }
}
stack("App Icon - Large", 1280, 768)
stack("App Icon - Small", 400, 240)

func shelf(_ name: String, _ w: Int, _ h: Int) {
    let set = brand.appendingPathComponent("\(name).imageset")
    write("{ \"images\" : [ { \"idiom\" : \"tv\", \"filename\" : \"shelf.png\", \"scale\" : \"1x\" }, { \"idiom\" : \"tv\", \"filename\" : \"shelf@2x.png\", \"scale\" : \"2x\" } ], \(info) }", set.appendingPathComponent("Contents.json"))
    for (suffix, f) in [("", 1), ("@2x", 2)] {
        // flatten the three layers into one opaque image
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: w * f, height: h * f, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for l in [Layer.back, .middle, .front] {
            let tmp = fm.temporaryDirectory.appendingPathComponent("l.png")
            render(l, w: w * f, h: h * f, to: tmp)
            let src = CGImageSourceCreateWithURL(tmp as CFURL, nil)!
            ctx.draw(CGImageSourceCreateImageAtIndex(src, 0, nil)!, in: CGRect(x: 0, y: 0, width: w * f, height: h * f))
        }
        let d = CGImageDestinationCreateWithURL(set.appendingPathComponent("shelf\(suffix).png") as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(d, ctx.makeImage()!, nil); CGImageDestinationFinalize(d)
    }
}
shelf("Top Shelf Image", 1920, 720)
shelf("Top Shelf Image Wide", 2320, 720)

write("""
{ "assets" : [
 { "filename" : "App Icon - Large.imagestack", "idiom" : "tv", "role" : "primary-app-icon", "size" : "1280x768" },
 { "filename" : "App Icon - Small.imagestack", "idiom" : "tv", "role" : "primary-app-icon", "size" : "400x240" },
 { "filename" : "Top Shelf Image.imageset", "idiom" : "tv", "role" : "top-shelf-image", "size" : "1920x720" },
 { "filename" : "Top Shelf Image Wide.imageset", "idiom" : "tv", "role" : "top-shelf-image-wide", "size" : "2320x720" } ],
 \(info) }
""", brand.appendingPathComponent("Contents.json"))
print("done")
