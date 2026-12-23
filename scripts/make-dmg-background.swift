#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO

// Draws the disk image background, an arrow from the app to the Applications
// folder, as background.png and background@2x.png.
// Usage: swift scripts/make-dmg-background.swift <output directory>
// The icon positions are set in scripts/dmg-settings.py: 180 and 440, 170 from the top.

guard CommandLine.arguments.count == 2 else {
    fatalError("usage: make-dmg-background.swift <output directory>")
}
let outputURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let size = CGSize(width: 1000, height: 600)

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> CGColor {
    CGColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: 1)
}

for (scale, name) in [(1, "background.png"), (2, "background@2x.png")] {
    guard let context = CGContext(
        data: nil,
        width: Int(size.width) * scale,
        height: Int(size.height) * scale,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else { fatalError("cannot create the bitmap context") }
    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    context.setFillColor(color(238, 240, 243))
    context.fill(CGRect(origin: .zero, size: size))

    let middle = size.height - 170
    context.setStrokeColor(color(34, 168, 82))
    context.setLineWidth(8)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.move(to: CGPoint(x: 270, y: middle))
    context.addLine(to: CGPoint(x: 350, y: middle))
    context.move(to: CGPoint(x: 324, y: middle + 26))
    context.addLine(to: CGPoint(x: 350, y: middle))
    context.addLine(to: CGPoint(x: 324, y: middle - 26))
    context.strokePath()

    let url = outputURL.appendingPathComponent(name)
    guard let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)
    else { fatalError("cannot render \(name)") }
    let dpi = 72 * scale
    CGImageDestinationAddImage(destination, image, [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { fatalError("cannot write \(name)") }
}
