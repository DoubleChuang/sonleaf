#!/usr/bin/env swift
import Foundation
import AppKit
import CoreGraphics

let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
let macDir = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let workspaceDir = macDir.deletingLastPathComponent()

func makeIconBitmap(pixelSize: Int, isMacOS: Bool) -> NSBitmapImageRep {
    let size = CGFloat(pixelSize)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fatalError("Failed to allocate NSBitmapImageRep(\(pixelSize))")
    }
    rep.size = NSSize(width: size, height: size)

    guard let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else {
        fatalError("Failed to create CGContext")
    }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    let colorSpace = CGColorSpaceCreateDeviceRGB()

    // Canvas rect (macOS uses 824/1024 squircle grid with drop shadow; iOS/Web is full-bleed opaque)
    let tileRect: CGRect
    let cornerRadius: CGFloat
    if isMacOS {
        let inset = size * (100.0 / 1024.0)
        tileRect = CGRect(x: inset, y: inset, width: size - inset * 2.0, height: size - inset * 2.0)
        cornerRadius = tileRect.width * 0.2237
    } else {
        tileRect = CGRect(x: 0, y: 0, width: size, height: size)
        cornerRadius = 0
    }

    let tilePath: CGPath = isMacOS
        ? CGPath(roundedRect: tileRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        : CGPath(rect: tileRect, transform: nil)

    // macOS subtle elevation shadow
    if isMacOS {
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -size * 0.018),
            blur: size * 0.036,
            color: CGColor(colorSpace: colorSpace, components: [0.0, 0.0, 0.0, 0.42])!
        )
        ctx.addPath(tilePath)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.09, 0.11, 0.16, 1.0])!)
        ctx.fillPath()
        ctx.restoreGState()
    }

    // Clip to icon surface
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()

    // Draw a folded leaf in the silhouette of a speech bubble. Work in 1024 pt design space.
    ctx.translateBy(x: tileRect.minX, y: tileRect.minY)
    ctx.scaleBy(x: tileRect.width / 1024, y: tileRect.height / 1024)
    func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> CGColor {
        CGColor(red: red / 255, green: green / 255, blue: blue / 255, alpha: 1)
    }
    let field = CGGradient(colorsSpace: colorSpace,
        colors: [color(13, 83, 89), color(6, 38, 53), color(4, 23, 37)] as CFArray,
        locations: [0, 0.64, 1])!
    ctx.drawLinearGradient(field, start: CGPoint(x: 150, y: 1000), end: CGPoint(x: 858, y: 0),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.saveGState()
    ctx.move(to: CGPoint(x: 192, y: 450))
    ctx.addCurve(to: CGPoint(x: 548, y: 797), control1: CGPoint(x: 192, y: 658), control2: CGPoint(x: 335, y: 797))
    ctx.addLine(to: CGPoint(x: 822, y: 797))
    ctx.addQuadCurve(to: CGPoint(x: 850, y: 769), control: CGPoint(x: 850, y: 797))
    ctx.addLine(to: CGPoint(x: 850, y: 510))
    ctx.addCurve(to: CGPoint(x: 504, y: 205), control1: CGPoint(x: 850, y: 317), control2: CGPoint(x: 718, y: 205))
    ctx.addLine(to: CGPoint(x: 380, y: 205))
    ctx.addLine(to: CGPoint(x: 223, y: 123))
    ctx.addQuadCurve(to: CGPoint(x: 192, y: 142), control: CGPoint(x: 192, y: 109))
    ctx.closePath()
    ctx.clip()
    let leaf = CGGradient(colorsSpace: colorSpace, colors: [color(236, 255, 227), color(114, 242, 193), color(32, 186, 165)] as CFArray,
        locations: [0, 0.56, 1])!
    ctx.drawLinearGradient(leaf, start: CGPoint(x: 420, y: 815), end: CGPoint(x: 612, y: 145),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.move(to: CGPoint(x: 572, y: 805))
    ctx.addLine(to: CGPoint(x: 855, y: 805))
    ctx.addLine(to: CGPoint(x: 855, y: 522))
    ctx.addLine(to: CGPoint(x: 677, y: 610))
    ctx.addQuadCurve(to: CGPoint(x: 648, y: 645), control: CGPoint(x: 658, y: 619))
    ctx.closePath()
    ctx.setFillColor(color(41, 197, 168))
    ctx.fillPath()
    ctx.move(to: CGPoint(x: 572, y: 797))
    ctx.addLine(to: CGPoint(x: 850, y: 797))
    ctx.addLine(to: CGPoint(x: 850, y: 522))
    ctx.addQuadCurve(to: CGPoint(x: 572, y: 797), control: CGPoint(x: 797, y: 777))
    ctx.setFillColor(color(192, 255, 221))
    ctx.fillPath()
    ctx.setFillColor(color(7, 45, 57))
    for (index, height) in [108, 220, 360, 192, 100].enumerated() {
        let rect = CGRect(x: 299 + index * 95, y: 493 - height / 2, width: 58, height: height)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 29, cornerHeight: 29, transform: nil))
        ctx.fillPath()
    }
    ctx.restoreGState()
    ctx.restoreGState()
    if !isMacOS { rep.hasAlpha = false }
    return rep
}

func savePNG(_ rep: NSBitmapImageRep, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "IconGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    try data.write(to: url, options: .atomic)
}

// 1. Generate macOS AppIcon.icns
let tmpIconset = FileManager.default.temporaryDirectory
    .appendingPathComponent("sonleaf-\(UUID().uuidString).iconset", isDirectory: true)
try FileManager.default.createDirectory(at: tmpIconset, withIntermediateDirectories: true)

let macSpecs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in macSpecs {
    let rep = makeIconBitmap(pixelSize: px, isMacOS: true)
    try savePNG(rep, to: tmpIconset.appendingPathComponent(filename))
}

let icnsOutputURL = macDir.appendingPathComponent("Resources/AppIcon.icns")
try FileManager.default.createDirectory(at: icnsOutputURL.deletingLastPathComponent(), withIntermediateDirectories: true)

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", tmpIconset.path, "-o", icnsOutputURL.path]
try iconutil.run()
iconutil.waitUntilExit()
try? FileManager.default.removeItem(at: tmpIconset)
guard iconutil.terminationStatus == 0 else {
    fputs("ERROR: iconutil exited with status \(iconutil.terminationStatus)\n", stderr)
    exit(1)
}

// 2. Generate iOS Assets.xcassets/AppIcon.appiconset
let iosAssetsDir = workspaceDir.appendingPathComponent("SonleafApple/MeetingRecorderIOS/Assets.xcassets", isDirectory: true)
let iosAppIconDir = iosAssetsDir.appendingPathComponent("AppIcon.appiconset", isDirectory: true)
try FileManager.default.createDirectory(at: iosAppIconDir, withIntermediateDirectories: true)

let rootContentsJSON = """
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
"""
try rootContentsJSON.write(to: iosAssetsDir.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)

let appIconContentsJSON = """
{
  "images" : [
    {
      "filename" : "AppIcon-1024.png",
      "idiom" : "universal",
      "platform" : "ios",
      "size" : "1024x1024"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
"""
try appIconContentsJSON.write(to: iosAppIconDir.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
try savePNG(makeIconBitmap(pixelSize: 1024, isMacOS: false), to: iosAppIconDir.appendingPathComponent("AppIcon-1024.png"))

let watchIcon = workspaceDir.appendingPathComponent("SonleafApple/MeetingRecorderWatch/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png")
try savePNG(makeIconBitmap(pixelSize: 1024, isMacOS: false), to: watchIcon)
let mark = iosAssetsDir.appendingPathComponent("SonleafMark.imageset")
try savePNG(makeIconBitmap(pixelSize: 228, isMacOS: false), to: mark.appendingPathComponent("SonleafMark.png"))
try """
{"images":[{"filename":"SonleafMark.png","idiom":"universal","scale":"3x"}],"info":{"author":"xcode","version":1}}
""".write(to: mark.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
print("Generated Sonleaf artwork for Mac, iPhone, iPad and Watch.")
