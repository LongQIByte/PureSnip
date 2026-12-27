import CoreGraphics
import Foundation

/// Native CoreGraphics renderer for lightweight annotations & zero-leak redactions.
///
/// Guarantees:
/// - Throws `RenderError` on ANY failure (never silently returns unredacted `baseImage`!).
/// - Preserves source SDR color space (Display P3 stays Display P3).
/// - Renders strictly within `CaptureSurface.contentRectPx` and preserves native window rounded corners
///   and outer drop shadow alpha mask pixel-for-pixel.
/// - Draws vector annotations first and redactions (`.mosaic` / `.redaction`) LAST, with outward integer-pixel
///   alignment so no boundary pixel leaks and later mosaics never un-obscure earlier redactions.
public enum AnnotationRenderer {
    public enum RenderError: Error, LocalizedError, Equatable {
        case invalidCanvas
        case contextCreationFailed
        case redactionFailed(index: Int)
        case outputImageCreationFailed

        public var errorDescription: String? {
            switch self {
            case .invalidCanvas:
                return "无法渲染标注：图像尺寸无效"
            case .contextCreationFailed:
                return "无法创建图像渲染上下文，已中止导出以保护隐私内容"
            case .redactionFailed:
                return "打码/遮挡渲染失败，已阻止导出原图以防敏感信息泄漏"
            case .outputImageCreationFailed:
                return "合成标注图像失败，已中止导出"
            }
        }
    }

    private static let rgbaBitmapInfo: UInt32 =
        CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    /// Renders `items` on top of `baseImage` at full pixel resolution, preserving source color space.
    /// Throws on any context or redaction failure — NEVER leaks unredacted pixels.
    public static func render(
        baseImage: CGImage,
        items: [AnnotationItem],
        backingScale: CGFloat = 2.0
    ) throws -> CGImage {
        let surface = CaptureSurface(
            image: baseImage,
            contentRectPx: CGRect(x: 0, y: 0, width: baseImage.width, height: baseImage.height),
            logicalContentSize: CGSize(
                width: CGFloat(baseImage.width) / max(1.0, backingScale),
                height: CGFloat(baseImage.height) / max(1.0, backingScale)
            ),
            backingScaleFactor: backingScale,
            kind: .region,
            revision: 1
        )
        return try render(surface: surface, items: items, backingScale: backingScale)
    }

    /// Renders `items` normalized to `surface.contentRectPx` on top of `surface.image`
    /// while preserving native window shadows, anti-aliased rounded corners, and source color space.
    public static func render(
        surface: CaptureSurface,
        items: [AnnotationItem],
        backingScale: CGFloat? = nil
    ) throws -> CGImage {
        let baseImage = surface.image
        let width = baseImage.width
        let height = baseImage.height
        guard width > 0, height > 0 else {
            throw RenderError.invalidCanvas
        }
        guard !items.isEmpty else {
            return baseImage
        }

        let colorSpace: CGColorSpace = {
            if let cs = baseImage.colorSpace, cs.model == .rgb {
                return cs
            }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }()

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: Self.rgbaBitmapInfo
        ) else {
            throw RenderError.contextCreationFailed
        }

        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.clear(fullRect)
        ctx.draw(baseImage, in: fullRect)

        // Extract body-only crop for mosaic sampling so normalized [0,1] maps strictly to body pixels (never shadow!).
        let bodyRectTopLeft = surface.contentRectPx.standardized.intersection(fullRect)
        guard !bodyRectTopLeft.isNull && !bodyRectTopLeft.isEmpty else {
            throw RenderError.invalidCanvas
        }
        let bodySourceImage: CGImage
        if bodyRectTopLeft == fullRect {
            bodySourceImage = baseImage
        } else {
            guard let croppedBody = baseImage.cropping(to: bodyRectTopLeft) else {
                throw RenderError.invalidCanvas
            }
            bodySourceImage = croppedBody
        }

        let effectiveScale = max(1.0, backingScale ?? surface.actualBodyPixelsPerPoint)
        let bodyQuartzOrigin = surface.quartzContentOriginPx
        let bodyQuartzRect = CGRect(origin: bodyQuartzOrigin, size: bodyRectTopLeft.size)

        // Preserve original alpha silhouette for window surfaces so rounded corners & shadow stay pixel-identical!
        ctx.saveGState()
        if surface.kind.isWindow, let alphaMask = makeAlphaClipMask(from: baseImage) {
            ctx.clip(to: fullRect, mask: alphaMask)
        }
        ctx.clip(to: bodyQuartzRect)

        // Draw non-redaction vector strokes FIRST, then ALL redactions (mosaic/solid) LAST
        // so redactions always cover underlying pixels and later mosaics cannot uncover earlier solid redactions.
        let nonRedactions = items.enumerated().filter { !$0.element.isRedaction }
        let redactions = items.enumerated().filter { $0.element.isRedaction }

        for (_, item) in nonRedactions {
            try drawStrict(
                item: item,
                index: -1,
                in: ctx,
                canvasSize: bodyRectTopLeft.size,
                origin: bodyQuartzOrigin,
                scale: effectiveScale,
                bodySourceImage: bodySourceImage,
                colorSpace: colorSpace
            )
        }

        // Snapshot current rendered body before mosaics so mosaics never sample raw pixels under an earlier solid redaction.
        var currentBodySnapshot: CGImage = bodySourceImage
        for (idx, item) in redactions {
            if case .mosaic = item.kind, let intermediate = ctx.makeImage() {
                if bodyRectTopLeft == fullRect {
                    currentBodySnapshot = intermediate
                } else if let cropped = intermediate.cropping(to: bodyRectTopLeft) {
                    currentBodySnapshot = cropped
                }
            }
            try drawStrict(
                item: item,
                index: idx,
                in: ctx,
                canvasSize: bodyRectTopLeft.size,
                origin: bodyQuartzOrigin,
                scale: effectiveScale,
                bodySourceImage: currentBodySnapshot,
                colorSpace: colorSpace
            )
        }

        ctx.restoreGState()

        guard let output = ctx.makeImage() else {
            throw RenderError.outputImageCreationFailed
        }
        return output
    }

    /// Live preview drawing helper for AppKit `NSView` (unflipped bottom-left origin).
    public static func drawPreview(
        item: AnnotationItem,
        in ctx: CGContext,
        canvasSize: CGSize,
        origin: CGPoint = .zero,
        scale: CGFloat,
        bodySourceImage: CGImage?
    ) {
        let colorSpace = bodySourceImage?.colorSpace
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        _ = try? drawStrict(
            item: item,
            index: 0,
            in: ctx,
            canvasSize: canvasSize,
            origin: origin,
            scale: scale,
            bodySourceImage: bodySourceImage,
            colorSpace: colorSpace,
            allowPreviewFallback: true
        )
    }

    // MARK: - Internal Drawing Core

    private static func drawStrict(
        item: AnnotationItem,
        index: Int,
        in ctx: CGContext,
        canvasSize: CGSize,
        origin: CGPoint,
        scale: CGFloat,
        bodySourceImage: CGImage?,
        colorSpace: CGColorSpace,
        allowPreviewFallback: Bool = false
    ) throws {
        guard canvasSize.width > 0, canvasSize.height > 0 else {
            if item.isRedaction && !allowPreviewFallback { throw RenderError.redactionFailed(index: index) }
            return
        }

        func mapPoint(_ normalized: CGPoint) -> CGPoint {
            CGPoint(
                x: origin.x + normalized.x * canvasSize.width,
                y: origin.y + (1.0 - normalized.y) * canvasSize.height
            )
        }

        func mapRect(_ normalized: CGRect) -> CGRect {
            let std = normalized.standardized
            return CGRect(
                x: origin.x + std.minX * canvasSize.width,
                y: origin.y + (1.0 - std.maxY) * canvasSize.height,
                width: std.width * canvasSize.width,
                height: std.height * canvasSize.height
            )
        }

        /// Outward integer-aligned rectangle inside `ctx` so redaction edges never leave a 1px subpixel leak.
        func mapOutwardAlignedRect(_ normalized: CGRect) -> CGRect {
            let raw = mapRect(normalized)
            let minX = floor(raw.minX)
            let minY = floor(raw.minY)
            let maxX = ceil(raw.maxX)
            let maxY = ceil(raw.maxY)
            return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
        }

        let lineWidth = max(1.0, item.strokeWidthPoints * scale)

        ctx.saveGState()
        defer { ctx.restoreGState() }

        switch item.kind {
        case .rectangle(let normRect):
            let rect = mapRect(normRect)
            guard rect.width >= 1.5 * scale, rect.height >= 1.5 * scale else { return }
            let cornerRadius = min(4.0 * scale, min(rect.width, rect.height) * 0.25)
            let path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
            ctx.addPath(path)
            ctx.setStrokeColor(item.color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.setLineJoin(.round)
            ctx.strokePath()

        case .arrow(let normStart, let normEnd):
            let start = mapPoint(normStart)
            let end = mapPoint(normEnd)
            let dx = end.x - start.x
            let dy = end.y - start.y
            let length = hypot(dx, dy)
            // Unified logical threshold: reject arrows shorter than 5 logical points so shaft never covers head
            guard length >= 5.0 * scale else { return }

            let ux = dx / length
            let uy = dy / length
            let px = -uy
            let py = ux

            let headLength = min(length * 0.45, max(12.0 * scale, lineWidth * 4.4))
            let headHalfWidth = headLength * 0.48
            let shaftWidth = min(lineWidth, max(1.0, length * 0.14))
            let shaftEnd = CGPoint(x: end.x - ux * (headLength * 0.72), y: end.y - uy * (headLength * 0.72))

            ctx.setStrokeColor(item.color.cgColor)
            ctx.setFillColor(item.color.cgColor)
            ctx.setLineWidth(shaftWidth)
            ctx.setLineCap(.round)

            if hypot(shaftEnd.x - start.x, shaftEnd.y - start.y) >= 1.0 {
                ctx.beginPath()
                ctx.move(to: start)
                ctx.addLine(to: shaftEnd)
                ctx.strokePath()
            }

            let leftWing = CGPoint(
                x: end.x - ux * headLength + px * headHalfWidth,
                y: end.y - uy * headLength + py * headHalfWidth
            )
            let rightWing = CGPoint(
                x: end.x - ux * headLength - px * headHalfWidth,
                y: end.y - uy * headLength - py * headHalfWidth
            )
            let notch = CGPoint(
                x: end.x - ux * (headLength * 0.78),
                y: end.y - uy * (headLength * 0.78)
            )

            ctx.beginPath()
            ctx.move(to: end)
            ctx.addLine(to: leftWing)
            ctx.addLine(to: notch)
            ctx.addLine(to: rightWing)
            ctx.closePath()
            ctx.fillPath()

        case .freehand(let normPoints):
            guard normPoints.count >= 2 else { return }
            let pts = normPoints.map(mapPoint)
            ctx.setStrokeColor(item.color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            ctx.beginPath()
            ctx.move(to: pts[0])
            if pts.count == 2 {
                ctx.addLine(to: pts[1])
            } else {
                for i in 1..<(pts.count - 1) {
                    let mid = CGPoint(x: (pts[i].x + pts[i + 1].x) * 0.5, y: (pts[i].y + pts[i + 1].y) * 0.5)
                    ctx.addQuadCurve(to: mid, control: pts[i])
                }
                if let last = pts.last {
                    ctx.addLine(to: last)
                }
            }
            ctx.strokePath()

        case .redaction(let normRect):
            let clampedNorm = normRect.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !clampedNorm.isNull && !clampedNorm.isEmpty else {
                if !allowPreviewFallback { throw RenderError.redactionFailed(index: index) }
                return
            }
            let targetRect = mapOutwardAlignedRect(clampedNorm)
            guard targetRect.width >= 1, targetRect.height >= 1 else {
                if !allowPreviewFallback { throw RenderError.redactionFailed(index: index) }
                return
            }
            ctx.setBlendMode(.copy)
            ctx.setFillColor(item.color.opaqueCGColor)
            ctx.fill(targetRect)

        case .mosaic(let normRect, let blockSizePoints):
            let clampedNorm = normRect.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !clampedNorm.isNull && !clampedNorm.isEmpty else {
                if !allowPreviewFallback { throw RenderError.redactionFailed(index: index) }
                return
            }
            let targetRect = mapOutwardAlignedRect(clampedNorm)
            guard targetRect.width >= 1, targetRect.height >= 1 else {
                if !allowPreviewFallback { throw RenderError.redactionFailed(index: index) }
                return
            }

            guard let source = bodySourceImage else {
                if allowPreviewFallback {
                    ctx.setFillColor(CGColor(srgbRed: 0.18, green: 0.20, blue: 0.24, alpha: 1.0))
                    ctx.fill(targetRect)
                    return
                }
                throw RenderError.redactionFailed(index: index)
            }

            let sourceScale = max(1.0, CGFloat(source.width) / max(1.0, canvasSize.width / scale))
            let blockPx = max(6.0, blockSizePoints * sourceScale)
            guard let pixelated = makePixelatedCrop(
                from: source,
                normalizedTopLeftRect: clampedNorm,
                blockSizePixels: blockPx,
                colorSpace: colorSpace
            ) else {
                if allowPreviewFallback {
                    ctx.setFillColor(CGColor(srgbRed: 0.18, green: 0.20, blue: 0.24, alpha: 1.0))
                    ctx.fill(targetRect)
                    return
                }
                throw RenderError.redactionFailed(index: index)
            }

            ctx.clip(to: targetRect)
            ctx.interpolationQuality = .none
            ctx.draw(pixelated, in: targetRect)
        }
    }

    private static func makePixelatedCrop(
        from image: CGImage,
        normalizedTopLeftRect norm: CGRect,
        blockSizePixels: CGFloat,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        guard imgW >= 1, imgH >= 1 else { return nil }

        let cropX = max(0, min(imgW - 1, floor(norm.minX * imgW)))
        let cropY = max(0, min(imgH - 1, floor(norm.minY * imgH)))
        let cropMaxX = max(cropX + 1, min(imgW, ceil(norm.maxX * imgW)))
        let cropMaxY = max(cropY + 1, min(imgH, ceil(norm.maxY * imgH)))
        let cropRect = CGRect(x: cropX, y: cropY, width: cropMaxX - cropX, height: cropMaxY - cropY)

        guard let cropped = image.cropping(to: cropRect) else { return nil }

        let block = max(6.0, blockSizePixels)
        let smallW = max(1, Int((cropRect.width / block).rounded()))
        let smallH = max(1, Int((cropRect.height / block).rounded()))

        guard let smallCtx = CGContext(
            data: nil,
            width: smallW,
            height: smallH,
            bitsPerComponent: 8,
            bytesPerRow: smallW * 4,
            space: colorSpace,
            bitmapInfo: Self.rgbaBitmapInfo
        ) else {
            return nil
        }

        smallCtx.interpolationQuality = .medium
        smallCtx.draw(cropped, in: CGRect(x: 0, y: 0, width: smallW, height: smallH))
        return smallCtx.makeImage()
    }

    /// Extracts the exact 8-bit alpha channel of `image` as an alpha-only `CGImage` for `CGContext.clip(to:mask:)`.
    private static func makeAlphaClipMask(from image: CGImage) -> CGImage? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        guard let alphaCtx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
        ) else {
            return nil
        }
        alphaCtx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        alphaCtx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return alphaCtx.makeImage()
    }
}
