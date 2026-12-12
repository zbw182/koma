// GPU-accelerated film emulation and .cube 3D LUT engine (Core Image).
// Applies cleanly to both the Loupe live preview (L) and Camera JPEG exports without ever touching original RAWs.
import Foundation
import CoreImage
import CoreGraphics

enum FilmPreset: String, CaseIterable, Identifiable {
    case none = "none"
    case cinema90s = "cinema90s"
    case kowloonRed = "kowloonRed"
    case tokyoTunnel = "tokyoTunnel"
    case eternaJade = "eternaJade"
    case portra = "portra"
    case sumiBW = "sumiBW"
    case custom = "custom"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: return "Off"
        case .cinema90s: return "90s Cinema"
        case .kowloonRed: return "Kowloon Red"
        case .tokyoTunnel: return "Tokyo Night"
        case .eternaJade: return "Eterna Jade"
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
        case .cinema90s, .kowloonRed, .tokyoTunnel, .eternaJade, .portra, .sumiBW:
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
                    case .cinema90s:   (r, g, b) = evalCinema90s(rIn, gIn, bIn)
                    case .kowloonRed:  (r, g, b) = evalKowloonRed(rIn, gIn, bIn)
                    case .tokyoTunnel: (r, g, b) = evalTokyoTunnel(rIn, gIn, bIn)
                    case .eternaJade:  (r, g, b) = evalEternaJade(rIn, gIn, bIn)
                    case .portra:      (r, g, b) = evalPortra(rIn, gIn, bIn)
                    case .sumiBW:      (r, g, b) = evalSumiBW(rIn, gIn, bIn)
                    default:           (r, g, b) = (rIn, gIn, bIn)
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

    /// Smooth skin-tone protection mask (0..1): covers natural rosy-peach through warm golden skin (~8°..44°)
    /// across face shadows, midtones, and lit highlights so film shadow casts & highlight yellowing never muddy faces.
    private static func skinMask(h: Float, s: Float, y: Float) -> Float {
        let hw = hueWeight(h, center: 23, width: 25)
        let sw = smoothstep(0.08, 0.24, s) * (1.0 - 0.25 * smoothstep(0.74, 0.96, s))
        let yw = smoothstep(0.10, 0.28, y) * (1.0 - 0.20 * smoothstep(0.88, 0.99, y))
        return clamp01(hw * sw * yw)
    }

    /// Luminance-preserving film tone curve helper with matte toe lift & creamy shoulder roll-off.
    private static func applyToneCurve(_ r0: Float, _ g0: Float, _ b0: Float,
                                       floor: Float, ceiling: Float, contrast: Float,
                                       knee: Float, shoulderSlope: Float, lumaBlend: Float) -> (Float, Float, Float) {
        func curve(_ x: Float) -> Float {
            let s = x + contrast * sin(2 * Float.pi * x - Float.pi) * (1 - 0.30 * x)
            let hi = s > knee ? knee + (s - knee) * (shoulderSlope - 0.10 * (s - knee)) : s
            return floor + clamp01(hi) * (ceiling - floor)
        }
        let y0 = 0.2126 * r0 + 0.7152 * g0 + 0.0722 * b0
        let y1 = curve(y0)
        let ratio = y0 > 1e-4 ? (y1 / y0) : 1.0
        let inv = 1.0 - lumaBlend
        return (
            lumaBlend * (r0 * ratio) + inv * curve(r0),
            lumaBlend * (g0 * ratio) + inv * curve(g0),
            lumaBlend * (b0 * ratio) + inv * curve(b0)
        )
    }

    /// 1. 90s Cinema (curtain portrait look — Kodak 2383 / Fuji Superia):
    /// Cool teal-sage neutral shadows and warm cream highlights while keeping skin tones clean, luminous golden-peach.
    private static func evalCinema90s(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        var (r, g, b) = applyToneCurve(r0, g0, b0, floor: 0.028, ceiling: 0.942,
                                       contrast: 0.044, knee: 0.72, shoulderSlope: 0.80, lumaBlend: 0.74)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let yPre = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let skin = skinMask(h: h, s: s, y: yPre)
        let wRed = hueWeight(h, center: 0, width: 22) * (1.0 - skin * 0.85)
        let wGreen = hueWeight(h, center: 125, width: 48)
        let wBlue = hueWeight(h, center: 222, width: 45)

        // Keep skin chroma healthy and slightly rosy-peach (never yellow-olive); restrain digital greens/blues
        let satScale: Float = (0.90 - 0.05 * wRed - 0.18 * wBlue - 0.14 * wGreen) * (1.0 - skin) + 0.98 * skin
        s = clamp01(s * satScale)
        h += 2.0 * wRed - 1.2 * skin - 7.0 * wBlue + 6.0 * wGreen
        v = clamp01(v * (1.0 + 0.036 * skin - 0.04 * wBlue * s))
        (r, g, b) = hsvToRgb(h, s, v)

        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let shW = pow(clamp01(1 - y / 0.46), 2.3) * (1.0 - 0.94 * skin)
        let hiW = smoothstep(0.42, 0.96, y)
        let neutral = 1.0 - 0.62 * smoothstep(0.20, 0.68, s)

        // Cool teal-jade neutral shadows + warm ivory highlights; skin strongly shielded from green & yellow casts
        let hiBScale: Float = 1.0 - 0.68 * skin
        r += -0.020 * shW * neutral + 0.015 * hiW
        g +=  0.014 * shW * neutral + 0.008 * hiW
        b +=  0.016 * shW * neutral - 0.052 * hiW * hiBScale
        return (r, g, b)
    }

    /// 2. Kowloon Red (red sign & forest scarf portrait — warm Vision3 500T / Kodak Gold print):
    /// Clean warm porcelain-peach skin & rosy lips, rich cinematic terracotta reds, deep forest greens, warm matte blacks.
    private static func evalKowloonRed(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        var (r, g, b) = applyToneCurve(r0, g0, b0, floor: 0.030, ceiling: 0.945,
                                       contrast: 0.044, knee: 0.72, shoulderSlope: 0.80, lumaBlend: 0.75)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let yPre = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let skin = skinMask(h: h, s: s, y: yPre)
        let wRed = hueWeight(h, center: 2, width: 24) * (1.0 - skin * 0.75)
        let wYellow = hueWeight(h, center: 48, width: 26)
        let wGreen = hueWeight(h, center: 130, width: 45)
        let wBlue = hueWeight(h, center: 220, width: 45)

        // Preserve luminous porcelain-peach skin and rich brick-crimson reds; deepen forest greens
        let satScale: Float = (0.93 + 0.03 * wRed - 0.16 * wGreen - 0.22 * wBlue + 0.04 * wYellow) * (1.0 - skin) + 0.98 * skin
        s = clamp01(s * satScale)
        h += 3.5 * wRed - 1.8 * skin + 8.0 * wGreen - 5.0 * wBlue
        v = clamp01(v * (1.0 + 0.038 * skin - 0.08 * wGreen * s))
        (r, g, b) = hsvToRgb(h, s, v)

        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let shW = pow(clamp01(1 - y / 0.42), 2.3) * (1.0 - 0.90 * skin)
        let hiW = smoothstep(0.44, 0.96, y)
        let hiBScale: Float = 1.0 - 0.72 * skin

        // Warm matte espresso/charcoal shadows (zero green cast on faces) + clean warm-cream highlights
        r +=  0.010 * shW + 0.014 * hiW
        g +=  0.004 * shW + 0.008 * hiW
        b += -0.002 * shW - 0.046 * hiW * hiBScale
        return (r, g, b)
    }

    /// 3. Tokyo Night (tunnel crane-yukata portrait — Fuji Superia 400 / Natura 1600):
    /// Bright clean ivory-peach skin and crisp natural red lips popping against cool slate-graphite shadows.
    private static func evalTokyoTunnel(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        var (r, g, b) = applyToneCurve(r0, g0, b0, floor: 0.028, ceiling: 0.948,
                                       contrast: 0.048, knee: 0.72, shoulderSlope: 0.80, lumaBlend: 0.76)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let yPre = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let skin = skinMask(h: h, s: s, y: yPre)
        let wRed = hueWeight(h, center: 0, width: 22)
        let wBlue = hueWeight(h, center: 225, width: 45)
        let wGreen = hueWeight(h, center: 120, width: 45)

        // Bright, clean neutral-warm skin + crisp lip reds + muted cool concrete & slate-indigo blues
        let satScale: Float = (0.87 + 0.08 * wRed - 0.16 * wBlue - 0.20 * wGreen) * (1.0 - skin) + 0.97 * skin
        s = clamp01(s * satScale)
        h += -1.5 * skin - 4.0 * wBlue + 4.0 * wGreen
        v = clamp01(v * (1.0 + 0.042 * skin - 0.05 * wBlue * s))
        (r, g, b) = hsvToRgb(h, s, v)

        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let shW = pow(clamp01(1 - y / 0.44), 2.3) * (1.0 - 0.94 * skin)
        let hiW = smoothstep(0.45, 0.96, y)
        let neutral = 1.0 - 0.58 * smoothstep(0.20, 0.68, s)
        let hiBScale: Float = 1.0 - 0.68 * skin

        // Subtle cool graphite-slate shadows + clean warm-ivory highlights (super clean skin!)
        r += -0.008 * shW * neutral + 0.012 * hiW
        g +=  0.002 * shW * neutral + 0.008 * hiW
        b +=  0.016 * shW * neutral - 0.038 * hiW * hiBScale
        return (r, g, b)
    }

    /// 4. Eterna Jade (green corridor portrait — Wong Kar-wai / Fuji Eterna 500T pushed on 2383):
    /// Rich mossy jade-emerald ambient shadows and golden-ivory highlights with strict skin-tone protection.
    private static func evalEternaJade(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        var (r, g, b) = applyToneCurve(r0, g0, b0, floor: 0.026, ceiling: 0.935,
                                       contrast: 0.048, knee: 0.70, shoulderSlope: 0.78, lumaBlend: 0.72)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let yPre = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let skin = skinMask(h: h, s: s, y: yPre)
        let wRed = hueWeight(h, center: 2, width: 22) * (1.0 - skin * 0.85)
        let wGreen = hueWeight(h, center: 125, width: 55)
        let wBlue = hueWeight(h, center: 215, width: 48)

        let satScale: Float = (0.86 - 0.02 * wRed - 0.12 * wBlue + 0.06 * wGreen) * (1.0 - skin) + 0.99 * skin
        s = clamp01(s * satScale)
        h += 1.5 * wRed - 1.5 * skin - 14.0 * wBlue + 10.0 * wGreen
        v = clamp01(v * (1.0 + 0.036 * skin - 0.06 * wBlue * s))
        (r, g, b) = hsvToRgb(h, s, v)

        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let shW = pow(clamp01(1 - y / 0.54), 2.0) * (1.0 - 0.95 * skin)
        let hiW = smoothstep(0.38, 0.94, y)
        let neutral = 1.0 - 0.58 * smoothstep(0.22, 0.70, s)
        let hiBScale: Float = 1.0 - 0.72 * skin

        // Pronounced Wong Kar-wai jade-emerald ambient shadows + golden tungsten highlights, faces stay warm & clean!
        r += -0.032 * shW * neutral + 0.020 * hiW
        g +=  0.026 * shW * neutral + 0.012 * hiW
        b +=  0.018 * shW * neutral - 0.074 * hiW * hiBScale
        return (r, g, b)
    }

    /// Kodak Portra 400 style: airy lifted shadows, luminous warm-peach skin, soft neutral-warm highlights.
    private static func evalPortra(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        var (r, g, b) = applyToneCurve(r0, g0, b0, floor: 0.024, ceiling: 0.955,
                                       contrast: 0.026, knee: 0.74, shoulderSlope: 0.84, lumaBlend: 0.76)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let yPre = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let skin = skinMask(h: h, s: s, y: yPre)
        let wGreen = hueWeight(h, center: 120, width: 45)
        let wBlue = hueWeight(h, center: 215, width: 45)
        let satScale: Float = (0.90 - 0.14 * wGreen - 0.12 * wBlue) * (1.0 - skin) + 0.98 * skin
        s = clamp01(s * satScale)
        h += 4.0 * wGreen - 5.0 * wBlue - 0.8 * skin
        v = clamp01(v * (1.0 + 0.030 * skin))
        (r, g, b) = hsvToRgb(h, s, v)
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let hiW = smoothstep(0.40, 0.96, y)
        let shW = pow(clamp01(1 - y / 0.44), 2.1) * (1.0 - 0.88 * skin)
        let hiBScale: Float = 1.0 - 0.60 * skin
        r += 0.014 * hiW + 0.004 * shW
        g += 0.008 * hiW + 0.006 * shW
        b += -0.028 * hiW * hiBScale + 0.008 * shW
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
