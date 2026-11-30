import CoreGraphics
import Foundation
import ImageIO

enum ImageError: Error, CustomStringConvertible, LocalizedError {
    case cannotOpen(String)
    case cannotDecode(String)
    case frameOutOfRange(Int, Int)

    var errorDescription: String? { description }

    var description: String {
        switch self {
        case .cannotOpen(let p): return "cannot open image: \(p)"
        case .cannotDecode(let p): return "cannot decode image: \(p)"
        case .frameOutOfRange(let f, let n): return "frame \(f) out of range (image has \(n) frames)"
        }
    }
}

enum ImageTools {
    /// Decode one frame and apply its EXIF orientation so the resulting bitmap
    /// is upright and right-way-round.
    static func loadOrientedImage(path: String, frame: Int = 0) throws -> CGImage {
        let url = URL(fileURLWithPath: path)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw ImageError.cannotOpen(path)
        }
        let count = CGImageSourceGetCount(src)
        guard frame >= 0 && frame < max(count, 1) else {
            throw ImageError.frameOutOfRange(frame, count)
        }
        guard let image = CGImageSourceCreateImageAtIndex(src, frame, nil) else {
            throw ImageError.cannotDecode(path)
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, frame, nil) as? [CFString: Any]
        let rawOrientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
        return orient(image, orientation: rawOrientation)
    }

    /// Transform a bitmap according to an EXIF `Orientation` tag (1–8).
    static func orient(_ image: CGImage, orientation: UInt32) -> CGImage {
        guard (2...8).contains(orientation) else { return image }
        let w = image.width, h = image.height
        let swapped = (5...8).contains(orientation)
        let outW = swapped ? h : w
        let outH = swapped ? w : h
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8,
                                  bytesPerRow: outW * 4, space: colorSpace, bitmapInfo: info) else {
            return image
        }
        switch orientation {
        case 2:
            ctx.translateBy(x: CGFloat(w), y: 0)
            ctx.scaleBy(x: -1, y: 1)
        case 3:
            ctx.translateBy(x: CGFloat(w), y: CGFloat(h))
            ctx.rotate(by: .pi)
        case 4:
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)
        case 5:
            ctx.translateBy(x: CGFloat(h), y: CGFloat(w))
            ctx.rotate(by: -.pi / 2)
            ctx.scaleBy(x: 1, y: -1)
        case 6:
            ctx.translateBy(x: 0, y: CGFloat(w))
            ctx.rotate(by: -.pi / 2)
        case 7:
            ctx.rotate(by: .pi / 2)
            ctx.scaleBy(x: 1, y: -1)
        case 8:
            ctx.translateBy(x: CGFloat(h), y: 0)
            ctx.rotate(by: .pi / 2)
        default:
            break
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    /// Crop around the centre to match the target aspect ratio without stretching.
    static func aspectFillCrop(_ image: CGImage, targetWidth: Int, targetHeight: Int) -> CGImage {
        guard targetWidth > 0, targetHeight > 0, image.width > 0, image.height > 0 else { return image }
        let sw = Double(image.width), sh = Double(image.height)
        let srcAspect = sw / sh
        let targetAspect = Double(targetWidth) / Double(targetHeight)
        if abs(srcAspect - targetAspect) < 1e-6 { return image }
        let cropRect: CGRect
        if srcAspect > targetAspect {
            let cw = max(1, min(sw, (sh * targetAspect).rounded()))
            cropRect = CGRect(x: ((sw - cw) / 2).rounded(.down), y: 0, width: cw, height: sh)
        } else {
            let ch = max(1, min(sh, (sw / targetAspect).rounded()))
            cropRect = CGRect(x: 0, y: ((sh - ch) / 2).rounded(.down), width: sw, height: ch)
        }
        return image.cropping(to: cropRect) ?? image
    }

    /// Convert an image file (PNG/JPEG/GIF/HEIC, any size) to RGB565 little-endian
    /// bytes at the target size, centre-cropped with EXIF orientation applied.
    static func rgb565(path: String, width: Int, height: Int, frame: Int = 0) throws -> [UInt8] {
        let image = try loadOrientedImage(path: path, frame: frame)
        return try rgb565(image: image, width: width, height: height)
    }

    static func rgb565(image: CGImage, width: Int, height: Int) throws -> [UInt8] {
        let cropped = aspectFillCrop(image, targetWidth: width, targetHeight: height)
        let bytesPerRow = width * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * height)
        // sRGB, not the Mac screen's profile (Display P3 would shift colours).
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ok: Bool = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress,
                                      width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                      space: colorSpace, bitmapInfo: info) else { return false }
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0, 0, 0, 1])!)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.interpolationQuality = .high
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { throw ImageError.cannotDecode("bitmap context") }

        var out = [UInt8](repeating: 0, count: width * height * 2)
        var o = 0
        var i = 0
        while i < rgba.count {
            let r = UInt16(rgba[i])
            let g = UInt16(rgba[i + 1])
            let b = UInt16(rgba[i + 2])
            let hi = UInt8((r & 0xF8) | (g >> 5))
            let lo = UInt8(((g << 3) & 0xE0) | (b >> 3))
            out[o] = lo
            out[o + 1] = hi
            o += 2
            i += 4
        }
        return out
    }

    static var imageExtensions: Set<String> { ["png", "jpg", "jpeg", "gif", "bmp", "tiff", "heic", "webp"] }
}
