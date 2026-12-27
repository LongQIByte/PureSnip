import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import PureSnipCore

@Suite("AnnotationRenderer Zero-Leak Redaction & ImageExporter Atomic Tests")
struct AnnotationAndExportTests {

    private func makeTestCanvas(width: Int, height: Int, colorSpaceName: CFString = CGColorSpace.sRGB) -> CGImage {
        let cs = CGColorSpace(name: colorSpaceName)!
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        for x in stride(from: 20, to: width / 2, by: 4) {
            ctx.setFillColor(x % 8 == 0 ? CGColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1) : CGColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1))
            ctx.fill(CGRect(x: x, y: 20, width: 2, height: height - 40))
        }
        return ctx.makeImage()!
    }

    private func readPixel(image: CGImage, x: Int, yTopDown: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let w = image.width, h = image.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let cs = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        buf.withUnsafeMutableBytes { ptr in
            let ctx = CGContext(
                data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )!
            ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let off = (yTopDown * w + x) * 4
        return (buf[off], buf[off + 1], buf[off + 2], buf[off + 3])
    }

    @Test("Display P3 preserved, redo stack works, solid redaction irreversible, invalid redaction THROWS instead of leaking")
    func testP3PreservationRedoAndZeroLeakRedaction() throws {
        var state = AnnotationCanvasState()
        #expect(!state.canUndo && !state.canRedo)

        let rectItem = AnnotationItem(kind: .rectangle(CGRect(x: 0.55, y: 0.15, width: 0.30, height: 0.30)), color: .red, strokeWidthPoints: 4)
        let arrowItem = AnnotationItem(kind: .arrow(start: CGPoint(x: 0.55, y: 0.70), end: CGPoint(x: 0.85, y: 0.70)), color: .mint, strokeWidthPoints: 4)
        let mosaicItem = AnnotationItem(kind: .mosaic(CGRect(x: 0.10, y: 0.20, width: 0.30, height: 0.25), blockSizePoints: 10))
        let solidItem = AnnotationItem(kind: .redaction(CGRect(x: 0.10, y: 0.50, width: 0.30, height: 0.25)), color: .charcoal)

        state.append(rectItem)
        state.append(arrowItem)
        state.append(mosaicItem)
        state.append(solidItem)
        #expect(state.hasAnyRedaction)

        // Undo + Redo round-trip
        #expect(state.undo() == solidItem)
        #expect(state.canRedo)
        #expect(state.redo() == solidItem)
        #expect(!state.canRedo)

        let baseP3 = makeTestCanvas(width: 400, height: 300, colorSpaceName: CGColorSpace.displayP3)
        let rendered = try AnnotationRenderer.render(baseImage: baseP3, items: state.items, backingScale: 2.0)
        // Display P3 MUST be preserved (never silently converted to sRGB)!
        #expect(rendered.colorSpace?.name == CGColorSpace.displayP3)

        // Solid redaction replaces all pixels with 100% opaque uniform charcoal (zero stripes visible!)
        let s1 = readPixel(image: rendered, x: 80, yTopDown: 180)
        let s2 = readPixel(image: rendered, x: 84, yTopDown: 180)
        #expect(s1 == s2)
        #expect(s1.a == 255 && s1.r < 60 && s1.g < 65 && s1.b < 70)

        // Mosaic blurs high-frequency stripes
        let m1 = readPixel(image: rendered, x: 80, yTopDown: 95)
        let m2 = readPixel(image: rendered, x: 84, yTopDown: 95)
        #expect(abs(Int(m1.r) - Int(m2.r)) < 25)

        // Zero-leak guarantee: an empty/out-of-bounds redaction MUST THROW RenderError.redactionFailed instead of returning unredacted baseImage!
        let badRedaction = AnnotationItem(kind: .redaction(CGRect(x: 1.5, y: 1.5, width: 0.1, height: 0.1)), color: .charcoal)
        #expect(throws: AnnotationRenderer.RenderError.redactionFailed(index: 0)) {
            _ = try AnnotationRenderer.render(baseImage: baseP3, items: [badRedaction], backingScale: 2.0)
        }
    }

    @Test("Shadow-padded window CaptureSurface aligns annotations strictly to body and preserves outer shadow alpha")
    func testShadowPaddedWindowSurfaceAnnotations() throws {
        // 360x280 canvas with body at (60, 40, 240, 160) and transparent shadow A=18 outside body
        let w = 360, h = 280
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let p = (y * w + x) * 4
                if x >= 60 && x < 300 && y >= 40 && y < 200 {
                    rgba[p] = 240; rgba[p + 1] = 240; rgba[p + 2] = 240; rgba[p + 3] = 255
                } else if x >= 20 && x < 340 && y >= 20 && y < 260 {
                    rgba[p] = 0; rgba[p + 1] = 0; rgba[p + 2] = 0; rgba[p + 3] = 18
                }
            }
        }
        let img = CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: CGDataProvider(data: Data(rgba) as CFData)!,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!

        let surface = CaptureSurface(
            image: img,
            contentRectPx: CGRect(x: 60, y: 40, width: 240, height: 160),
            logicalContentSize: CGSize(width: 120, height: 80),
            backingScaleFactor: 2.0,
            kind: .window(windowID: 10, processID: 100, includeShadow: true),
            revision: 1
        )

        // Solid redaction spanning entire normalized [0, 1] x [0, 1] body
        let fullBodyRedaction = AnnotationItem(kind: .redaction(CGRect(x: 0, y: 0, width: 1, height: 1)), color: .charcoal)
        let out = try AnnotationRenderer.render(surface: surface, items: [fullBodyRedaction])

        // Inside body (180, 120) -> charcoal redacted!
        let insidePx = readPixel(image: out, x: 180, yTopDown: 120)
        #expect(insidePx.a == 255 && insidePx.r < 60)

        // Outer shadow pixel (30, 120) and transparent corner (5, 5) MUST remain 100% untouched!
        let shadowPx = readPixel(image: out, x: 30, yTopDown: 120)
        #expect(shadowPx == (0, 0, 0, 18))
        let outerClearPx = readPixel(image: out, x: 5, yTopDown: 5)
        #expect(outerClearPx == (0, 0, 0, 0))
    }

    @Test("JPEG white matte flattening, 12-way concurrent exclusive atomic save, and unavailable directory guard")
    func testJPEGWhiteMatteAnd12WayConcurrentSave() throws {
        // 1. Transparent P3 image -> JPEG flattens alpha onto crisp white (never black halo!)
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        let ctx = CGContext(
            data: nil, width: 100, height: 80, bitsPerComponent: 8, bytesPerRow: 400,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        ctx.clear(CGRect(x: 0, y: 0, width: 100, height: 80))
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 1.0))
        ctx.fill(CGRect(x: 30, y: 20, width: 40, height: 40))
        let alphaImg = ctx.makeImage()!

        let jpgData = try ImageExporter.encode(image: alphaImg, format: .jpeg, backingScaleFactor: 2.0)
        let jpgSrc = try #require(CGImageSourceCreateWithData(jpgData as CFData, nil))
        let decodedJpg = try #require(CGImageSourceCreateImageAtIndex(jpgSrc, 0, nil))
        let corner = readPixel(image: decodedJpg, x: 5, yTopDown: 5)
        #expect(corner.r > 245 && corner.g > 245 && corner.b > 245)

        // 2. Non-existent directory throws directoryUnavailable when createDirectoryIfMissing == false
        let missingDir = FileManager.default.temporaryDirectory.appendingPathComponent("PureSnipMissing_\(UUID().uuidString)", isDirectory: true)
        #expect(throws: ImageExporter.ExportError.self) {
            _ = try ImageExporter.save(image: alphaImg, toDirectory: missingDir, isLongScreenshot: false, createDirectoryIfMissing: false)
        }
        #expect(!FileManager.default.fileExists(atPath: missingDir.path))

        // 3. 12-way concurrent same-second exclusive save MUST produce 12 distinct valid PNGs!
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("PureSnipConcurrent_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fixedDate = Date(timeIntervalSince1970: 1_766_824_200)
        final class ResultCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var urls: [URL] = []
            private var errs: [Error] = []
            func appendURL(_ u: URL) { lock.withLock { urls.append(u) } }
            func appendError(_ e: Error) { lock.withLock { errs.append(e) } }
            var snapshot: (urls: [URL], errors: [Error]) { lock.withLock { (urls, errs) } }
        }
        let collector = ResultCollector()

        DispatchQueue.concurrentPerform(iterations: 12) { i in
            let tile = makeTestCanvas(width: 64 + i, height: 64)
            do {
                let url = try ImageExporter.save(
                    image: tile,
                    toDirectory: tempDir,
                    isLongScreenshot: false,
                    format: .png,
                    date: fixedDate,
                    createDirectoryIfMissing: false
                )
                collector.appendURL(url)
            } catch {
                collector.appendError(error)
            }
        }

        let collected = collector.snapshot
        #expect(collected.errors.isEmpty)
        #expect(collected.urls.count == 12)
        let uniqueNames = Set(collected.urls.map { $0.lastPathComponent })
        #expect(uniqueNames.count == 12)
        let diskFiles = try FileManager.default.contentsOfDirectory(atPath: tempDir.path).filter { $0.hasSuffix(".png") }
        #expect(diskFiles.count == 12)
    }

    @Test("Private pasteboard PNG + TIFF write preserves alpha, 144 DPI, and Display P3")
    @MainActor
    func testPrivatePasteboardReadback() throws {
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        let ctx = CGContext(
            data: nil, width: 200, height: 120, bitsPerComponent: 8, bytesPerRow: 800,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        ctx.clear(CGRect(x: 0, y: 0, width: 200, height: 120))
        ctx.setFillColor(CGColor(srgbRed: 0.4, green: 0.1, blue: 0.3, alpha: 0.5))
        ctx.fill(CGRect(x: 10, y: 10, width: 180, height: 100))
        let img = ctx.makeImage()!

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let ok = ImageExporter.copyToPasteboard(image: img, backingScaleFactor: 2.0, preserveRetinaDPI: true, pasteboard: pb)
        #expect(ok)
        let types = pb.pasteboardItems?.first?.types ?? []
        #expect(types.first == .png)
        #expect(types.contains(.tiff))

        let pngData = try #require(pb.data(forType: .png))
        let src = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        let dpiW = try #require(props[kCGImagePropertyDPIWidth] as? Double)
        #expect(abs(dpiW - 144.0) < 1.5)
        let decoded = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(decoded.colorSpace?.name == CGColorSpace.displayP3)
        let edgePx = readPixel(image: decoded, x: 1, yTopDown: 60)
        #expect(edgePx.a == 0)
        let semiPx = readPixel(image: decoded, x: 15, yTopDown: 60)
        #expect(semiPx.a > 110 && semiPx.a < 145)
    }
}
