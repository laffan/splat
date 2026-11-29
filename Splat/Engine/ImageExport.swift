// ImageExport.swift
//
// Encodes a composited canvas read back from the GPU. JPEG keeps the paper.
// The transparent PNG comes from a composite on flat white whose alpha says
// how much paint and pencil hide the paper; transparent glazes (ink) are
// recovered from their colour against white.

import Foundation
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#endif

enum ImageExport {

    /// In place, RGBA8 (sRGB) rendered over white, alpha = paper hidden ->
    /// premultiplied RGBA that looks the same over white. The alpha is the
    /// least that reproduces the colour (1 - darkest channel), raised to
    /// the covered share so that white paint stays opaque.
    static func whiteToAlpha(_ px: UnsafeMutablePointer<UInt8>, count: Int) {
        for i in 0..<count {
            let o = i * 4
            let r = Int(px[o]), g = Int(px[o + 1]), b = Int(px[o + 2])
            let a = max(Int(px[o + 3]), 255 - min(r, min(g, b)))
            let lift = 255 - a
            px[o] = UInt8(max(r - lift, 0))
            px[o + 1] = UInt8(max(g - lift, 0))
            px[o + 2] = UInt8(max(b - lift, 0))
            px[o + 3] = UInt8(a)
        }
    }

    /// PNG (transparent) or JPEG data, or nil where ImageIO is unavailable.
    static func encode(_ bytes: UnsafeMutableRawPointer, width: Int, height: Int, transparent: Bool) -> Data? {
        let px = bytes.assumingMemoryBound(to: UInt8.self)
        if transparent { whiteToAlpha(px, count: width * height) }
        #if canImport(ImageIO)
        let rowBytes = width * 4
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes: bytes, count: rowBytes * height) as CFData) else {
            return nil
        }
        let alpha: CGImageAlphaInfo = transparent ? .premultipliedLast : .noneSkipLast
        guard let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: rowBytes, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else { return nil }
        let out = NSMutableData()
        let type = (transparent ? UTType.png : UTType.jpeg).identifier as CFString
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, type, 1, nil) else { return nil }
        let options: [CFString: Any] = transparent ? [:] : [kCGImageDestinationLossyCompressionQuality: 0.92]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
        #else
        return nil
        #endif
    }
}
