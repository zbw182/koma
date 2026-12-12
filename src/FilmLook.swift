// GPU-accelerated film emulation and .cube 3D LUT engine (Core Image).
// Applies cleanly to both the Loupe live preview (L) and Camera JPEG exports without ever touching original RAWs.
import Foundation
import CoreImage
import CoreGraphics

enum FilmPreset: String, CaseIterable, Identifiable {
    case none = "none"
    case cinema90s = "cinema90s"
    case portra = "portra"
    case sumiBW = "sumiBW"
    case custom = "custom"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: return "Off"
        case .cinema90s: return "90s Cinema"
        case .portra: return "Portra"
        case .sumiBW: return "Sumi B&W"
        case .custom: return "Custom .cube"
        }
    }
}

struct FilmSettings: Equatable {
    var preset: FilmPreset
    var customCubePath: String
    /// 0.0 ... 1.0 (blend between original image and LUT output)
    var strength: Double
    /// 0.0 ... 1.0 (35mm luminance-weighted film grain)
    var grain: Double
    /// 0.0 ... 1.0 (soft warm highlight bloom / halation)
    var bloom: Double

    var isActive: Bool {
        if preset == .none { return grain > 0.005 || bloom > 0.005 }
        if preset == .custom && customCubePath.isEmpty { return grain > 0.005 || bloom > 0.005 }
        return strength > 0.005 || grain > 0.005 || bloom > 0.005
    }

    var cacheKey: String {
        let s = Int((strength * 100).rounded())
        let g = Int((grain * 100).rounded())
        let b = Int((bloom * 100).rounded())
        let p = preset == .custom ? customCubePath : preset.rawValue
        return "\(p)-\(s)-\(g)-\(b)"
    }
}

struct CubeLUT {
    let dimension: Int
    /// Float32 RGBA data in CIColorCube order (R fastest, then G, then B).
    let data: Data
}

enum FilmLook {
    private static let lock = NSLock()
    private static var builtinCache: [FilmPreset: CubeLUT] = [:]
    private static var customCache: [String: CubeLUT] = [:]
    /// Shared GPU-backed CIContext (thread-safe per Apple docs).
    private static let ciContext: CIContext = {
        let opts: [CIContextOption: Any] = [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            .cacheIntermediates: false,
        ]
        return CIContext(options: opts)
    }()

    // MARK: .cube parser (standard 3D LUT format from DaVinci Resolve, Photoshop, Lightroom, etc.)

    static func loadCube(path: String) -> CubeLUT? {
        guard !path.isEmpty else { return nil }
        lock.lock()
        if let cached = customCache[path] { lock.unlock(); return cached }
        lock.unlock()
        guard let text = (try? String(contentsOfFile: path, encoding: .utf8))
                ?? (try? String(contentsOfFile: path, encoding: .isoLatin1)) else { return nil }
        guard let lut = parseCube(text) else { return nil }
        lock.lock()
        if customCache.count > 16 { customCache.removeAll() }
        customCache[path] = lut
        lock.unlock()
        return lut
    }

    static func parseCube(_ text: String) -> CubeLUT? {
        var dim = 0
        var dMin: (Float, Float, Float) = (0, 0, 0)
        var dMax: (Float, Float, Float) = (1, 1, 1)
        var floats: [Float] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard !parts.isEmpty else { continue }
            switch parts[0] {
            case "TITLE", "LUT_1D_SIZE", "LUT_1D_INPUT_RANGE", "LUT_3D_INPUT_RANGE":
                continue
            case "LUT_3D_SIZE":
                if parts.count >= 2, let n = Int(parts[1]), n >= 2, n <= 65 {
                    dim = n
                    floats.reserveCapacity(n * n * n * 4)
                }
            case "DOMAIN_MIN":
                if parts.count >= 4, let a = Float(parts[1]), let b = Float(parts[2]), let c = Float(parts[3]) { dMin = (a, b, c) }
            case "DOMAIN_MAX":
                if parts.count >= 4, let a = Float(parts[1]), let b = Float(parts[2]), let c = Float(parts[3]) { dMax = (a, b, c) }
            default:
                if parts.count >= 3, let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) {
                    let nr = dMax.0 > dMin.0 ? (r - dMin.0) / (dMax.0 - dMin.0) : r
                    let ng = dMax.1 > dMin.1 ? (g - dMin.1) / (dMax.1 - dMin.1) : g
                    let nb = dMax.2 > dMin.2 ? (b - dMin.2) / (dMax.2 - dMin.2) : b
                    floats.append(max(0, min(1, nr)))
                    floats.append(max(0, min(1, ng)))
                    floats.append(max(0, min(1, nb)))
                    floats.append(1.0)
                }
            }
        }
        guard dim >= 2, floats.count == dim * dim * dim * 4 else { return nil }
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        return CubeLUT(dimension: dim, data: data)
    }

    // MARK: Built-in film 3D LUTs (33x33x33)

    static func lut(for settings: FilmSettings) -> CubeLUT? {
        switch settings.preset {
        case .none: return nil
        case .custom: return loadCube(path: settings.customCubePath)
        case .cinema90s, .portra, .sumiBW:
            lock.lock()
            if let c = builtinCache[settings.preset] { lock.unlock(); return c }
            lock.unlock()
            let built = buildBuiltinLUT(settings.preset)
            lock.lock()
            builtinCache[settings.preset] = built
            lock.unlock()
            return built
        }
    }

    private static func clamp01(_ x: Float) -> Float { max(0, min(1, x)) }

    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = clamp01((x - edge0) / (edge1 - edge0))
        return t * t * (3 - 2 * t)
    }

    /// RGB [0,1] -> HSV (h in 0..360, s in 0..1, v in 0..1).
    private static func rgbToHsv(_ r: Float, _ g: Float, _ b: Float) -> (h: Float, s: Float, v: Float) {
        let mx = max(r, max(g, b)), mn = min(r, min(g, b)), d = mx - mn
        var h: Float = 0
        if d > 1e-6 {
            if mx == r { h = 60 * (((g - b) / d).truncatingRemainder(dividingBy: 6)) }
            else if mx == g { h = 60 * (((b - r) / d) + 2) }
            else { h = 60 * (((r - g) / d) + 4) }
            if h < 0 { h += 360 }
        }
        return (h, mx > 1e-6 ? d / mx : 0, mx)
    }

    private static func hsvToRgb(_ h: Float, _ s: Float, _ v: Float) -> (Float, Float, Float) {
        let hh = ((h.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
        let c = v * s
        let x = c * (1 - abs((hh / 60).truncatingRemainder(dividingBy: 2) - 1))
        let m = v - c
        let (r1, g1, b1): (Float, Float, Float)
        switch hh {
        case 0..<60:    (r1, g1, b1) = (c, x, 0)
        case 60..<120:  (r1, g1, b1) = (x, c, 0)
        case 120..<180: (r1, g1, b1) = (0, c, x)
        case 180..<240: (r1, g1, b1) = (0, x, c)
        case 240..<300: (r1, g1, b1) = (x, 0, c)
        default:        (r1, g1, b1) = (c, 0, x)
        }
        return (r1 + m, g1 + m, b1 + m)
    }

    /// Smooth angular bell around `center` degrees with half-width `width`.
    private static func hueWeight(_ h: Float, center: Float, width: Float) -> Float {
        var d = abs(h - center)
        if d > 180 { d = 360 - d }
        if d >= width { return 0 }
        let t = 1 - d / width
        return t * t * (3 - 2 * t)
    }

    private static func buildBuiltinLUT(_ preset: FilmPreset) -> CubeLUT {
        let dim = 33
        var floats = [Float](repeating: 0, count: dim * dim * dim * 4)
        var idx = 0
        for bi in 0..<dim {
            let bIn = Float(bi) / Float(dim - 1)
            for gi in 0..<dim {
                let gIn = Float(gi) / Float(dim - 1)
                for ri in 0..<dim {
                    let rIn = Float(ri) / Float(dim - 1)
                    let (r, g, b): (Float, Float, Float)
                    switch preset {
                    case .cinema90s: (r, g, b) = evalCinema90s(rIn, gIn, bIn)
                    case .portra:    (r, g, b) = evalPortra(rIn, gIn, bIn)
                    case .sumiBW:    (r, g, b) = evalSumiBW(rIn, gIn, bIn)
                    default:         (r, g, b) = (rIn, gIn, bIn)
                    }
                    floats[idx] = clamp01(r)
                    floats[idx + 1] = clamp01(g)
                    floats[idx + 2] = clamp01(b)
                    floats[idx + 3] = 1.0
                    idx += 4
                }
            }
        }
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        return CubeLUT(dimension: dim, data: data)
    }

    /// 90s East Asian cinema look (Fuji Superia / Vision3 500T on 2383 print stock):
    /// Matte lifted black floor (~0.032), creamy warm-ivory rolled highlights (~0.91),
    /// subtle jade-teal neutral shadows, terracotta reds, slate blues and olive-peach skin.
    private static func evalCinema90s(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        // 1. Film S-curve with gentle midtone density, lifted matte toe & creamy shoulder roll-off
        func filmCurve(_ x: Float) -> Float {
            // Subtle midtone S-curve
            let s = x + 0.045 * sin(2 * Float.pi * x - Float.pi) * (1 - 0.35 * x)
            // Soft highlight compression above 0.68
            let hi = s > 0.68 ? 0.68 + (s - 0.68) * (0.72 - 0.14 * (s - 0.68)) : s
            // Matte black lift ~0.032, ceiling ~0.92
            return 0.032 + clamp01(hi) * 0.895
        }

        // Preserve chromaticity ratio while applying luminance film curve
        let y0 = 0.2126 * r0 + 0.7152 * g0 + 0.0722 * b0
        let y1 = filmCurve(y0)
        let ratio = y0 > 1e-4 ? (y1 / y0) : 1.0
        // Blend luminance-preserving curve with per-channel curve for authentic film dye roll-off
        var r = 0.55 * (r0 * ratio) + 0.45 * filmCurve(r0)
        var g = 0.55 * (g0 * ratio) + 0.45 * filmCurve(g0)
        var b = 0.55 * (b0 * ratio) + 0.45 * filmCurve(b0)

        // 2. Targeted hue / saturation calibration (terracotta reds, jade greens, slate blues, creamy skin)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let wRed = hueWeight(h, center: 2, width: 32)
        let wSkin = hueWeight(h, center: 28, width: 26)
        let wGreen = hueWeight(h, center: 125, width: 50)
        let wBlue = hueWeight(h, center: 222, width: 45)

        // Global restrained film saturation + extra compression on extreme digital chroma
        let satScale: Float = 0.84 - 0.14 * wRed - 0.22 * wBlue - 0.16 * wGreen - 0.08 * wSkin
        s = clamp01(s * satScale)
        // Subtle hue shifts: crimson -> warm brick/terracotta, harsh blue -> muted slate-teal, green -> deep jade
        h += 5.5 * wRed + 2.0 * wSkin - 8.0 * wBlue + 7.0 * wGreen
        // Deepen dense film reds & blues slightly for print density
        v = clamp01(v * (1.0 - 0.05 * wRed * s - 0.06 * wBlue * s))
        (r, g, b) = hsvToRgb(h, s, v)

        // 3. Signature split-toning calibrated to the reference stills:
        //    - Cool jade-emerald neutral shadows
        //    - Warm tungsten cream / pale ochre highlights (blue pulled down ~13% in brights)
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let shW = pow(clamp01(1 - y / 0.52), 2.1)
        let hiW = smoothstep(0.28, 0.94, y)

        // Jade shadow cast (strongest on low-saturation neutral shadows so warm reds don't turn muddy)
        let neutral = 1.0 - 0.55 * smoothstep(0.25, 0.75, s)
        r += -0.022 * shW * neutral + 0.022 * hiW
        g +=  0.015 * shW * neutral + 0.011 * hiW
        b +=  0.014 * shW * neutral - 0.088 * hiW

        return (r, g, b)
    }

    /// Kodak Portra 400 style: airy lifted shadows, warm creamy skin, soft neutral-warm highlights.
    private static func evalPortra(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        func curve(_ x: Float) -> Float {
            let s = x + 0.025 * sin(2 * Float.pi * x - Float.pi)
            let hi = s > 0.72 ? 0.72 + (s - 0.72) * 0.84 : s
            return 0.022 + clamp01(hi) * 0.945
        }
        var r = curve(r0), g = curve(g0), b = curve(b0)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let wGreen = hueWeight(h, center: 120, width: 45)
        let wBlue = hueWeight(h, center: 215, width: 45)
        let wSkin = hueWeight(h, center: 26, width: 25)
        s = clamp01(s * (0.90 - 0.14 * wGreen - 0.12 * wBlue + 0.04 * wSkin))
        h += 4.0 * wGreen - 5.0 * wBlue + 1.5 * wSkin
        (r, g, b) = hsvToRgb(h, s, v)
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let hiW = smoothstep(0.35, 0.95, y)
        let shW = pow(clamp01(1 - y / 0.45), 2.0)
        r += 0.016 * hiW + 0.004 * shW
        g += 0.009 * hiW + 0.006 * shW
        b += -0.032 * hiW + 0.008 * shW
        return (r, g, b)
    }

    /// Sumi B&W (Tri-X / HP5 monochrome): warm-red-weighted channel mix for smooth luminous skin,
    /// punchy film S-curve, velvety matte shadows and a subtle warm selenium-paper tint.
    private static func evalSumiBW(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        let mono = 0.34 * r0 + 0.56 * g0 + 0.10 * b0
        let s = clamp01(mono + 0.075 * sin(2 * Float.pi * mono - Float.pi))
        let y = 0.028 + s * 0.915
        // Subtle warm silver-gelatin paper tint
        return (y * 1.012, y * 1.002, y * 0.975)
    }

    // MARK: GPU Core Image rendering (shared by Loupe preview & Camera JPEG export)

    /// Applies the selected LUT + Strength + Soft Bloom + 35mm Grain on the GPU.
    /// Preserves the input pixel dimensions and sRGB colour space.
    static func apply(to cgImage: CGImage, settings: FilmSettings, adobeRGB: Bool = false) -> CGImage? {
        guard settings.isActive else { return cgImage }
        let inputCS = adobeRGB ? (CGColorSpace(name: CGColorSpace.adobeRGB1998) ?? CGColorSpace(name: CGColorSpace.sRGB)!)
                               : CGColorSpace(name: CGColorSpace.sRGB)!
        let extent = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
        var img = CIImage(cgImage: cgImage, options: [.colorSpace: inputCS])
        let maxSide = max(cgImage.width, cgImage.height)
        let scale = max(0.5, Double(maxSide) / 1600.0)

        // 1. Subtle warm highlight bloom / halation (before LUT so highlights roll into the film curve)
        if settings.bloom > 0.005 {
            if let bloomFilter = CIFilter(name: "CIBloom") {
                bloomFilter.setValue(img, forKey: kCIInputImageKey)
                bloomFilter.setValue(10.0 * scale, forKey: kCIInputRadiusKey)
                bloomFilter.setValue(0.45 * settings.bloom, forKey: kCIInputIntensityKey)
                if let bloomed = bloomFilter.outputImage?.cropped(to: extent) {
                    img = bloomed
                }
            }
        }

        // 2. 3D LUT via CIColorCubeWithColorSpace, blended by `strength`
        if settings.strength > 0.005, let cube = lut(for: settings),
           let cubeFilter = CIFilter(name: "CIColorCubeWithColorSpace") {
            cubeFilter.setValue(cube.dimension, forKey: "inputCubeDimension")
            cubeFilter.setValue(cube.data, forKey: "inputCubeData")
            cubeFilter.setValue(CGColorSpace(name: CGColorSpace.sRGB)!, forKey: "inputColorSpace")
            cubeFilter.setValue(img, forKey: kCIInputImageKey)
            if let graded = cubeFilter.outputImage {
                if settings.strength >= 0.995 {
                    img = graded
                } else if let blend = CIFilter(name: "CIDissolveTransition") {
                    blend.setValue(img, forKey: kCIInputImageKey)
                    blend.setValue(graded, forKey: kCIInputTargetImageKey)
                    blend.setValue(settings.strength, forKey: kCIInputTimeKey)
                    if let mixed = blend.outputImage { img = mixed }
                }
            }
        }

        // 3. Organic 35mm film grain (clumped slightly for real emulsion texture, neutral monochrome)
        if settings.grain > 0.005, let rand = CIFilter(name: "CIRandomGenerator")?.outputImage {
            // Scale noise slightly up on high-res exports so grain size stays consistent between Loupe & full-res JPEG
            let grainScale = max(1.0, scale * 0.85)
            var noise = rand.transformed(by: CGAffineTransform(scaleX: grainScale, y: grainScale)).cropped(to: extent)
            // Make monochrome with a tiny organic chroma whisper
            if let mono = CIFilter(name: "CIColorControls") {
                mono.setValue(noise, forKey: kCIInputImageKey)
                mono.setValue(0.15, forKey: kCIInputSaturationKey)
                if let m = mono.outputImage { noise = m }
            }
            // Center noise around 0.5 gray and scale contrast by `grain` amount
            let amp = 0.24 * settings.grain
            if let mat = CIFilter(name: "CIColorMatrix") {
                mat.setValue(noise, forKey: kCIInputImageKey)
                mat.setValue(CIVector(x: amp, y: 0, z: 0, w: 0), forKey: "inputRVector")
                mat.setValue(CIVector(x: 0, y: amp, z: 0, w: 0), forKey: "inputGVector")
                mat.setValue(CIVector(x: 0, y: 0, z: amp, w: 0), forKey: "inputBVector")
                mat.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
                let bias = 0.5 - amp * 0.5
                mat.setValue(CIVector(x: bias, y: bias, z: bias, w: 0), forKey: "inputBiasVector")
                if let centered = mat.outputImage { noise = centered }
            }
            if let softLight = CIFilter(name: "CISoftLightBlendMode") {
                softLight.setValue(noise, forKey: kCIInputImageKey)
                softLight.setValue(img, forKey: kCIInputBackgroundImageKey)
                if let grained = softLight.outputImage?.cropped(to: extent) { img = grained }
            }
        }

        let outCS = adobeRGB ? (CGColorSpace(name: CGColorSpace.adobeRGB1998) ?? CGColorSpace(name: CGColorSpace.sRGB)!)
                             : CGColorSpace(name: CGColorSpace.sRGB)!
        return ciContext.createCGImage(img.cropped(to: extent), from: extent, format: .RGBA8, colorSpace: outCS)
    }
}
