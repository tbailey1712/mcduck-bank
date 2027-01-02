#!/usr/bin/env swift
// Usage: make-brand-art.swift <art dir> <Assets.xcassets>
//   ios/scripts/make-brand-art.swift ios/art ios/App/Assets.xcassets
// Draws every picture of the brand from the three sources in ios/art, and gives the same pixels every time:
//   emblem.jpeg         the gold emblem on near-black: the colours, and the app icons
//   emblem-flat.jpeg    the same emblem, duck yellow, ring and wheel grey, on magenta: the shape, and which part is which
//   duck-and-safe.jpeg  the picture of the empty screens
// Written: every PNG of AppIcon and AppIcon-Stage (their Contents.json are left alone), and the image sets BrandLogo (the
// cut-out), BrandDuck, BrandRing and BrandWheel (its three layers, which BrandAnimation moves), LaunchWheel and EmptyVault.
// New artwork: replace the sources, measure the constants below again, run this. Compiled it is much quicker:
//   swiftc -O ios/scripts/make-brand-art.swift -o /tmp/make-brand-art && /tmp/make-brand-art ios/art ios/App/Assets.xcassets
import Foundation
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

// MARK: Measured on the sources, as fractions of their width, from the top left

/// The box round the whole emblem.
let emblemBox = CGRect(x: 0.19971, y: 0.19971, width: 0.67041, height: 0.60009)
/// The wheel: its centre, the hub's radius, half the width of a spoke, and how far from the centre a spoke's round end reaches.
let wheelCentre = CGPoint(x: 0.7461, y: 0.6516)
let hubRadius = 0.0722, spokeHalfWidth = 0.0156, spokeEnd = 0.1275
/// The ring: the middle of its circle, and a radius just inside its inner edge and just outside its outer one.
let ringCentre = CGPoint(x: 0.5, y: 0.5)
let insideRing = 0.2466, outsideRing = 0.3018
/// The box round the duck, the safe and the plate they stand on, and the two patches of background closed in by the picture:
/// the duck's eye, and the corner between the duck, the safe and the plate.
let vaultBox = CGRect(x: 0.1985, y: 0.2937, width: 0.6031, height: 0.4322)
let vaultHoles = [CGPoint(x: 0.4963, y: 0.3685), CGPoint(x: 0.5435, y: 0.6290)]

// MARK: Choices

/// The clear margin on each side of the cut-out.
let margin = 0.02
/// How much of an app icon's width the emblem takes.
let iconShare = 0.78
/// How much larger the wheel is when it stands alone. BrandAnimation.wheelStartScale is the same number.
let launchWheelScale = 2.0
/// LaunchWheel's canvas in points: the size BrandAnimation has on the loading screen (WorkingView.emblemSize).
let launchPoints = 128
/// The layers' canvas in points: twice that, because the animation shows the wheel at twice its size.
let layerPoints = 256

func fail(_ message: String) -> Never { FileHandle.standardError.write(Data((message + "\n").utf8)); exit(1) }

guard CommandLine.arguments.count == 3 else { fail("usage: make-brand-art.swift <art dir> <Assets.xcassets>") }
let artDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let assets = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)

// MARK: Pictures as bytes

/// RGBA bytes, rows from the top, colour multiplied by alpha.
final class Bitmap {
    let width: Int, height: Int
    let bytes: UnsafeMutablePointer<UInt8>
    let context: CGContext

    init(_ width: Int, _ height: Int, opaque: Bool = false) {
        self.width = width; self.height = height
        bytes = .allocate(capacity: width * height * 4)
        bytes.initialize(repeating: 0, count: width * height * 4)
        let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
        guard let context = CGContext(data: bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: alpha.rawValue) else { fail("no context") }
        context.interpolationQuality = .high
        self.context = context
    }
    deinit { bytes.deallocate() }

    var image: CGImage { context.makeImage()! }

    /// Draws so that `crop` (in the picture's own pixels, from the top left) fills this bitmap.
    func draw(_ picture: CGImage, crop: CGRect) {
        let sx = CGFloat(width) / crop.width, sy = CGFloat(height) / crop.height
        let w = CGFloat(picture.width) * sx, h = CGFloat(picture.height) * sy
        context.draw(picture, in: CGRect(x: -crop.minX * sx, y: CGFloat(height) + crop.minY * sy - h, width: w, height: h))
    }

    /// A smaller copy of `crop` (the whole bitmap when nil): every new pixel is the plain average of the area it covers.
    /// CoreGraphics' own filter overshoots at a hard edge, which draws a thin light line there.
    func resized(_ w: Int, _ h: Int, crop: CGRect? = nil) -> Bitmap {
        let crop = crop ?? CGRect(x: 0, y: 0, width: width, height: height)
        /// For each new column or row: which old ones it covers, and how much of each.
        func cover(_ n: Int, _ start: Double, _ length: Double, _ limit: Int) -> [[(Int, Double)]] {
            (0..<n).map { i in
                let a = start + length * Double(i) / Double(n), b = start + length * Double(i + 1) / Double(n)
                return (Int(a.rounded(.down))..<Int(b.rounded(.up))).filter { $0 >= 0 && $0 < limit }
                    .map { ($0, (min(b, Double($0 + 1)) - max(a, Double($0))) / (b - a)) }
            }
        }
        let columns = cover(w, crop.minX, crop.width, width), rows = cover(h, crop.minY, crop.height, height)
        let out = Bitmap(w, h)
        for y in 0..<h {
            for x in 0..<w {
                var r = 0.0, g = 0.0, b = 0.0, a = 0.0
                for (yy, wy) in rows[y] {
                    for (xx, wx) in columns[x] {
                        let p = bytes + (yy * width + xx) * 4, share = wx * wy
                        r += Double(p[0]) * share; g += Double(p[1]) * share; b += Double(p[2]) * share; a += Double(p[3]) * share
                    }
                }
                let q = out.bytes + (y * w + x) * 4
                q[0] = UInt8(r.rounded()); q[1] = UInt8(g.rounded()); q[2] = UInt8(b.rounded()); q[3] = UInt8(a.rounded())
            }
        }
        return out
    }

    func write(_ url: URL) {
        guard let out = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { fail("cannot write \(url.path)") }
        CGImageDestinationAddImage(out, image, nil)
        guard CGImageDestinationFinalize(out) else { fail("cannot write \(url.path)") }
    }
}

func read(_ name: String) -> CGImage {
    guard let source = CGImageSourceCreateWithURL(artDir.appendingPathComponent(name) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fail("cannot read \(name)") }
    return image
}

func cropped(_ picture: CGImage, _ crop: CGRect) -> Bitmap {
    let out = Bitmap(Int(crop.width), Int(crop.height), opaque: true)
    out.draw(picture, crop: crop)
    return out
}

/// A whole-pixel square around a box given in fractions, in which the box's width takes `share` of the side.
func square(around box: CGRect, share: Double, of width: Int) -> CGRect {
    let w = Double(width), side = (box.width * w / share).rounded()
    return CGRect(x: (box.midX * w - side / 2).rounded(), y: (box.midY * w - side / 2).rounded(), width: side, height: side)
}

func unit(_ x: Double) -> Double { min(1, max(0, x)) }

/// Gives every pixel that is wanted but has no value the average of its neighbours that have one, ring after ring outwards.
func spread(_ colour: inout [Double], known: inout [Bool], wanted: (Int) -> Bool, width: Int, height: Int) {
    var missing = (0..<width * height).filter { !known[$0] && wanted($0) }
    while !missing.isEmpty {
        var found: [(Int, Double, Double, Double)] = [], rest: [Int] = []
        for i in missing {
            let x = i % width, y = i / width
            var n = 0.0, r = 0.0, g = 0.0, b = 0.0
            for yy in max(0, y - 1)...min(height - 1, y + 1) {
                for xx in max(0, x - 1)...min(width - 1, x + 1) where known[yy * width + xx] {
                    let j = (yy * width + xx) * 3
                    n += 1; r += colour[j]; g += colour[j + 1]; b += colour[j + 2]
                }
            }
            if n > 0 { found.append((i, r / n, g / n, b / n)) } else { rest.append(i) }
        }
        if found.isEmpty { return }
        for (i, r, g, b) in found { colour[i * 3] = r; colour[i * 3 + 1] = g; colour[i * 3 + 2] = b; known[i] = true }
        missing = rest
    }
}

// MARK: The cut-out and its three layers

let gold = read("emblem.jpeg"), flat = read("emblem-flat.jpeg")
guard gold.width == flat.width, gold.width == gold.height, flat.width == flat.height else { fail("the two emblems must be squares of one size") }

enum Part: UInt8 { case none, duck, ring, wheel }

struct Emblem { let whole, duck, ring, wheel: Bitmap }

func cutOut() -> Emblem {
    let source = Double(gold.width)
    let crop = square(around: emblemBox, share: 1 - 2 * margin, of: gold.width)
    let side = Int(crop.width), count = side * side
    let goldPixels = cropped(gold, crop), flatPixels = cropped(flat, crop)
    let g = goldPixels.bytes, f = flatPixels.bytes

    // The shape: magenta and the black eye have no green, the grey and the yellow have plenty.
    var alpha = [Double](repeating: 0, count: count)
    for i in 0..<count { alpha[i] = unit((Double(f[i * 4 + 1]) - 30) / 120) }

    // Which part a solid pixel belongs to. The wheel is what lies in its hub and its eight spokes.
    let cx = wheelCentre.x * source - crop.minX, cy = wheelCentre.y * source - crop.minY
    let hub = hubRadius * source, half = spokeHalfWidth * source, end = spokeEnd * source
    let rx = ringCentre.x * source - crop.minX, ry = ringCentre.y * source - crop.minY
    func fromRingCentre(_ i: Int) -> Double {
        let x = Double(i % side) + 0.5 - rx, y = Double(i / side) + 0.5 - ry
        return (x * x + y * y).squareRoot()
    }
    func inWheel(_ i: Int) -> Bool {
        let x = Double(i % side) + 0.5 - cx, y = Double(i / side) + 0.5 - cy
        let r = (x * x + y * y).squareRoot(), fromRing = fromRingCentre(i)
        // The hub is not quite round. Where the ring meets it the split is exact; elsewhere a little room keeps its edge whole.
        let meetsRing = fromRing > insideRing * source && fromRing < outsideRing * source
        if r <= (meetsRing ? hub : hub + 3) { return true }
        let turned = remainder(atan2(y, x), .pi / 4)      // measured from the nearest spoke
        let along = r * cos(turned), across = r * sin(turned)
        let beyond = max(0, along - (end - half))
        return (beyond * beyond + across * across).squareRoot() <= half
    }
    // Yellow is the duck, and so is a greyish pixel of its edge: nothing else but the wheel reaches inside the ring.
    func isDuck(_ i: Int) -> Bool { Int(f[i * 4]) - Int(f[i * 4 + 2]) > 83 || fromRingCentre(i) < insideRing * source }
    var part = [Part](repeating: .none, count: count)
    for i in 0..<count where alpha[i] == 1 {
        part[i] = inWheel(i) ? .wheel : isDuck(i) ? .duck : .ring
    }
    // An edge pixel is a mixture, so it takes the part of the solid pixels beside it.
    func grown(_ start: [Part], by passes: Int, into allowed: (Int) -> Bool) -> [Part] {
        var target = start
        for _ in 0..<passes {
            let before = target
            for y in 1..<side - 1 {
                for x in 1..<side - 1 {
                    let i = y * side + x
                    guard before[i] == .none, allowed(i) else { continue }
                    for j in [i - 1, i + 1, i - side, i + side] where before[j] != .none { target[i] = before[j]; break }
                }
            }
        }
        return target
    }
    part = grown(part, by: 8) { alpha[$0] > 0 }

    // The colour: the gold picture's, but only from well inside the shape. Its outermost pixels are mixed with the dark
    // background, so the edge takes the colour next to it instead: no dark rim on a light page, no magenta anywhere.
    var colour = [Double](repeating: 0, count: count * 3)
    var known = [Bool](repeating: false, count: count)
    let inset = 3
    for y in inset..<side - inset {
        for x in inset..<side - inset {
            let i = y * side + x
            var inside = alpha[i] == 1
            if inside { search: for yy in y - inset...y + inset { for xx in x - inset...x + inset where alpha[yy * side + xx] < 1 { inside = false; break search } } }
            guard inside else { continue }
            known[i] = true
            for c in 0..<3 { colour[i * 3 + c] = Double(g[i * 4 + c]) }
        }
    }
    spread(&colour, known: &known, wanted: { alpha[$0] > 0 }, width: side, height: side)

    func layer(_ opacity: (Int) -> Double) -> Bitmap {
        let out = Bitmap(side, side)
        for i in 0..<count {
            let a = opacity(i)
            guard a > 0 else { continue }
            for c in 0..<3 { out.bytes[i * 4 + c] = UInt8((colour[i * 3 + c] * a).rounded()) }
            out.bytes[i * 4 + 3] = UInt8((255 * a).rounded())
        }
        return out
    }
    // Where two parts touch, the lower one goes on a little beneath the upper one, or a hairline would show between them:
    // the duck lies under the ring, the ring under the wheel's hub.
    let duck = grown(part.map { $0 == .duck ? $0 : .none }, by: 12) { part[$0] == .ring && alpha[$0] == 1 }
    let ring = grown(part.map { $0 == .ring ? $0 : .none }, by: 8) { i in
        let x = Double(i % side) + 0.5 - cx, y = Double(i / side) + 0.5 - cy
        return part[i] == .wheel && alpha[i] == 1 && (x * x + y * y).squareRoot() < hub
    }
    return Emblem(whole: layer { alpha[$0] }, duck: layer { duck[$0] == .none ? 0 : alpha[$0] },
                  ring: layer { ring[$0] == .none ? 0 : alpha[$0] }, wheel: layer { part[$0] == .wheel ? alpha[$0] : 0 })
}

// MARK: Image sets

func writeImageSet(_ name: String, points: (Int, Int), draw: (Int, Int) -> Bitmap) {
    let dir = assets.appendingPathComponent(name + ".imageset", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var entries: [String] = []
        for scale in 1...3 {
            let file = name + (scale == 1 ? "" : "@\(scale)x") + ".png"
            draw(points.0 * scale, points.1 * scale).write(dir.appendingPathComponent(file))
            entries.append("    { \"filename\" : \"\(file)\", \"idiom\" : \"universal\", \"scale\" : \"\(scale)x\" }")
        }
        let contents = "{\n  \"images\" : [\n\(entries.joined(separator: ",\n"))\n  ],\n  \"info\" : { \"author\" : \"xcode\", \"version\" : 1 }\n}\n"
        try contents.write(to: dir.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
    } catch { fail("\(name): \(error)") }
}

/// The wheel alone, upright, in the middle of the canvas, `launchWheelScale` times the size it has in the emblem.
func launchWheel(_ wheel: Bitmap, _ pixels: Int) -> Bitmap {
    let source = Double(gold.width), crop = square(around: emblemBox, share: 1 - 2 * margin, of: gold.width)
    let side = crop.width / launchWheelScale
    return wheel.resized(pixels, pixels, crop: CGRect(x: wheelCentre.x * source - crop.minX - side / 2,
                                                      y: wheelCentre.y * source - crop.minY - side / 2, width: side, height: side))
}

// MARK: The picture of the empty screens

func emptyVault() -> Bitmap {
    let picture = read("duck-and-safe.jpeg")
    let source = Double(picture.width)
    let crop = CGRect(x: (vaultBox.minX * source).rounded() - 4, y: (vaultBox.minY * source).rounded() - 4,
                      width: (vaultBox.width * source).rounded() + 8, height: (vaultBox.height * source).rounded() + 8)
    let w = Int(crop.width), h = Int(crop.height)
    let p = cropped(picture, crop).bytes
    // The background is the dark that reaches the picture's edge or lies in a hole; the dark lines of the safe stay.
    let dark = 45
    func isDark(_ i: Int) -> Bool { max(p[i * 4], p[i * 4 + 1], p[i * 4 + 2]) < dark }
    var clear = [Bool](repeating: false, count: w * h)
    var queue: [Int] = (0..<w).flatMap { [$0, (h - 1) * w + $0] } + (0..<h).flatMap { [$0 * w, $0 * w + w - 1] }
    queue += vaultHoles.map { Int($0.y * source - crop.minY) * w + Int($0.x * source - crop.minX) }
    queue = queue.filter(isDark)
    for i in queue { clear[i] = true }
    while let i = queue.popLast() {
        let x = i % w, y = i / w
        for (xx, yy) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where xx >= 0 && yy >= 0 && xx < w && yy < h {
            let j = yy * w + xx
            if !clear[j], isDark(j) { clear[j] = true; queue.append(j) }
        }
    }
    // The soft edge: how much of the 5 by 5 pixels around is picture. The colour of the edge comes from further in.
    func around(_ i: Int, _ reach: Int) -> Double {
        var n = 0, all = 0
        let x = i % w, y = i / w
        for yy in max(0, y - reach)...min(h - 1, y + reach) { for xx in max(0, x - reach)...min(w - 1, x + reach) { all += 1; if !clear[yy * w + xx] { n += 1 } } }
        return Double(n) / Double(all)
    }
    var alpha = [Double](repeating: 0, count: w * h), colour = [Double](repeating: 0, count: w * h * 3), known = [Bool](repeating: false, count: w * h)
    for i in 0..<w * h {
        let near = around(i, 2)
        alpha[i] = unit((near - 0.35) / 0.5)
        guard near == 1 else { continue }
        known[i] = true
        for c in 0..<3 { colour[i * 3 + c] = Double(p[i * 4 + c]) }
    }
    spread(&colour, known: &known, wanted: { alpha[$0] > 0 }, width: w, height: h)
    let out = Bitmap(w, h)
    for i in 0..<w * h {
        for c in 0..<3 { out.bytes[i * 4 + c] = UInt8((colour[i * 3 + c] * alpha[i]).rounded()) }
        out.bytes[i * 4 + 3] = UInt8((255 * alpha[i]).rounded())
    }
    return out
}

// MARK: App icons

/// The red ribbon across the top right corner with "STAGE" in white, on a 1024-pixel icon whose tile is `tile`.
func ribbon(_ context: CGContext, tile: CGRect) {
    let unit = tile.width / 1024
    context.saveGState()
    context.translateBy(x: tile.minX, y: tile.maxY)     // the tile's top left, y upwards
    context.scaleBy(x: unit, y: unit)
    context.setFillColor(CGColor(srgbRed: 211 / 255, green: 47 / 255, blue: 47 / 255, alpha: 1))
    context.addLines(between: [CGPoint(x: 582, y: 0), CGPoint(x: 808, y: 0), CGPoint(x: 1024, y: -216), CGPoint(x: 1024, y: -442)])
    context.closePath()
    context.fillPath()
    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 88, nil)
    let text = NSAttributedString(string: "STAGE", attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
    ])
    let line = CTLineCreateWithAttributedString(text)
    context.translateBy(x: 846.5, y: -151.5)
    context.rotate(by: -.pi / 4)
    context.textPosition = .zero
    let box = CTLineGetImageBounds(line, context)
    context.textPosition = CGPoint(x: -box.midX, y: -box.midY)
    CTLineDraw(line, context)
    context.restoreGState()
}

func writeIcons(_ set: String, stage: Bool) {
    let dir = assets.appendingPathComponent(set + ".appiconset", isDirectory: true)
    let crop = square(around: emblemBox, share: iconShare, of: gold.width)
    let full = CGRect(x: 0, y: 0, width: 1024, height: 1024)
    let phone = Bitmap(1024, 1024, opaque: true)
    phone.draw(gold, crop: crop)
    if stage { ribbon(phone.context, tile: full) }
    phone.write(dir.appendingPathComponent("AppIcon-1024.png"))

    // The Mac draws no mask of its own: the same picture on a rounded tile with clear margins.
    let tile = full.insetBy(dx: 100, dy: 100)
    let plain = Bitmap(1024, 1024, opaque: true)
    plain.draw(gold, crop: crop)
    let mac = Bitmap(1024, 1024)
    mac.context.addPath(CGPath(roundedRect: tile, cornerWidth: 185.4, cornerHeight: 185.4, transform: nil))
    mac.context.clip()
    mac.context.draw(plain.image, in: tile)
    if stage { ribbon(mac.context, tile: tile) }
    for points in [16, 32, 128, 256, 512] {
        for scale in 1...2 {
            let pixels = points * scale
            (pixels == 1024 ? mac : mac.resized(pixels, pixels)).write(dir.appendingPathComponent("AppIcon-mac-\(points)@\(scale)x.png"))
        }
    }
}

let emblem = cutOut()
writeImageSet("BrandLogo", points: (96, 96)) { emblem.whole.resized($0, $1) }
writeImageSet("BrandDuck", points: (layerPoints, layerPoints)) { emblem.duck.resized($0, $1) }
writeImageSet("BrandRing", points: (layerPoints, layerPoints)) { emblem.ring.resized($0, $1) }
writeImageSet("BrandWheel", points: (layerPoints, layerPoints)) { emblem.wheel.resized($0, $1) }
writeImageSet("LaunchWheel", points: (launchPoints, launchPoints)) { pixels, _ in launchWheel(emblem.wheel, pixels) }
let vault = emptyVault()
writeImageSet("EmptyVault", points: (160, Int((160 * Double(vault.height) / Double(vault.width)).rounded()))) { vault.resized($0, $1) }
writeIcons("AppIcon", stage: false)
writeIcons("AppIcon-Stage", stage: true)
print("wrote the brand art to \(assets.path)")
