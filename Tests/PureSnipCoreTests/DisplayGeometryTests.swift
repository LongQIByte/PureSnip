import CoreGraphics
import Foundation
import Testing
@testable import PureSnipCore

@Suite("DisplayGeometry & CaptureSurface Tests")
struct DisplayGeometryTests {
    /// Clean synthetic 3-display layout covering mixed Retina/1x scales, negative X/Y offsets,
    /// bottom/left Dock visibleFrames, notch safe areas, and vertical portrait geometry.
    private func makeSyntheticMultiDisplayLayout() -> DisplayLayout {
        DisplayLayout.fromCGDisplays(
            [
                // PrimaryDisplay: 1440x900 @ 2x with top menu/notch + bottom Dock
                (displayID: 101, cgFrame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2.0, isPrimary: true),
                // LeftLandscapeDisplay: 1920x1080 @ 2x positioned left with negative X & Y
                (displayID: 102, cgFrame: CGRect(x: -1920, y: -120, width: 1920, height: 1080), scale: 2.0, isPrimary: false),
                // RightPortraitDisplay: 1080x1920 @ 1x rotated vertical display on the right
                (displayID: 103, cgFrame: CGRect(x: 1440, y: -360, width: 1080, height: 1920), scale: 1.0, isPrimary: false)
            ],
            visibleInsets: [
                101: DisplaySafeInsets(top: 32, left: 0, bottom: 72, right: 0),
                102: DisplaySafeInsets(top: 24, left: 0, bottom: 0, right: 0),
                103: DisplaySafeInsets(top: 24, left: 0, bottom: 0, right: 0)
            ],
            safeInsets: [
                101: DisplaySafeInsets(top: 37, left: 0, bottom: 0, right: 0)
            ]
        )
    }

    @Test("Primary height anchors AppKit <-> CG conversions across synthetic 3-display layout")
    func testBidirectionalConversionsAcrossDisplays() {
        let layout = makeSyntheticMultiDisplayLayout()
        #expect(layout.hasPrimaryDisplay)
        #expect(layout.primaryHeight == 900)

        let primary = layout.display(id: 101)!
        #expect(primary.appKitFrame == CGRect(x: 0, y: 0, width: 1440, height: 900))
        // safeAreaInsets.top (37) tightens visible top (32) further
        #expect(primary.localSafeAppKitRect == CGRect(x: 0, y: 72, width: 1440, height: 900 - 72 - 37))

        // LeftLandscapeDisplay: CG y in [-120, 960] => AppKit y = 900 - 960 = -60, maxY = 1020
        let left = layout.display(id: 102)!
        #expect(left.appKitFrame == CGRect(x: -1920, y: -60, width: 1920, height: 1080))

        // RightPortraitDisplay: CG y in [-360, 1560] => AppKit y = 900 - 1560 = -660, maxY = 1260
        let right = layout.display(id: 103)!
        #expect(right.appKitFrame == CGRect(x: 1440, y: -660, width: 1080, height: 1920))

        let samples: [CGRect] = [
            CGRect(x: 100, y: 200, width: 400, height: 300),
            CGRect(x: -1500, y: 360, width: 640, height: 480),
            CGRect(x: 1520, y: -500, width: 800, height: 1200)
        ]

        for rect in samples {
            let cg = layout.appKitToCG(rect: rect)
            #expect(layout.cgToAppKit(rect: cg) == rect)
            let pt = CGPoint(x: rect.midX, y: rect.midY)
            #expect(layout.cgToAppKit(point: layout.appKitToCG(point: pt)) == pt)
        }
    }

    @Test("Invalid display IDs, inter-display dead space, and unified boundary rounding parity")
    func testInvalidInputsGapsAndRoundingParity() {
        let invalidLayout = DisplayLayout(displays: [
            DisplayDescriptor(displayID: 0, appKitFrame: CGRect(x: 0, y: 0, width: 1000, height: 800), cgFrame: CGRect(x: 0, y: 0, width: 1000, height: 800), backingScaleFactor: 2.0, isPrimary: true)
        ])
        #expect(invalidLayout.displays.isEmpty)
        #expect(!invalidLayout.hasPrimaryDisplay)
        #expect(PixelSize(validatingWidth: 0, height: 100) == nil)
        #expect(PixelSize(validatingWidth: 100, height: -4) == nil)

        // Two separated displays with a 100pt horizontal dead gap between them
        let gapped = DisplayLayout.fromCGDisplays([
            (displayID: 201, cgFrame: CGRect(x: 0, y: 0, width: 1000, height: 800), scale: 2.0, isPrimary: true),
            (displayID: 202, cgFrame: CGRect(x: 1100, y: 0, width: 1000, height: 800), scale: 1.0, isPrimary: false)
        ])
        // Point inside gap returns nil (never snaps across dead space!)
        #expect(gapped.display(containingAppKitPoint: CGPoint(x: 1050, y: 400)) == nil)
        #expect(gapped.display(forBestOverlapWithAppKitRect: CGRect(x: 1010, y: 100, width: 80, height: 80)) == nil)

        // Fractional sourceRect produces exact parity between nativePixelSize and pixelCropRect (<= 1px, in fact 0px!)
        let d1 = gapped.display(id: 201)!
        let fracSource = CGRect(x: 10.3, y: 20.7, width: 100.4, height: 50.6)
        let native = gapped.nativePixelSize(forSourceRect: fracSource, on: d1)!
        let crop = gapped.pixelCropRect(forSourceRect: fracSource, on: d1, imagePixelWidth: 2000, imagePixelHeight: 1600)
        #expect(Int(crop.width) == native.width)
        #expect(Int(crop.height) == native.height)

        // 2x backing grid alignment preserves 0.5pt precision instead of coarse .integral rounding
        let aligned = gapped.alignLocalRectToBackingGrid(CGRect(x: 10.26, y: 20.74, width: 100.5, height: 50.5), on: d1)
        #expect(aligned.minX == 10.5)
        #expect(aligned.minY == 20.5)
    }

    @Test("CaptureSurface body/shadow coordinate transforms and transparent shadow trimming")
    func testCaptureSurfaceCoordsAndShadowTrimming() throws {
        // Construct a 400x300 RGBA canvas with opaque body at (80, 50, 240, 160) and faint shadow A=3 around it
        let w = 400, h = 300
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let p = (y * w + x) * 4
                if x >= 80 && x < 320 && y >= 50 && y < 210 {
                    // Opaque window body
                    rgba[p] = 240; rgba[p + 1] = 242; rgba[p + 2] = 245; rgba[p + 3] = 255
                } else if x >= 40 && x < 360 && y >= 30 && y < 260 {
                    // Faint shadow pixel (A = 3 — must NEVER be clipped!)
                    rgba[p] = 0; rgba[p + 1] = 0; rgba[p + 2] = 0; rgba[p + 3] = 3
                }
            }
        }
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        let prov = CGDataProvider(data: Data(rgba) as CFData)!
        let img = CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!

        let trimmed = try #require(CaptureSurface.trimTransparentOuterMargin(image: img, safetyMarginPoints: 6.0, scale: 2.0))
        #expect(!trimmed.shadowTouchesEdge)
        // Shadow non-zero bbox was [40..360) x [30..260), plus 12px pad on each side -> [28..372) x [18..272) => 344 x 254
        #expect(trimmed.image.width == 344)
        #expect(trimmed.image.height == 254)
        #expect(trimmed.image.colorSpace?.name == CGColorSpace.displayP3)
        // Detected body rect inside trimmed canvas: (80-28, 50-18, 240, 160) = (52, 32, 240, 160)
        #expect(trimmed.contentRectPx == CGRect(x: 52, y: 32, width: 240, height: 160))

        let surface = CaptureSurface(
            image: trimmed.image,
            contentRectPx: trimmed.contentRectPx,
            logicalContentSize: CGSize(width: 120, height: 80),
            backingScaleFactor: 2.0,
            kind: .window(windowID: 42, processID: 999, includeShadow: true),
            revision: 3
        )
        // Verify Section 3.4 exact mapping formulas:
        // (0, 0) -> (L, T) = (52, 32); Quartz origin = (52, 254 - 32 - 160) = (52, 62)
        #expect(surface.topLeftPixelPoint(fromNormalizedTopLeft: CGPoint(x: 0, y: 0)) == CGPoint(x: 52, y: 32))
        #expect(surface.quartzContentOriginPx == CGPoint(x: 52, y: 62))
        #expect(surface.quartzPixelPoint(fromNormalizedTopLeft: CGPoint(x: 0.5, y: 0.5)) == CGPoint(x: 172, y: 142))
    }
}
