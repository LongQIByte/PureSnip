import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Export image format (PNG lossless default, optional high-quality JPEG with white matte).
public enum ExportFormat: String, Codable, CaseIterable, Sendable {
    case png
    case jpeg

    public var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        }
    }

    public var utTypeIdentifier: CFString {
        switch self {
        case .png: return UTType.png.identifier as CFString
        case .jpeg: return UTType.jpeg.identifier as CFString
        }
    }
}

/// Prepared off-MainActor pasteboard payload ready for single atomic MainActor write.
public struct PreparedPasteboardPayload: Sendable {
    public let pngData: Data
    public let tiffData: Data?
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let logicalSize: CGSize
}

/// Zero-watermark image encoder, exclusive atomic file saver, and validated macOS pasteboard writer.
public enum ImageExporter {
    /// Maximum uncompressed pixel count (~16M px = ~64 MiB RGBA) for including a secondary TIFF copy on the pasteboard.
    public static let maxPixelsForPasteboardTIFF = 16_777_216

    public enum ExportError: Error, LocalizedError {
        case encodingFailed
        case directoryUnavailable(String)
        case exclusivePublishFailed(String, Int32)
        case writeFailed(String, Error)

        public var errorDescription: String? {
            switch self {
            case .encodingFailed:
                return "图像编码失败"
            case .directoryUnavailable(let name):
                return "保存目录不可用或无写入权限（\(name)），请重新选择目录"
            case .exclusivePublishFailed(let name, let code):
                return "无法安全写入文件 \(name)（错误码 \(code)）"
            case .writeFailed(let name, let underlying):
                return "无法保存 \(name)：\(underlying.localizedDescription)"
            }
        }
    }

    /// Generates a deterministic timestamped filename (`PureSnip_YYYYMMDD_HHmmss.png` or `PureSnip_Long_...`).
    public static func defaultFileName(
        isLongScreenshot: Bool,
        format: ExportFormat = .png,
        date: Date = Date()
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = formatter.string(from: date)
        let prefix = isLongScreenshot ? "PureSnip_Long" : "PureSnip"
        return "\(prefix)_\(stamp).\(format.fileExtension)"
    }

    /// Flattens images with alpha onto an explicit white matte prior to JPEG encoding while preserving color space.
    public static func flattenOnWhiteIfNeeded(_ image: CGImage) -> CGImage? {
        let alphaInfo = image.alphaInfo
        let hasAlpha = (alphaInfo != .none && alphaInfo != .noneSkipFirst && alphaInfo != .noneSkipLast)
        guard hasAlpha else { return image }

        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        let colorSpace: CGColorSpace = {
            if let cs = image.colorSpace, cs.model == .rgb { return cs }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }()
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1, 1, 1, 1]) ?? CGColor(gray: 1, alpha: 1))
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage()
    }

    /// Builds ImageIO properties carrying Retina DPI (`pHYs` for PNG) and JPEG quality.
    private static func imageProperties(
        format: ExportFormat,
        backingScaleFactor: CGFloat,
        preserveRetinaDPI: Bool,
        jpegQuality: CGFloat
    ) -> [CFString: Any] {
        let safeScale = backingScaleFactor.isFinite ? max(1.0, backingScaleFactor) : 1.0
        let effectiveScale = preserveRetinaDPI ? safeScale : 1.0
        let dpi = 72.0 * Double(effectiveScale)

        var properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]

        switch format {
        case .png:
            let pixelsPerMeter = Int((dpi / 0.0254).rounded())
            properties[kCGImagePropertyPNGDictionary] = [
                kCGImagePropertyPNGXPixelsPerMeter: pixelsPerMeter,
                kCGImagePropertyPNGYPixelsPerMeter: pixelsPerMeter
            ]
        case .jpeg:
            let q = jpegQuality.isFinite ? max(0.1, min(1.0, jpegQuality)) : 0.92
            properties[kCGImageDestinationLossyCompressionQuality] = q
        }
        return properties
    }

    /// Encodes `image` to lossless PNG or white-matted JPEG data while preserving source color space (e.g. Display P3).
    public static func encode(
        image: CGImage,
        format: ExportFormat = .png,
        backingScaleFactor: CGFloat = 2.0,
        preserveRetinaDPI: Bool = true,
        jpegQuality: CGFloat = 0.92
    ) throws -> Data {
        let imageToEncode: CGImage
        if format == .jpeg {
            guard let flattened = flattenOnWhiteIfNeeded(image) else {
                throw ExportError.encodingFailed
            }
            imageToEncode = flattened
        } else {
            imageToEncode = image
        }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            format.utTypeIdentifier,
            1,
            nil
        ) else {
            throw ExportError.encodingFailed
        }

        let properties = imageProperties(
            format: format,
            backingScaleFactor: backingScaleFactor,
            preserveRetinaDPI: preserveRetinaDPI,
            jpegQuality: jpegQuality
        )
        CGImageDestinationAddImage(destination, imageToEncode, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ExportError.encodingFailed
        }
        return data as Data
    }

    /// Encodes `image` directly to a temporary file inside `directory` and atomically publishes it
    /// using Darwin `renameatx_np(..., RENAME_EXCL)` so concurrent same-second saves NEVER overwrite each other.
    ///
    /// - Parameter createDirectoryIfMissing: Defaults to `false` so unmounted external volumes or deleted
    ///   user directories fail cleanly instead of silently recreating phantom folders.
    @discardableResult
    public static func save(
        image: CGImage,
        toDirectory directory: URL,
        isLongScreenshot: Bool,
        format: ExportFormat = .png,
        backingScaleFactor: CGFloat = 2.0,
        preserveRetinaDPI: Bool = true,
        jpegQuality: CGFloat = 0.92,
        date: Date = Date(),
        createDirectoryIfMissing: Bool = false
    ) throws -> URL {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: directory.path, isDirectory: &isDir)

        if !exists {
            if createDirectoryIfMissing {
                do {
                    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                } catch {
                    throw ExportError.directoryUnavailable(directory.lastPathComponent)
                }
            } else {
                throw ExportError.directoryUnavailable(directory.lastPathComponent)
            }
        } else if !isDir.boolValue {
            throw ExportError.directoryUnavailable(directory.lastPathComponent)
        }

        guard fm.isWritableFile(atPath: directory.path) else {
            throw ExportError.directoryUnavailable(directory.lastPathComponent)
        }

        let imageToEncode: CGImage
        if format == .jpeg {
            guard let flattened = flattenOnWhiteIfNeeded(image) else {
                throw ExportError.encodingFailed
            }
            imageToEncode = flattened
        } else {
            imageToEncode = image
        }

        // Write directly to a hidden temp file in the SAME directory (zero double-buffer Data copy for huge PNGs).
        let tempName = ".PureSnip_tmp_\(UUID().uuidString).\(format.fileExtension)"
        let tempURL = directory.appendingPathComponent(tempName)
        var tempRemoved = false
        defer {
            if !tempRemoved {
                try? fm.removeItem(at: tempURL)
            }
        }

        guard let destination = CGImageDestinationCreateWithURL(
            tempURL as CFURL,
            format.utTypeIdentifier,
            1,
            nil
        ) else {
            throw ExportError.encodingFailed
        }

        let properties = imageProperties(
            format: format,
            backingScaleFactor: backingScaleFactor,
            preserveRetinaDPI: preserveRetinaDPI,
            jpegQuality: jpegQuality
        )
        CGImageDestinationAddImage(destination, imageToEncode, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ExportError.encodingFailed
        }

        // Atomic exclusive publish loop: NEVER overwrites an existing file even under 12-way concurrency!
        let baseName = defaultFileName(isLongScreenshot: isLongScreenshot, format: format, date: date)
        let ext = format.fileExtension
        let stem = String(baseName.dropLast(ext.count + 1))

        for attempt in 0..<10_000 {
            let fileName = (attempt == 0) ? baseName : "\(stem)_\(attempt).\(ext)"
            let candidateURL = directory.appendingPathComponent(fileName)

            let rc = tempURL.path.withCString { srcPtr in
                candidateURL.path.withCString { dstPtr in
                    renameatx_np(AT_FDCWD, srcPtr, AT_FDCWD, dstPtr, UInt32(RENAME_EXCL))
                }
            }
            if rc == 0 {
                tempRemoved = true
                return candidateURL
            }
            let err = errno
            if err == EEXIST {
                continue
            }
            throw ExportError.exclusivePublishFailed(fileName, err)
        }

        throw ExportError.exclusivePublishFailed(baseName, EEXIST)
    }

    /// Prepares PNG (and budget-guarded TIFF) pasteboard bytes completely off the MainActor.
    public static func preparePasteboardPayload(
        image: CGImage,
        backingScaleFactor: CGFloat = 2.0,
        preserveRetinaDPI: Bool = true
    ) throws -> PreparedPasteboardPayload {
        let pngData = try encode(
            image: image,
            format: .png,
            backingScaleFactor: backingScaleFactor,
            preserveRetinaDPI: preserveRetinaDPI
        )

        let safeScale = backingScaleFactor.isFinite ? max(1.0, backingScaleFactor) : 1.0
        let effectiveScale = preserveRetinaDPI ? safeScale : 1.0
        let logicalSize = CGSize(
            width: CGFloat(image.width) / effectiveScale,
            height: CGFloat(image.height) / effectiveScale
        )

        // Include TIFF representation only within memory budget so huge 40k long captures never stall RAM.
        var tiffData: Data? = nil
        let (pixelCount, overflow) = image.width.multipliedReportingOverflow(by: image.height)
        if !overflow && pixelCount > 0 && pixelCount <= maxPixelsForPasteboardTIFF {
            let tiffMutable = NSMutableData()
            if let tiffDest = CGImageDestinationCreateWithData(
                tiffMutable,
                UTType.tiff.identifier as CFString,
                1,
                nil
            ) {
                let dpi = 72.0 * Double(effectiveScale)
                let tiffProps: [CFString: Any] = [
                    kCGImagePropertyDPIWidth: dpi,
                    kCGImagePropertyDPIHeight: dpi
                ]
                CGImageDestinationAddImage(tiffDest, image, tiffProps as CFDictionary)
                if CGImageDestinationFinalize(tiffDest) {
                    tiffData = tiffMutable as Data
                }
            }
        }

        return PreparedPasteboardPayload(
            pngData: pngData,
            tiffData: tiffData,
            pixelWidth: image.width,
            pixelHeight: image.height,
            logicalSize: logicalSize
        )
    }

    /// Validates item representations BEFORE clearing the pasteboard, then performs a single atomic write on MainActor.
    @MainActor
    @discardableResult
    public static func writeToPasteboard(
        _ payload: PreparedPasteboardPayload,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        let item = NSPasteboardItem()
        guard item.setData(payload.pngData, forType: .png) else {
            return false
        }
        if let tiff = payload.tiffData {
            _ = item.setData(tiff, forType: .tiff)
        }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    /// Convenience synchronous wrapper preparing and writing to `pasteboard`.
    @MainActor
    @discardableResult
    public static func copyToPasteboard(
        image: CGImage,
        backingScaleFactor: CGFloat = 2.0,
        preserveRetinaDPI: Bool = true,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard let payload = try? preparePasteboardPayload(
            image: image,
            backingScaleFactor: backingScaleFactor,
            preserveRetinaDPI: preserveRetinaDPI
        ) else {
            return false
        }
        return writeToPasteboard(payload, pasteboard: pasteboard)
    }
}
