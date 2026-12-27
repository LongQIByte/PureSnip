#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output_iconset_dir>\n", stderr)
    exit(1)
}

let outputDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

let entries: [(name: String, size: Int)] = [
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

func renderIcon(size: Int) -> CGImage {
    let s = CGFloat(size)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    )!

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))

    let mintColor = CGColor(srgbRed: 0.396, green: 0.878, blue: 0.694, alpha: 1.0) // #65E0B1
    let offWhite = CGColor(srgbRed: 0.965, green: 0.973, blue: 0.984, alpha: 1.0)  // #F6F8FB

    // Small-size optical simplification (<= 32px): crisp dark squircle, pixel-grid-aligned
    // 4 viewfinder brackets + single clean downward arrow, zero muddying glow or thin bars.
    if size <= 32 {
        let inset = (s * 0.08).rounded()
        let cardRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
        let radius = (cardRect.width * 0.24).rounded()
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.addPath(cardPath)
        ctx.setFillColor(CGColor(srgbRed: 0.095, green: 0.118, blue: 0.155, alpha: 1.0))
        ctx.fillPath()

        ctx.addPath(cardPath)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18))
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        let strokeW: CGFloat = size <= 16 ? 1.5 : 2.0
        let pad = (s * 0.25).rounded()
        let vf = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
        let arm = max(2.0, (vf.width * 0.30).rounded())

        ctx.saveGState()
        ctx.setStrokeColor(mintColor)
        ctx.setLineWidth(strokeW)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // Four pixel-aligned corner brackets
        let corners: [(CGPoint, CGPoint, CGPoint)] = [
            (CGPoint(x: vf.minX, y: vf.maxY - arm), CGPoint(x: vf.minX, y: vf.maxY), CGPoint(x: vf.minX + arm, y: vf.maxY)),
            (CGPoint(x: vf.maxX - arm, y: vf.maxY), CGPoint(x: vf.maxX, y: vf.maxY), CGPoint(x: vf.maxX, y: vf.maxY - arm)),
            (CGPoint(x: vf.minX, y: vf.minY + arm), CGPoint(x: vf.minX, y: vf.minY), CGPoint(x: vf.minX + arm, y: vf.minY)),
            (CGPoint(x: vf.maxX - arm, y: vf.minY), CGPoint(x: vf.maxX, y: vf.minY), CGPoint(x: vf.maxX, y: vf.minY + arm))
        ]
        for (a, b, c) in corners {
            ctx.beginPath()
            ctx.move(to: a)
            ctx.addLine(to: b)
            ctx.addLine(to: c)
            ctx.strokePath()
        }

        // Single crisp downward arrow centered inside viewfinder
        let cx = (s * 0.5).rounded()
        let topY = (s * 0.64).rounded()
        let tipY = (s * 0.36).rounded()
        let wing = max(2.0, (s * 0.13).rounded())
        ctx.setStrokeColor(offWhite)
        ctx.setLineWidth(strokeW)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: cx, y: topY))
        ctx.addLine(to: CGPoint(x: cx, y: tipY))
        ctx.move(to: CGPoint(x: cx - wing, y: tipY + wing))
        ctx.addLine(to: CGPoint(x: cx, y: tipY))
        ctx.addLine(to: CGPoint(x: cx + wing, y: tipY + wing))
        ctx.strokePath()
        ctx.restoreGState()

        return ctx.makeImage()!
    }

    // Large sizes (>= 64px): refined dark studio card with subtle depth, crisp #65E0B1 viewfinder,
    // and clean downward scroll indicator — compact PNG compression (no noisy radial dithering).
    let inset = s * 0.095
    let cardRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let cornerRadius = cardRect.width * 0.225
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.028, color: CGColor(gray: 0, alpha: 0.30))
    ctx.addPath(cardPath)
    ctx.setFillColor(CGColor(srgbRed: 0.086, green: 0.102, blue: 0.133, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    let bgColors = [
        CGColor(srgbRed: 0.133, green: 0.157, blue: 0.200, alpha: 1.0),
        CGColor(srgbRed: 0.075, green: 0.090, blue: 0.122, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: cardRect.midX, y: cardRect.maxY),
            end: CGPoint(x: cardRect.midX, y: cardRect.minY),
            options: []
        )
    }
    ctx.restoreGState()

    // Crisp glass rim
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.16))
    ctx.setLineWidth(max(1.0, s * 0.010))
    ctx.strokePath()
    ctx.restoreGState()

    // Viewfinder corner brackets (#65E0B1)
    let vfInset = s * 0.245
    let vfRect = CGRect(x: vfInset, y: vfInset, width: s - vfInset * 2, height: s - vfInset * 2)
    let arm = vfRect.width * 0.28
    let strokeW = max(2.0, s * 0.054)

    ctx.saveGState()
    ctx.setStrokeColor(mintColor)
    ctx.setLineWidth(strokeW)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    let corners: [(CGPoint, CGPoint, CGPoint)] = [
        (CGPoint(x: vfRect.minX, y: vfRect.maxY - arm), CGPoint(x: vfRect.minX, y: vfRect.maxY), CGPoint(x: vfRect.minX + arm, y: vfRect.maxY)),
        (CGPoint(x: vfRect.maxX - arm, y: vfRect.maxY), CGPoint(x: vfRect.maxX, y: vfRect.maxY), CGPoint(x: vfRect.maxX, y: vfRect.maxY - arm)),
        (CGPoint(x: vfRect.minX, y: vfRect.minY + arm), CGPoint(x: vfRect.minX, y: vfRect.minY), CGPoint(x: vfRect.minX + arm, y: vfRect.minY)),
        (CGPoint(x: vfRect.maxX - arm, y: vfRect.minY), CGPoint(x: vfRect.maxX, y: vfRect.minY), CGPoint(x: vfRect.maxX, y: vfRect.minY + arm))
    ]
    for (a, b, c) in corners {
        ctx.beginPath()
        ctx.move(to: a)
        ctx.addLine(to: b)
        ctx.addLine(to: c)
        ctx.strokePath()
    }
    ctx.restoreGState()

    // Clean scroll document bars + downward chevron
    let barW = vfRect.width * 0.44
    let barH = max(2.0, s * 0.046)
    let barX = s * 0.5 - barW * 0.5

    ctx.saveGState()
    let bar1 = CGRect(x: barX, y: s * 0.58, width: barW, height: barH)
    ctx.addPath(CGPath(roundedRect: bar1, cornerWidth: barH * 0.5, cornerHeight: barH * 0.5, transform: nil))
    ctx.setFillColor(offWhite)
    ctx.fillPath()

    let bar2 = CGRect(x: barX, y: s * 0.485, width: barW * 0.76, height: barH)
    ctx.addPath(CGPath(roundedRect: bar2, cornerWidth: barH * 0.5, cornerHeight: barH * 0.5, transform: nil))
    ctx.setFillColor(mintColor)
    ctx.fillPath()

    let chevW = vfRect.width * 0.26
    let chevY = s * 0.38
    ctx.setStrokeColor(offWhite)
    ctx.setLineWidth(max(2.0, s * 0.046))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.beginPath()
    ctx.move(to: CGPoint(x: s * 0.5 - chevW * 0.5, y: chevY + chevW * 0.28))
    ctx.addLine(to: CGPoint(x: s * 0.5, y: chevY - chevW * 0.26))
    ctx.addLine(to: CGPoint(x: s * 0.5 + chevW * 0.5, y: chevY + chevW * 0.28))
    ctx.strokePath()
    ctx.restoreGState()

    return ctx.makeImage()!
}

for entry in entries {
    let img = renderIcon(size: entry.size)
    let destURL = outputDir.appendingPathComponent(entry.name)
    guard let dest = CGImageDestinationCreateWithURL(destURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fputs("Failed to create PNG destination: \(destURL.path)\n", stderr)
        exit(1)
    }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else {
        fputs("Failed to finalize PNG: \(destURL.path)\n", stderr)
        exit(1)
    }
}

print("Generated optical-tuned iconset (\(entries.count) PNGs) at \(outputDir.path)")
