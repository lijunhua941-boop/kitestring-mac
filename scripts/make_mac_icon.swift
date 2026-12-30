// Makes Kitestring for Mac's App icon from the iPhone App's full-bleed 1024×1024 icon (docs/MAC_APP.md
// "App icon"). macOS HIG (Big Sur and later) icon grid: a 1024×1024 canvas, the artwork a centred
// 824×824 rounded square (corner radius 185.4 pt, ~22.5 %) with 100 pt of transparent margin and a
// soft drop shadow below it. Every size is drawn from the source at its own scale (no downscaling of
// a downscaled image): 16, 32, 128, 256, 512 pt at 1x and 2x, plus Contents.json (idiom mac).
// Pure CoreGraphics/ImageIO, nothing to install; same input → same PNG bytes.
//   swift scripts/make_mac_icon.swift <iPhone AppIcon.png> <…/AppIcon.appiconset>
//   e.g. swift scripts/make_mac_icon.swift ios/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png \
//          mac/App/Resources/Assets.xcassets/AppIcon.appiconset
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func fail(_ message: String) -> Never { FileHandle.standardError.write(Data((message + "\n").utf8)); exit(1) }

let args = CommandLine.arguments
guard args.count == 3 else { fail("用法：swift scripts/make_mac_icon.swift <1024×1024 源图标.png> <AppIcon.appiconset 目录>") }
let input = URL(fileURLWithPath: args[1]), output = URL(fileURLWithPath: args[2], isDirectory: true)
guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
      let artwork = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fail("无法读取：\(args[1])") }
guard artwork.width == 1024, artwork.height == 1024 else { fail("源图标应为 1024×1024，实际 \(artwork.width)×\(artwork.height)") }

// The grid, in points of the 1024 canvas.
let canvas: CGFloat = 1024, inset: CGFloat = 100, radius: CGFloat = 185.4
let tile = CGRect(x: inset, y: inset, width: canvas - 2 * inset, height: canvas - 2 * inset)
let shadowOffset = CGSize(width: 0, height: -10), shadowBlur: CGFloat = 20, shadowAlpha: CGFloat = 0.3
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func render(pixels: Int) -> CGImage {
    guard let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4,
                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fail("无法创建画布 \(pixels)") }
    let scale = CGFloat(pixels) / canvas
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    ctx.clear(CGRect(x: 0, y: 0, width: pixels, height: pixels))
    ctx.scaleBy(x: scale, y: scale)
    let path = CGPath(roundedRect: tile, cornerWidth: radius, cornerHeight: radius, transform: nil)
    // Shadow: the tile's shape filled once with a shadow (shadow geometry is in device pixels).
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: shadowOffset.width * scale, height: shadowOffset.height * scale), blur: shadowBlur * scale,
                  color: CGColor(colorSpace: space, components: [0, 0, 0, shadowAlpha])!)
    ctx.addPath(path)
    ctx.setFillColor(CGColor(colorSpace: space, components: [0, 0, 0, 1])!)
    ctx.fillPath()
    ctx.restoreGState()
    // Artwork clipped to the tile (covers the fill exactly, so only the shadow shows outside).
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    ctx.draw(artwork, in: tile)
    ctx.restoreGState()
    guard let image = ctx.makeImage() else { fail("渲染失败 \(pixels)") }
    return image
}

func write(_ image: CGImage, to url: URL) {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { fail("无法写入：\(url.path)") }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fail("写入失败：\(url.path)") }
}

try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
var images: [[String: String]] = []
var cache: [Int: CGImage] = [:]
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        let image = cache[pixels] ?? render(pixels: pixels)
        cache[pixels] = image
        write(image, to: output.appendingPathComponent(name))
        images.append(["filename": name, "idiom": "mac", "scale": "\(scale)x", "size": "\(points)x\(points)"])
        print("\(name)  \(pixels)×\(pixels)")
    }
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
let json = try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
try (json + Data("\n".utf8)).write(to: output.appendingPathComponent("Contents.json"))
// The catalog's own Contents.json, when the set sits in a fresh .xcassets.
let catalog = output.deletingLastPathComponent()
if catalog.pathExtension == "xcassets", !FileManager.default.fileExists(atPath: catalog.appendingPathComponent("Contents.json").path) {
    try Data("{\n  \"info\" : {\n    \"author\" : \"xcode\",\n    \"version\" : 1\n  }\n}\n".utf8).write(to: catalog.appendingPathComponent("Contents.json"))
}
print("写好 \(images.count) 个尺寸与 Contents.json：\(output.path)")
