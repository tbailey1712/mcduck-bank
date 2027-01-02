#!/usr/bin/env swift
// Usage: make-brand-logo.swift <source.png> <imageset dir>
// Writes BrandLogo.png (96 px), BrandLogo@2x.png (192) and BrandLogo@3x.png (288) into the imageset directory: the source
// clipped to a rounded rectangle (corner radius 22.5% of the width) with transparent corners, and a Contents.json for them.
// The source is shown as a tile, not recoloured or cut out, because its cream field would otherwise vanish on the dark app.
// Swapping in new artwork later is the whole job: run this again on the new source, for example
//   ios/scripts/make-brand-logo.swift ios/App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png ios/App/Assets.xcassets/BrandLogo.imageset
// Everything in the app draws the BrandLogo image set (BrandLogo.swift and the launch screen), so nothing else changes.
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count == 3 else { FileHandle.standardError.write(Data("usage: make-brand-logo.swift <source.png> <imageset dir>\n".utf8)); exit(2) }
let sourceURL = URL(fileURLWithPath: args[1])
let outDir = URL(fileURLWithPath: args[2], isDirectory: true)

guard let src = CGImageSourceCreateWithURL(sourceURL as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
    FileHandle.standardError.write(Data("cannot read \(args[1])\n".utf8)); exit(1)
}
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let files: [(name: String, pixels: Int, scale: String)] = [("BrandLogo.png", 96, "1x"), ("BrandLogo@2x.png", 192, "2x"), ("BrandLogo@3x.png", 288, "3x")]
for file in files {
    let n = file.pixels
    guard let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }
    ctx.interpolationQuality = .high
    let rect = CGRect(x: 0, y: 0, width: n, height: n)
    let radius = CGFloat(n) * 0.225
    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
    ctx.clip()
    ctx.draw(image, in: rect)
    guard let out = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(outDir.appendingPathComponent(file.name) as CFURL, UTType.png.identifier as CFString, 1, nil) else { exit(1) }
    CGImageDestinationAddImage(dest, out, nil)
    guard CGImageDestinationFinalize(dest) else { exit(1) }
}

let images = files.map { "    { \"filename\" : \"\($0.name)\", \"idiom\" : \"universal\", \"scale\" : \"\($0.scale)\" }" }.joined(separator: ",\n")
let contents = "{\n  \"images\" : [\n\(images)\n  ],\n  \"info\" : { \"author\" : \"xcode\", \"version\" : 1 }\n}\n"
try contents.write(to: outDir.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
print("wrote \(files.count) images to \(args[2])")
