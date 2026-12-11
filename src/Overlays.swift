// Culling aids for the loupe: the camera settings line (I), focus peaking (F) and clipping (J).
// Both overlays are computed on a background thread from the image the loupe already shows, at most a few
// thousand pixels on the long edge, and drawn as a layer on top of the photo that turns and zooms with it.
import Foundation
import ImageIO
import CoreGraphics

enum CameraInfo {
    /// "1/160 s  ·  f/1.4  ·  ISO 800  ·  35 mm  ·  FE 35mm F1.4 GM" from the file's EXIF (header only).
    static func summary(_ url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let aux = props[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        var parts: [String] = []
        if let t = exif[kCGImagePropertyExifExposureTime] as? Double, t > 0 {
            parts.append(t >= 0.4 ? String(format: "%g s", (t * 10).rounded() / 10) : "1/\(Int((1 / t).rounded())) s")
        }
        if let f = exif[kCGImagePropertyExifFNumber] as? Double, f > 0 {
            parts.append(String(format: "f/%g", (f * 10).rounded() / 10))
        }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first, iso > 0 { parts.append("ISO \(iso)") }
        if let ev = exif[kCGImagePropertyExifExposureBiasValue] as? Double, abs(ev) >= 0.05 {
            parts.append(String(format: "%+.1f EV", ev))
        }
        if let fl = exif[kCGImagePropertyExifFocalLength] as? Double, fl > 0 { parts.append("\(Int(fl.rounded())) mm") }
        let lens = (exif[kCGImagePropertyExifLensModel] as? String) ?? (aux[kCGImagePropertyExifAuxLensModel] as? String)
        if let l = lens?.trimmingCharacters(in: .whitespaces), !l.isEmpty { parts.append(l) }
        return parts.isEmpty ? nil : parts.joined(separator: "  ·  ")
    }
}

enum Overlays {
    /// A transparent image the size of `image` (scaled to `maxEdge`): sharp edges in green, clipped
    /// highlights in red and crushed shadows in blue. nil when there is nothing to draw.
    static func make(_ image: CGImage, peaking: Bool, clipping: Bool, maxEdge: Int, stale: () -> Bool) -> CGImage? {
        guard peaking || clipping, image.width > 0, image.height > 0 else { return nil }
        let scale = min(1.0, Double(maxEdge) / Double(max(image.width, image.height)))
        let w = max(1, Int(Double(image.width) * scale)), h = max(1, Int(Double(image.height) * scale))
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let src = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let dst = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        src.interpolationQuality = .medium
        src.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        if stale() { return nil }
        guard let sp = src.data?.assumingMemoryBound(to: UInt8.self),
              let dp = dst.data?.assumingMemoryBound(to: UInt8.self) else { return nil }

        // luminance once, for the edge filter
        var luma = [Int32](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let p = i * 4
            luma[i] = (Int32(sp[p]) * 54 + Int32(sp[p + 1]) * 183 + Int32(sp[p + 2]) * 19) >> 8
        }

        var any = false
        if peaking, w > 2, h > 2 {
            // Sobel magnitude; the threshold adapts to the photo (top ~2.5% of edges, never below a floor),
            // so a soft frame shows almost nothing and a sharp one lights up where the focus is.
            var mag = [Int32](repeating: 0, count: w * h)
            var hist = [Int](repeating: 0, count: 1024)
            luma.withUnsafeBufferPointer { l in
                for y in 1..<(h - 1) {
                    let r0 = (y - 1) * w, r1 = y * w, r2 = (y + 1) * w
                    for x in 1..<(w - 1) {
                        let gx = (l[r0 + x + 1] + 2 * l[r1 + x + 1] + l[r2 + x + 1]) - (l[r0 + x - 1] + 2 * l[r1 + x - 1] + l[r2 + x - 1])
                        let gy = (l[r2 + x - 1] + 2 * l[r2 + x] + l[r2 + x + 1]) - (l[r0 + x - 1] + 2 * l[r0 + x] + l[r0 + x + 1])
                        let m = abs(gx) + abs(gy)
                        mag[r1 + x] = m
                        hist[Int(min(m, 1023))] += 1
                    }
                }
            }
            if stale() { return nil }
            let total = (w - 2) * (h - 2)
            var acc = 0, threshold: Int32 = 1023
            for v in stride(from: 1023, through: 0, by: -1) {
                acc += hist[v]
                if Double(acc) >= Double(total) * 0.025 { threshold = Int32(v); break }
            }
            threshold = max(threshold, 140)
            for i in 0..<(w * h) where mag[i] >= threshold {
                let p = i * 4
                dp[p] = 48; dp[p + 1] = 255; dp[p + 2] = 120; dp[p + 3] = 255
                any = true
            }
        }
        if clipping {
            // Highlights: blown to white (bright and at least two channels at the top), not merely one saturated
            // colour channel, which every red or blue stage light would trip. Shadows: pure black.
            for i in 0..<(w * h) {
                let p = i * 4
                let r = Int(sp[p]), g = Int(sp[p + 1]), b = Int(sp[p + 2])
                let top = (r >= 251 ? 1 : 0) + (g >= 251 ? 1 : 0) + (b >= 251 ? 1 : 0)
                if top >= 2 && luma[i] >= 236 {
                    dp[p] = 255; dp[p + 1] = 48; dp[p + 2] = 48; dp[p + 3] = 255; any = true
                } else if r <= 1 && g <= 1 && b <= 1 {
                    dp[p] = 40; dp[p + 1] = 110; dp[p + 2] = 255; dp[p + 3] = 255; any = true
                }
            }
        }
        return any ? dst.makeImage() : nil
    }
}
