import CoreGraphics
import Foundation
import Testing
@testable import PureSnipCore

@Suite("ScrollStitcher Industrial-Grade Alignment & Counterexample Tests")
struct ScrollStitcherTests {

    // MARK: - Synthetic Generators (Including Exact Audit Section 4.1 Counterexample Generator)

    private func makeProbeFrame(_ off: Int, mode: String, w: Int = 400, h: Int = 320, colorSpaceName: CFString = CGColorSpace.sRGB) -> CGImage {
        var a = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                var r = y + off
                if mode == "period" { r = (r + 4096) % 32 }
                if mode == "sidebar" && x < w / 3 { r = y }
                let v: Int
                if mode == "sparse" {
                    v = (r >= 140 && r < 150 && x >= 70 && x < 90) ? 0 : 255
                } else if mode == "row" {
                    v = ((r &* 2654435761) ^ ((r &* 196613) >> 5)) >> 17 & 255
                } else {
                    v = (r * 37 + x * 7 + ((r / 4) ^ (x / 8)) * 13) & 255
                }
                let p = (y * w + x) * 4
                a[p] = UInt8(v)
                a[p + 1] = UInt8(v)
                a[p + 2] = UInt8(v)
            }
        }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: CGColorSpace(name: colorSpaceName)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: CGDataProvider(data: Data(a) as CFData)!,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private func makeSyntheticDocument(width: Int, height: Int, colorSpaceName: CFString = CGColorSpace.sRGB) -> CGImage {
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 248, count: bytesPerRow * height)

        for y in 0..<height {
            let section = y / 72
            let localY = y % 72
            let rowHash = UInt64(section &* 2654435761) ^ UInt64((y / 12) &* 2246822519)

            let bgR = UInt8(240 + (section * 7) % 14)
            let bgG = UInt8(242 + (section * 11) % 12)
            let bgB = UInt8(246 + (section * 5) % 9)

            for x in 0..<width {
                let off = y * bytesPerRow + x * 4
                var r = bgR, g = bgG, b = bgB

                if localY == 0 || localY == 1 {
                    r = 212; g = 218; b = 224
                } else if localY >= 12 && localY <= 58 {
                    if x >= 24 && x < 70 {
                        r = UInt8(50 + ((section * 53 + localY * 3) % 180))
                        g = UInt8(70 + ((section * 97 + x * 2) % 160))
                        b = UInt8(90 + ((section * 37) % 150))
                    } else if x >= 90 && x < width - 60 {
                        let lineIndex = (localY - 12) / 14
                        let inGlyph = ((localY - 12) % 14) < 8
                        let lineLen = 140 + Int((rowHash >> (lineIndex * 7)) % UInt64(max(40, width - 260)))
                        if inGlyph && (x - 90) < lineLen {
                            let tokenSeed = (x / 11) ^ (section * 19) ^ (lineIndex * 31) ^ (y / 3)
                            if (tokenSeed % 5) != 0 {
                                let ink = UInt8(28 + ((section * 23 + lineIndex * 41) % 70))
                                r = ink
                                g = UInt8(min(255, Int(ink) + ((section % 3 == 0) ? 35 : 8)))
                                b = UInt8(min(255, Int(ink) + ((section % 2 == 0) ? 50 : 12)))
                            }
                        }
                    }
                }
                pixels[off] = r; pixels[off + 1] = g; pixels[off + 2] = b; pixels[off + 3] = 255
            }
        }
        let cs = CGColorSpace(name: colorSpaceName)!
        let prov = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private func renderViewportFrame(
        from document: CGImage,
        viewportHeight: Int,
        scrollY: Int,
        stickyHeaderHeight: Int = 0,
        stickyFooterHeight: Int = 0,
        scrollbarThumbY: Int? = nil
    ) -> CGImage {
        let width = document.width
        let bodyH = viewportHeight - stickyHeaderHeight - stickyFooterHeight
        let cs = document.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil, width: width, height: viewportHeight, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!

        let bodyCrop = document.cropping(to: CGRect(x: 0, y: scrollY, width: width, height: bodyH))!
        ctx.draw(bodyCrop, in: CGRect(x: 0, y: stickyFooterHeight, width: width, height: bodyH))

        if stickyHeaderHeight > 0 {
            ctx.setFillColor(CGColor(srgbRed: 0.11, green: 0.15, blue: 0.22, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: viewportHeight - stickyHeaderHeight, width: width, height: stickyHeaderHeight))
            ctx.setFillColor(CGColor(srgbRed: 0.396, green: 0.878, blue: 0.694, alpha: 1.0))
            ctx.fill(CGRect(x: 20, y: viewportHeight - stickyHeaderHeight + 16, width: 90, height: max(8, stickyHeaderHeight - 32)))
            ctx.setFillColor(CGColor(srgbRed: 0.85, green: 0.88, blue: 0.92, alpha: 1.0))
            ctx.fill(CGRect(x: 135, y: viewportHeight - stickyHeaderHeight + 22, width: 160, height: 12))
        }
        if stickyFooterHeight > 0 {
            ctx.setFillColor(CGColor(srgbRed: 0.15, green: 0.17, blue: 0.20, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: stickyFooterHeight))
            ctx.setFillColor(CGColor(srgbRed: 0.396, green: 0.878, blue: 0.694, alpha: 1.0))
            ctx.fill(CGRect(x: width - 130, y: 10, width: 100, height: max(8, stickyFooterHeight - 20)))
        }
        if let thumbTopY = scrollbarThumbY {
            let thumbH = 90
            ctx.setFillColor(CGColor(srgbRed: 0.22, green: 0.22, blue: 0.25, alpha: 1.0))
            ctx.fill(CGRect(x: width - 16, y: viewportHeight - thumbTopY - thumbH, width: 12, height: thumbH))
        }
        return ctx.makeImage()!
    }

    private func extractRGBA(_ image: CGImage) -> [UInt8] {
        let w = image.width, h = image.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let cs = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        buf.withUnsafeMutableBytes { ptr in
            let ctx = CGContext(
                data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return buf
    }

    private func computePixelMAE(_ a: CGImage, _ b: CGImage, excludeRightPixels: Int = 0) -> Double {
        guard a.width == b.width, a.height == b.height else { return 255.0 }
        let bufA = extractRGBA(a), bufB = extractRGBA(b)
        let w = a.width, h = a.height, xEnd = max(1, w - excludeRightPixels)
        var sum = 0, count = 0
        for y in 0..<h {
            let row = y * w * 4
            for x in 0..<xEnd {
                let p = row + x * 4
                sum += abs(Int(bufA[p]) - Int(bufB[p])) + abs(Int(bufA[p + 1]) - Int(bufB[p + 1])) + abs(Int(bufA[p + 2]) - Int(bufB[p + 2]))
                count += 3
            }
        }
        return Double(sum) / Double(max(1, count))
    }

    // MARK: - ALL Audit Section 4.1 Counterexamples

    @Test("Periodic period-32 content (+70, -10, +64) NEVER silently mis-stitches")
    func testPeriodicAmbiguityRejection() {
        // 1. period +70 -> MUST return .ambiguous (previously mis-stitched +6!)
        let st1 = ScrollStitcher()
        _ = st1.appendFrame(makeProbeFrame(0, mode: "period"))
        let r1 = st1.appendFrame(makeProbeFrame(70, mode: "period"))
        #expect(r1 == .ambiguous)
        #expect(st1.totalHeight == 320)
        #expect(st1.segmentCount == 0)

        // 2. period -10 -> MUST return .ambiguous (previously grew +22 on scrollback!)
        let st2 = ScrollStitcher()
        _ = st2.appendFrame(makeProbeFrame(0, mode: "period"))
        let r2 = st2.appendFrame(makeProbeFrame(-10, mode: "period"))
        #expect(r2 == .ambiguous)
        #expect(st2.totalHeight == 320)

        // 3. period +64 -> identical viewport -> MUST return .noMotion
        let st3 = ScrollStitcher()
        _ = st3.appendFrame(makeProbeFrame(0, mode: "period"))
        let r3 = st3.appendFrame(makeProbeFrame(64, mode: "period"))
        #expect(r3 == .noMotion)
        #expect(st3.totalHeight == 320)
    }

    @Test("Static 1/3 left sidebar, sparse 20x10 on white, odd +37 on 1000px, and +1 micro-step all align accurately")
    func testSidebarSparseOddShiftAndMicroStep() {
        // 4. Static 1/3 left sidebar +48 -> stitches +48 cleanly!
        let stSidebar = ScrollStitcher()
        _ = stSidebar.appendFrame(makeProbeFrame(0, mode: "sidebar"))
        let resSidebar = stSidebar.appendFrame(makeProbeFrame(48, mode: "sidebar"))
        guard case .stitched(let dySidebar, let totalSidebar, _, _, _) = resSidebar else {
            Issue.record("Expected sidebar +48 to stitch, got \(resSidebar)")
            return
        }
        #expect(dySidebar == 48)
        #expect(totalSidebar == 368)
        #expect(stSidebar.hasStaticSidebarDetected)

        // 5. Sparse 20x10 black square on pure white moving +24 -> NOT diluted to noMotion!
        let stSparse = ScrollStitcher()
        _ = stSparse.appendFrame(makeProbeFrame(0, mode: "sparse"))
        let resSparse = stSparse.appendFrame(makeProbeFrame(24, mode: "sparse"))
        guard case .stitched(let dySparse, let totalSparse, _, _, _) = resSparse else {
            Issue.record("Expected sparse +24 to stitch, got \(resSparse)")
            return
        }
        #expect(dySparse == 24)
        #expect(totalSparse == 344)

        // 6. Odd integer shift +37 on 1000px row-hash frame -> NEVER skipped by dyStep=2!
        let stOdd = ScrollStitcher()
        _ = stOdd.appendFrame(makeProbeFrame(0, mode: "row", h: 1000))
        let resOdd = stOdd.appendFrame(makeProbeFrame(37, mode: "row", h: 1000))
        guard case .stitched(let dyOdd, let totalOdd, _, _, _) = resOdd else {
            Issue.record("Expected odd +37 on 1000px to stitch, got \(resOdd)")
            return
        }
        #expect(dyOdd == 37)
        #expect(totalOdd == 1037)

        // 7. +1 micro-step -> stitches +1 cleanly!
        let stMicro = ScrollStitcher()
        _ = stMicro.appendFrame(makeProbeFrame(0, mode: "base"))
        let resMicro = stMicro.appendFrame(makeProbeFrame(1, mode: "base"))
        guard case .stitched(let dyMicro, let totalMicro, _, _, _) = resMicro else {
            Issue.record("Expected +1 micro-step to stitch, got \(resMicro)")
            return
        }
        #expect(dyMicro == 1)
        #expect(totalMicro == 321)

        // 8. Height 32 with +34 jump (zero overlap) -> rejected as .needsSlowerScroll!
        let stNoOverlap = ScrollStitcher()
        _ = stNoOverlap.appendFrame(makeProbeFrame(0, mode: "base", h: 32))
        #expect(stNoOverlap.appendFrame(makeProbeFrame(34, mode: "base", h: 32)) == .needsSlowerScroll)
    }

    @Test("Frame-0 maxTotalHeight cap, invalid config validation, and compact independent strip memory")
    func testFrame0CapConfigValidationAndMemoryAccounting() {
        // Frame 0 exceeding maxTotalHeight MUST return .reachedLimit and remain uninitialized!
        let cap = ScrollStitcher(configuration: .init(maxTotalHeight: 512))
        let out = cap.appendFrame(makeProbeFrame(0, mode: "base", h: 640))
        #expect(out == .reachedLimit)
        #expect(cap.lastLimitReason == .maxTotalHeight)
        #expect(cap.totalHeight == 0)
        #expect(cap.composeImage() == nil)

        // Invalid NaN / negative configs rejected by validating initializer
        #expect(ScrollStitcher.Configuration(validatingScaleFactor: .nan) == nil)
        #expect(ScrollStitcher.Configuration(validatingScaleFactor: 2.0, maxTotalHeight: -10) == nil)
        #expect(ScrollStitcher.Configuration(validatingScaleFactor: 2.0, minShiftPixels: 0) == nil)
        #expect(ScrollStitcher.Configuration(validatingScaleFactor: 2.0, maxShiftRatio: 1.5) == nil)

        // Independent compact strip storage check: 10 segments of +40px on 400x320 should store ~400*4*(320 + 400) = ~1.15 MB,
        // NOT 11 full frames (~5.6 MB)!
        let st = ScrollStitcher()
        for i in 0...10 {
            _ = st.appendFrame(makeProbeFrame(i * 40, mode: "base", w: 400, h: 320))
        }
        #expect(st.totalHeight == 720)
        #expect(st.segmentCount == 10)
        // Strips bytes alone: 400*4*720 = 1,152,000 B + 1 referenceFrame (~650 KB) << 2.5 MB
        #expect(st.workingMemoryBytesInUse < 2_600_000)
    }

    @Test("Undo hold-until-realigned prevents static frames from auto-reappending undone segment")
    func testUndoHoldUntilRealigned() throws {
        let doc = makeSyntheticDocument(width: 500, height: 1800)
        let viewportH = 440
        let stitcher = ScrollStitcher(configuration: .init(scaleFactor: 2.0))

        let f0 = renderViewportFrame(from: doc, viewportHeight: viewportH, scrollY: 0)
        let f150 = renderViewportFrame(from: doc, viewportHeight: viewportH, scrollY: 150)
        let f320 = renderViewportFrame(from: doc, viewportHeight: viewportH, scrollY: 320)
        let f260 = renderViewportFrame(from: doc, viewportHeight: viewportH, scrollY: 260)

        _ = stitcher.appendFrame(f0)
        _ = stitcher.appendFrame(f150)
        _ = stitcher.appendFrame(f320)
        #expect(stitcher.totalHeight == viewportH + 320)
        #expect(stitcher.segmentCount == 2)

        // Undo segment 2 -> enters realignment hold!
        #expect(stitcher.undoLastSegment())
        #expect(stitcher.totalHeight == viewportH + 150)
        #expect(stitcher.isAwaitingRealignmentAfterUndo)

        // Identical static frames still sitting at scrollY=320 MUST NOT auto-reappend!
        #expect(stitcher.appendFrame(f320) == .noMotion)
        #expect(stitcher.appendFrame(f320) == .noMotion)
        #expect(stitcher.totalHeight == viewportH + 150)
        #expect(stitcher.segmentCount == 1)

        // User scrolls back to a genuinely different position (scrollY=260, +110 from 150) -> realigns & stitches!
        guard case .stitched(let dy, let totalH, let segs, _, _) = stitcher.appendFrame(f260) else {
            Issue.record("Expected continuation at 260 after undo to stitch")
            return
        }
        #expect(dy == 110)
        #expect(totalH == viewportH + 260)
        #expect(segs == 2)
        #expect(!stitcher.isAwaitingRealignmentAfterUndo)
    }

    @Test("Positive regression: smooth/fast scroll, sticky header/footer, scrollbar, P3 preservation, & chunked tiles")
    func testPositiveMatrixP3AndChunkedTiles() throws {
        // Display P3 wide gamut document
        let doc = makeSyntheticDocument(width: 600, height: 2200, colorSpaceName: CGColorSpace.displayP3)
        let viewportH = 520
        let headerH = 56
        let footerH = 44
        let bodyH = viewportH - headerH - footerH
        let offsets = [0, 120, 310, 540, 790]

        let stitcher = ScrollStitcher(configuration: .init(scaleFactor: 2.0))
        for (idx, offset) in offsets.enumerated() {
            let frame = renderViewportFrame(
                from: doc,
                viewportHeight: viewportH,
                scrollY: offset,
                stickyHeaderHeight: headerH,
                stickyFooterHeight: footerH,
                scrollbarThumbY: 20 + idx * 70
            )
            let outcome = stitcher.appendFrame(frame)
            if idx == 0 {
                #expect(outcome == .initialized(width: 600, height: viewportH))
            } else {
                guard case .stitched(let dy, _, _, _, _) = outcome else {
                    Issue.record("Step \(idx) failed: \(outcome)")
                    return
                }
                #expect(dy == offset - offsets[idx - 1])
            }
        }

        let expectedH = headerH + offsets.last! + bodyH + footerH
        #expect(stitcher.totalHeight == expectedH)
        let stitched = try #require(stitcher.composeImage())
        #expect(stitched.height == expectedH)
        // Display P3 color space MUST be preserved end-to-end (never silently downgraded to sRGB)!
        #expect(stitched.colorSpace?.name == CGColorSpace.displayP3)

        // Exact body match excluding right scrollbar exclusion zone
        let stitchedBody = try #require(stitched.cropping(to: CGRect(x: 0, y: headerH, width: 600, height: offsets.last! + bodyH)))
        let truthBody = try #require(doc.cropping(to: CGRect(x: 0, y: 0, width: 600, height: offsets.last! + bodyH)))
        #expect(computePixelMAE(stitchedBody, truthBody, excludeRightPixels: 24) < 0.1)

        // Chunked preview tiles cover entire height seamlessly
        let tileCount = stitcher.previewTileCount(targetWidth: 300, tileHeightPx: 256)
        #expect(tileCount >= 2)
        var covered = 0
        for idx in 0..<tileCount {
            let tile = try #require(stitcher.makePreviewTile(tileIndex: idx, targetWidth: 300, tileHeightPx: 256))
            #expect(tile.image.width == 300)
            #expect(tile.scaledYStart == covered)
            covered += tile.scaledHeight
        }
        let expectedScaledH = Int((Double(expectedH) * 0.5).rounded())
        #expect(covered == expectedScaledH)
    }

    @Test("Upward scrollback & overspeed recovery preserve exact ground truth")
    func testScrollbackAndOverspeedRecovery() throws {
        let doc = makeSyntheticDocument(width: 520, height: 2200)
        let vh = 480
        let st = ScrollStitcher(configuration: .init(scaleFactor: 2.0))
        _ = st.appendFrame(renderViewportFrame(from: doc, viewportHeight: vh, scrollY: 0))
        _ = st.appendFrame(renderViewportFrame(from: doc, viewportHeight: vh, scrollY: 160))

        // Upward scrollback
        #expect(st.appendFrame(renderViewportFrame(from: doc, viewportHeight: vh, scrollY: 70)) == .scrolledBack(deltaY: 90))
        #expect(st.totalHeight == vh + 160)

        // Massive overspeed jump
        #expect(st.appendFrame(renderViewportFrame(from: doc, viewportHeight: vh, scrollY: 1100)) == .needsSlowerScroll)
        #expect(st.totalHeight == vh + 160)

        // Clean recovery into overlap
        guard case .stitched(let dy, let newH, _, _, _) = st.appendFrame(renderViewportFrame(from: doc, viewportHeight: vh, scrollY: 360)) else {
            Issue.record("Recovery failed")
            return
        }
        #expect(dy == 200)
        #expect(newH == vh + 360)

        let final = try #require(st.composeImage())
        let truth = try #require(doc.cropping(to: CGRect(x: 0, y: 0, width: 520, height: vh + 360)))
        #expect(computePixelMAE(final, truth) < 0.1)
    }
}
