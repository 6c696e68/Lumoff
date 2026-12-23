#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO

// Draws the two menu bar template glyphs with CoreGraphics and writes them, with
// their Contents.json files, into Lumoff/Assets.xcassets. The app icon is the
// Icon Composer document Lumoff/AppIcon.icon.
// Run from anywhere: swift scripts/make-icon.swift

let scriptURL = URL(fileURLWithPath: #filePath)
let rootURL = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let catalogURL = rootURL.appendingPathComponent("Lumoff/Assets.xcassets", isDirectory: true)
let fileManager = FileManager.default

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: red / 255.0, green: green / 255.0, blue: blue / 255.0, alpha: alpha)
}

func makeContext(width: Int, height: Int) -> CGContext {
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: srgb,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fatalError("cannot create a \(width)x\(height) px bitmap context")
    }
    context.setAllowsAntialiasing(true)
    context.setShouldAntialias(true)
    return context
}

func writePNG(_ context: CGContext, to url: URL) {
    guard let image = context.makeImage() else { fatalError("cannot render \(url.lastPathComponent)") }
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        fatalError("cannot create PNG destination for \(url.lastPathComponent)")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        fatalError("cannot write \(url.lastPathComponent)")
    }
}

func writeJSON(_ object: [String: Any], to url: URL) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else {
        fatalError("cannot encode \(url.lastPathComponent)")
    }
    var output = data
    output.append(0x0A)
    do {
        try output.write(to: url)
    } catch {
        fatalError("cannot write \(url.lastPathComponent): \(error)")
    }
}

func roundedPath(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func fillRounded(_ context: CGContext, rect: CGRect, radius: CGFloat, color fill: CGColor) {
    context.addPath(roundedPath(rect, radius))
    context.setFillColor(fill)
    context.fillPath()
}

// MARK: - Menu bar template glyphs (22 x 18 unit canvas, bottom-left origin)

let glyphSize = (width: 22, height: 18)

/// The monitor and switch of the app icon in one colour. On: filled screen, knob at the
/// right. Off: outlined screen, knob at the left. Only the fill and the knob
/// change, so the glyph does not shift in the menu bar. All edges are whole
/// units, except the outline, which is 1 px at 1x and 3 px at 2x.
func drawMenuBarGlyph(_ context: CGContext, off: Bool, scale: Int) {
    let ink = color(0, 0, 0)
    let housing = CGRect(x: 1, y: 5, width: 20, height: 12)
    let track = roundedPath(CGRect(x: 5, y: 8, width: 12, height: 6), 3)
    let knob = roundedPath(CGRect(x: off ? 6 : 12, y: 9, width: 4, height: 4), 2)

    // Even-odd: each nested shape flips between ink and transparent.
    context.addPath(roundedPath(housing, 2.5))
    if off {
        let line: CGFloat = scale == 1 ? 1 : 1.5
        context.addPath(roundedPath(housing.insetBy(dx: line, dy: line), 2.5 - line))
    }
    context.addPath(track)
    context.addPath(knob)
    context.setFillColor(ink)
    context.fillPath(using: .evenOdd)

    fillRounded(context, rect: CGRect(x: 9, y: 3, width: 4, height: 2), radius: 0, color: ink)
    fillRounded(context, rect: CGRect(x: 7, y: 1, width: 8, height: 2), radius: 1, color: ink)
}

// MARK: - Write the asset catalog

do {
    if fileManager.fileExists(atPath: catalogURL.path) {
        try fileManager.removeItem(at: catalogURL)
    }
    try fileManager.createDirectory(at: catalogURL, withIntermediateDirectories: true)

    let rootContents: [String: Any] = [
        "info": ["author": "xcode", "version": 1]
    ]
    writeJSON(rootContents, to: catalogURL.appendingPathComponent("Contents.json"))

    // MenuBarOn.imageset and MenuBarOff.imageset: 22 x 18 pt, 1x and 2x, template.
    for (name, off) in [("MenuBarOn", false), ("MenuBarOff", true)] {
        let setURL = catalogURL.appendingPathComponent("\(name).imageset", isDirectory: true)
        try fileManager.createDirectory(at: setURL, withIntermediateDirectories: true)

        var images: [[String: Any]] = []
        for (suffix, scale) in [("", 1), ("@2x", 2)] {
            let width = glyphSize.width * scale, height = glyphSize.height * scale
            let context = makeContext(width: width, height: height)
            context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            drawMenuBarGlyph(context, off: off, scale: scale)
            let file = "\(name)\(suffix).png"
            writePNG(context, to: setURL.appendingPathComponent(file))
            images.append(["filename": file, "idiom": "mac", "scale": "\(scale)x"])
            print("\(name) \(file): \(width)x\(height) px")
        }
        writeJSON(
            [
                "images": images,
                "info": ["author": "xcode", "version": 1],
                "properties": ["template-rendering-intent": "template"]
            ],
            to: setURL.appendingPathComponent("Contents.json")
        )
    }
    print("Wrote \(catalogURL.path)")
} catch {
    fatalError("cannot write asset catalog: \(error)")
}
