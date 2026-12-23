import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func renderPortholeIcon(size: Int) -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    let s = CGFloat(size)
    let fullRect = CGRect(x: 0, y: 0, width: s, height: s)

    // 1. Deep-blue squircle background
    let cornerRadius = s * 0.2237
    let bgPath = CGPath(roundedRect: fullRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
    ctx.addPath(bgPath)
    ctx.clip()

    let bgColors = [
        CGColor(srgbRed: 0.05, green: 0.11, blue: 0.22, alpha: 1.0),
        CGColor(srgbRed: 0.08, green: 0.19, blue: 0.36, alpha: 1.0)
    ] as CFArray
    let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(bgGrad, start: CGPoint(x: s * 0.5, y: 0), end: CGPoint(x: s * 0.5, y: s), options: [])

    let center = CGPoint(x: s * 0.5, y: s * 0.5)

    // 2. Outer metallic porthole bezel shadow + ring
    let outerRadius = s * 0.34
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.02), blur: s * 0.04, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45))
    ctx.setFillColor(CGColor(srgbRed: 0.72, green: 0.79, blue: 0.88, alpha: 1.0))
    ctx.fillEllipse(in: CGRect(x: center.x - outerRadius, y: center.y - outerRadius, width: outerRadius * 2, height: outerRadius * 2))
    ctx.restoreGState()

    // Bezel metallic ring shading
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: center.x - outerRadius, y: center.y - outerRadius, width: outerRadius * 2, height: outerRadius * 2))
    ctx.clip()
    let rimColors = [
        CGColor(srgbRed: 0.56, green: 0.65, blue: 0.76, alpha: 1.0),
        CGColor(srgbRed: 0.86, green: 0.91, blue: 0.97, alpha: 1.0)
    ] as CFArray
    let rimGrad = CGGradient(colorsSpace: cs, colors: rimColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        rimGrad,
        start: CGPoint(x: center.x, y: center.y - outerRadius),
        end: CGPoint(x: center.x, y: center.y + outerRadius),
        options: []
    )
    ctx.restoreGState()

    // 3. Inner glass aperture
    let glassRadius = s * 0.245
    let glassRect = CGRect(x: center.x - glassRadius, y: center.y - glassRadius, width: glassRadius * 2, height: glassRadius * 2)
    ctx.saveGState()
    ctx.addEllipse(in: glassRect)
    ctx.clip()

    // Sky/sea calm horizon inside porthole glass
    let skyColors = [
        CGColor(srgbRed: 0.09, green: 0.26, blue: 0.48, alpha: 1.0),
        CGColor(srgbRed: 0.18, green: 0.49, blue: 0.76, alpha: 1.0)
    ] as CFArray
    let skyGrad = CGGradient(colorsSpace: cs, colors: skyColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        skyGrad,
        start: CGPoint(x: center.x, y: center.y - glassRadius),
        end: CGPoint(x: center.x, y: center.y + glassRadius),
        options: []
    )

    // Subtle sea horizon band in lower third
    ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.18, blue: 0.35, alpha: 0.65))
    ctx.fill(CGRect(x: center.x - glassRadius, y: center.y - glassRadius, width: glassRadius * 2, height: glassRadius * 0.82))

    // Crisp specular glass highlight arc
    ctx.setFillColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.16))
    ctx.fillEllipse(in: CGRect(
        x: center.x - glassRadius * 0.85,
        y: center.y + glassRadius * 0.10,
        width: glassRadius * 1.7,
        height: glassRadius * 0.95
    ))
    ctx.restoreGState()

    // Inner lip stroke
    ctx.setStrokeColor(CGColor(srgbRed: 0.22, green: 0.31, blue: 0.44, alpha: 0.85))
    ctx.setLineWidth(s * 0.012)
    ctx.strokeEllipse(in: glassRect)

    // 4. Eight porthole bolts around the bezel
    let boltOrbit = (outerRadius + glassRadius) * 0.5
    let boltRadius = s * 0.017
    for i in 0..<8 {
        let angle = Double(i) * (.pi / 4.0)
        let bx = center.x + CGFloat(cos(angle)) * boltOrbit
        let by = center.y + CGFloat(sin(angle)) * boltOrbit
        ctx.setFillColor(CGColor(srgbRed: 0.34, green: 0.43, blue: 0.55, alpha: 1.0))
        ctx.fillEllipse(in: CGRect(x: bx - boltRadius, y: by - boltRadius, width: boltRadius * 2, height: boltRadius * 2))
    }

    return ctx.makeImage()!
}

func savePNG(_ image: CGImage, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "IconGen", code: 1)
    }
}

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let iosAppIconDir = root.appendingPathComponent("Apps/Porthole/Assets.xcassets/AppIcon.appiconset")
let macAppIconDir = root.appendingPathComponent("Apps/PortholeHost/Assets.xcassets/AppIcon.appiconset")

let icon1024 = renderPortholeIcon(size: 1024)
try savePNG(icon1024, to: iosAppIconDir.appendingPathComponent("AppIcon-1024.png"))

let macPixelSizes = [16, 32, 64, 128, 256, 512, 1024]
for px in macPixelSizes {
    let img = px == 1024 ? icon1024 : renderPortholeIcon(size: px)
    try savePNG(img, to: macAppIconDir.appendingPathComponent("icon_\(px).png"))
}
print("Generated Porthole icons in iOS and macOS asset catalogs.")
