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
    case classicChrome = "classicChrome"
    case cinestill800T = "cinestill800T"
    case kodakGold = "kodakGold"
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
        case .classicChrome: return "Classic Chrome"
        case .cinestill800T: return "CineStill 800T"
        case .kodakGold: return "Kodak Gold"
        case .portra: return "Portra 400"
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
        case .cinema90s, .kowloonRed, .tokyoTunnel, .eternaJade,
             .classicChrome, .cinestill800T, .kodakGold, .portra, .sumiBW:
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
                    case .cinema90s:     (r, g, b) = evalCinema90s(rIn, gIn, bIn)
                    case .kowloonRed:    (r, g, b) = evalKowloonRed(rIn, gIn, bIn)
                    case .tokyoTunnel:   (r, g, b) = evalTokyoTunnel(rIn, gIn, bIn)
                    case .eternaJade:    (r, g, b) = evalEternaJade(rIn, gIn, bIn)
                    case .classicChrome: (r, g, b) = evalClassicChrome(rIn, gIn, bIn)
                    case .cinestill800T: (r, g, b) = evalCineStill800T(rIn, gIn, bIn)
                    case .kodakGold:     (r, g, b) = evalKodakGold(rIn, gIn, bIn)
                    case .portra:        (r, g, b) = evalPortra(rIn, gIn, bIn)
                    case .sumiBW:        (r, g, b) = evalSumiBW(rIn, gIn, bIn)
                    default:             (r, g, b) = (rIn, gIn, bIn)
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
    /// Bold cool teal-sage shadows, velvety matte black floor, warm tungsten-ivory highlights, clean golden-peach skin.
    private static func evalCinema90s(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        var (r, g, b) = applyToneCurve(r0, g0, b0, floor: 0.048, ceiling: 0.925,
                                       contrast: 0.072, knee: 0.67, shoulderSlope: 0.74, lumaBlend: 0.72)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let yPre = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let skin = skinMask(h: h, s: s, y: yPre)
        let wRed = hueWeight(h, center: 0, width: 24) * (1.0 - skin * 0.85)
        let wGreen = hueWeight(h, center: 125, width: 52)
        let wBlue = hueWeight(h, center: 222, width: 50)

        // Subtractive dye density on non-skin colors; keep skin clean & rosy-peach
        let satScale: Float = (0.86 - 0.08 * wRed - 0.26 * wBlue - 0.16 * wGreen) * (1.0 - skin) + 0.99 * skin
        s = clamp01(s * satScale)
        h += 4.0 * wRed - 1.5 * skin - 12.0 * wBlue + 12.0 * wGreen
        v = clamp01(v * (1.0 + 0.048 * skin - 0.10 * wBlue * s - 0.08 * wGreen * s))
        (r, g, b) = hsvToRgb(h, s, v)

        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let shW = pow(clamp01(1 - y / 0.56), 1.65) * (1.0 - 0.92 * skin)
        let hiW = smoothstep(0.36, 0.94, y)
        let neutral = 1.0 - 0.48 * smoothstep(0.25, 0.78, s)
        let hiBScale: Float = 1.0 - 0.65 * skin

        // Unmistakable Kodak 2383 teal-sage shadows + creamy warm-ivory highlights (skin shielded!)
        r += -0.046 * shW * neutral + 0.028 * hiW
        g +=  0.032 * shW * neutral + 0.016 * hiW
        b +=  0.038 * shW * neutral - 0.098 * hiW * hiBScale
        return (r, g, b)
    }

    /// 2. Kowloon Red (red sign & forest scarf portrait — warm Vision3 500T / Kodak Gold print):
    /// Velvety warm espresso shadows, rich brick-vermilion reds, deep forest greens, glowing porcelain-peach skin.
    private static func evalKowloonRed(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        var (r, g, b) = applyToneCurve(r0, g0, b0, floor: 0.052, ceiling: 0.930,
                                       contrast: 0.068, knee: 0.68, shoulderSlope: 0.75, lumaBlend: 0.74)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let yPre = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let skin = skinMask(h: h, s: s, y: yPre)
        let wRed = hueWeight(h, center: 2, width: 26) * (1.0 - skin * 0.75)
        let wYellow = hueWeight(h, center: 48, width: 28)
        let wGreen = hueWeight(h, center: 130, width: 50)
        let wBlue = hueWeight(h, center: 220, width: 48)

        let satScale: Float = (0.92 + 0.12 * wRed - 0.24 * wGreen - 0.30 * wBlue + 0.08 * wYellow) * (1.0 - skin) + 1.00 * skin
        s = clamp01(s * satScale)
        h += 5.5 * wRed - 2.0 * skin + 14.0 * wGreen - 8.0 * wBlue
        v = clamp01(v * (1.0 + 0.050 * skin - 0.15 * wGreen * s - 0.08 * wRed * s))
        (r, g, b) = hsvToRgb(h, s, v)

        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let shW = pow(clamp01(1 - y / 0.50), 1.75) * (1.0 - 0.88 * skin)
        let hiW = smoothstep(0.38, 0.94, y)
        let hiBScale: Float = 1.0 - 0.68 * skin

        // Warm matte espresso/terracotta shadows + soft cream highlights
        r +=  0.032 * shW + 0.026 * hiW
        g +=  0.014 * shW + 0.014 * hiW
        b += -0.008 * shW - 0.086 * hiW * hiBScale
        return (r, g, b)
    }

    /// 3. Tokyo Night (tunnel crane-yukata portrait — Fuji Natura 1600 / Superia 400):
    /// Crisp high-contrast cool indigo-slate shadows, bright ivory-peach skin, vivid natural ruby-red lips & neon accents.
    private static func evalTokyoTunnel(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        var (r, g, b) = applyToneCurve(r0, g0, b0, floor: 0.040, ceiling: 0.945,
                                       contrast: 0.082, knee: 0.70, shoulderSlope: 0.76, lumaBlend: 0.76)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let yPre = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let skin = skinMask(h: h, s: s, y: yPre)
        let wRed = hueWeight(h, center: 0, width: 24)
        let wBlue = hueWeight(h, center: 225, width: 50)
        let wGreen = hueWeight(h, center: 120, width: 48)

        let satScale: Float = (0.82 + 0.16 * wRed - 0.18 * wBlue - 0.28 * wGreen) * (1.0 - skin) + 0.98 * skin
        s = clamp01(s * satScale)
        h += -2.0 * skin - 8.0 * wBlue + 8.0 * wGreen
        v = clamp01(v * (1.0 + 0.058 * skin - 0.09 * wBlue * s))
        (r, g, b) = hsvToRgb(h, s, v)

        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let shW = pow(clamp01(1 - y / 0.54), 1.70) * (1.0 - 0.94 * skin)
        let hiW = smoothstep(0.42, 0.95, y)
        let neutral = 1.0 - 0.45 * smoothstep(0.24, 0.75, s)
        let hiBScale: Float = 1.0 - 0.65 * skin

        // Crisp cool indigo-slate night shadows + clean luminous highlights
        r += -0.024 * shW * neutral + 0.018 * hiW
        g +=  0.004 * shW * neutral + 0.012 * hiW
        b +=  0.044 * shW * neutral - 0.052 * hiW * hiBScale
        return (r, g, b)
    }

    /// 4. Eterna Jade (green corridor portrait — Wong Kar-wai / Fuji Eterna 500T pushed on 2383):
    /// Unmistakable mossy jade-emerald ambient shadows and warm golden-ochre highlights with strict skin protection.
    private static func evalEternaJade(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        var (r, g, b) = applyToneCurve(r0, g0, b0, floor: 0.044, ceiling: 0.915,
                                       contrast: 0.076, knee: 0.66, shoulderSlope: 0.74, lumaBlend: 0.70)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let yPre = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let skin = skinMask(h: h, s: s, y: yPre)
        let wRed = hueWeight(h, center: 2, width: 24) * (1.0 - skin * 0.85)
        let wGreen = hueWeight(h, center: 125, width: 58)
        let wBlue = hueWeight(h, center: 215, width: 52)

        let satScale: Float = (0.84 - 0.04 * wRed - 0.14 * wBlue + 0.14 * wGreen) * (1.0 - skin) + 1.00 * skin
        s = clamp01(s * satScale)
        h += 3.0 * wRed - 1.8 * skin - 22.0 * wBlue + 16.0 * wGreen
        v = clamp01(v * (1.0 + 0.048 * skin - 0.08 * wBlue * s))
        (r, g, b) = hsvToRgb(h, s, v)

        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let shW = pow(clamp01(1 - y / 0.62), 1.50) * (1.0 - 0.94 * skin)
        let hiW = smoothstep(0.34, 0.92, y)
        let neutral = 1.0 - 0.42 * smoothstep(0.28, 0.80, s)
        let hiBScale: Float = 1.0 - 0.70 * skin

        // Pronounced Wong Kar-wai jade-emerald wash in shadows/mid-shadows + golden tungsten highlights, clean faces!
        r += -0.068 * shW * neutral + 0.034 * hiW
        g +=  0.056 * shW * neutral + 0.022 * hiW
        b +=  0.036 * shW * neutral - 0.118 * hiW * hiBScale
        return (r, g, b)
    }

    /// 5. Classic Chrome (Fujifilm Classic Chrome editorial documentary):
    /// Deep subtractive color density, muted olive-sage greens, cool steel shadows, crisp punchy contrast & clean skin.
    private static func evalClassicChrome(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        var (r, g, b) = applyToneCurve(r0, g0, b0, floor: 0.024, ceiling: 0.955,
                                       contrast: 0.088, knee: 0.72, shoulderSlope: 0.78, lumaBlend: 0.78)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let yPre = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let skin = skinMask(h: h, s: s, y: yPre)
        let wRed = hueWeight(h, center: 2, width: 26) * (1.0 - skin * 0.75)
        let wYellow = hueWeight(h, center: 54, width: 26)
        let wGreen = hueWeight(h, center: 122, width: 52)
        let wBlue = hueWeight(h, center: 215, width: 52)

        // Signature Classic Chrome: muted desaturated greens/yellows, steel-cyan blues, deep rich earthy reds
        let satScale: Float = (0.78 - 0.06 * wRed - 0.22 * wYellow - 0.34 * wGreen - 0.24 * wBlue) * (1.0 - skin) + 0.94 * skin
        s = clamp01(s * satScale)
        h += 5.0 * wRed - 1.2 * skin - 10.0 * wBlue - 8.0 * wGreen
        // Subtractive density: deep foliage & blue skies get darker and richer, skin stays crisp & bright
        v = clamp01(v * (1.0 + 0.042 * skin - 0.14 * wBlue * s - 0.12 * wGreen * s - 0.10 * wRed * s))
        (r, g, b) = hsvToRgb(h, s, v)

        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let shW = pow(clamp01(1 - y / 0.48), 1.85) * (1.0 - 0.92 * skin)
        let hiW = smoothstep(0.45, 0.96, y)
        let neutral = 1.0 - 0.50 * smoothstep(0.22, 0.74, s)
        let hiBScale: Float = 1.0 - 0.65 * skin

        // Cool steel shadows + clean warm-paper highlights
        r += -0.022 * shW * neutral + 0.014 * hiW
        g +=  0.002 * shW * neutral + 0.010 * hiW
        b +=  0.026 * shW * neutral - 0.044 * hiW * hiBScale
        return (r, g, b)
    }

    /// 6. CineStill 800T (Kodak Vision3 500T remjet-removed tungsten night film):
    /// Electric cyan-teal shadows & tungsten blues, glowing incandescent amber highlights, rich crimson neon, warm skin.
    private static func evalCineStill800T(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        var (r, g, b) = applyToneCurve(r0, g0, b0, floor: 0.036, ceiling: 0.945,
                                       contrast: 0.078, knee: 0.68, shoulderSlope: 0.76, lumaBlend: 0.72)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let yPre = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let skin = skinMask(h: h, s: s, y: yPre)
        let wRed = hueWeight(h, center: 2, width: 26) * (1.0 - skin * 0.70)
        let wGreen = hueWeight(h, center: 125, width: 50)
        let wBlue = hueWeight(h, center: 215, width: 55)

        // Punchy cyan-blue ambient & vibrant neon reds/oranges; skin warm & luminous
        let satScale: Float = (0.94 + 0.18 * wRed + 0.14 * wBlue - 0.12 * wGreen) * (1.0 - skin) + 1.00 * skin
        s = clamp01(s * satScale)
        h += 2.0 * wRed - 1.5 * skin - 16.0 * wBlue + 18.0 * wGreen
        v = clamp01(v * (1.0 + 0.045 * skin + 0.05 * wRed * s - 0.08 * wGreen * s))
        (r, g, b) = hsvToRgb(h, s, v)

        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let shW = pow(clamp01(1 - y / 0.58), 1.55) * (1.0 - 0.92 * skin)
        let hiW = smoothstep(0.40, 0.95, y)
        let neutral = 1.0 - 0.38 * smoothstep(0.26, 0.78, s)
        let hiBScale: Float = 1.0 - 0.58 * skin

        // Iconic tungsten-cyan shadows + warm incandescent amber-red highlights
        r += -0.054 * shW * neutral + 0.036 * hiW
        g +=  0.022 * shW * neutral + 0.012 * hiW
        b +=  0.068 * shW * neutral - 0.082 * hiW * hiBScale
        return (r, g, b)
    }

    /// 7. Kodak Gold (Kodak Gold 200 sun-drenched warm consumer print film):
    /// Rich golden-honey highlights, warm amber-olive shadows, lush nostalgic reds & yellows, glowing sun-kissed skin.
    private static func evalKodakGold(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        var (r, g, b) = applyToneCurve(r0, g0, b0, floor: 0.038, ceiling: 0.940,
                                       contrast: 0.064, knee: 0.70, shoulderSlope: 0.78, lumaBlend: 0.74)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let yPre = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let skin = skinMask(h: h, s: s, y: yPre)
        let wRed = hueWeight(h, center: 4, width: 26) * (1.0 - skin * 0.70)
        let wYellow = hueWeight(h, center: 48, width: 32)
        let wGreen = hueWeight(h, center: 122, width: 50)
        let wBlue = hueWeight(h, center: 215, width: 48)

        let satScale: Float = (0.96 + 0.12 * wRed + 0.16 * wYellow - 0.14 * wGreen - 0.16 * wBlue) * (1.0 - skin) + 1.02 * skin
        s = clamp01(s * satScale)
        h += 4.0 * wRed + 0.5 * skin - 10.0 * wGreen - 12.0 * wBlue
        v = clamp01(v * (1.0 + 0.044 * skin + 0.04 * wYellow * s - 0.08 * wBlue * s))
        (r, g, b) = hsvToRgb(h, s, v)

        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let shW = pow(clamp01(1 - y / 0.52), 1.65) * (1.0 - 0.86 * skin)
        let hiW = smoothstep(0.32, 0.94, y)
        let hiBScale: Float = 1.0 - 0.55 * skin

        // Warm golden-olive shadows + rich sun-kissed honey highlights
        r +=  0.028 * shW + 0.036 * hiW
        g +=  0.018 * shW + 0.022 * hiW
        b += -0.020 * shW - 0.115 * hiW * hiBScale
        return (r, g, b)
    }

    /// 8. Portra 400 (Kodak Portra 400 overexposed wedding/portrait print):
    /// Airy lifted pastel shadows, luminous creamy-peach skin, muted pastel sage greens & soft powder blues.
    private static func evalPortra(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        var (r, g, b) = applyToneCurve(r0, g0, b0, floor: 0.056, ceiling: 0.960,
                                       contrast: 0.036, knee: 0.72, shoulderSlope: 0.80, lumaBlend: 0.78)
        var (h, s, v) = rgbToHsv(clamp01(r), clamp01(g), clamp01(b))
        let yPre = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let skin = skinMask(h: h, s: s, y: yPre)
        let wGreen = hueWeight(h, center: 120, width: 52)
        let wBlue = hueWeight(h, center: 215, width: 50)
        let wYellow = hueWeight(h, center: 54, width: 28)

        let satScale: Float = (0.86 - 0.24 * wGreen - 0.20 * wBlue - 0.12 * wYellow) * (1.0 - skin) + 0.98 * skin
        s = clamp01(s * satScale)
        h += 8.0 * wGreen - 8.0 * wBlue - 1.2 * skin
        // Signature Portra brightness lift on faces & airy pastel midtones
        v = clamp01(v * (1.0 + 0.062 * skin + 0.03 * (1 - yPre)))
        (r, g, b) = hsvToRgb(h, s, v)

        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let hiW = smoothstep(0.38, 0.96, y)
        let shW = pow(clamp01(1 - y / 0.52), 1.75) * (1.0 - 0.85 * skin)
        let hiBScale: Float = 1.0 - 0.62 * skin
        r +=  0.024 * hiW + 0.012 * shW
        g +=  0.014 * hiW + 0.014 * shW
        b += -0.052 * hiW * hiBScale + 0.018 * shW
        return (r, g, b)
    }

    /// 9. Sumi B&W (Kodak Tri-X 400 / Fujifilm Acros 100 monochrome):
    /// Warm-red-weighted channel mix for smooth luminous skin, punchy film S-curve, velvety matte blacks & selenium tint.
    private static func evalSumiBW(_ r0: Float, _ g0: Float, _ b0: Float) -> (Float, Float, Float) {
        let mono = 0.38 * r0 + 0.54 * g0 + 0.08 * b0
        let s = clamp01(mono + 0.115 * sin(2 * Float.pi * mono - Float.pi))
        let hi = s > 0.74 ? 0.74 + (s - 0.74) * 0.82 : s
        let y = 0.038 + clamp01(hi) * 0.910
        // Subtle warm silver-gelatin selenium paper tone
        return (y * 1.022, y * 1.004, y * 0.960)
    }

    // MARK: GPU Core Image rendering (shared by Loupe preview & Camera JPEG export)

    /// Applies the selected LUT + Strength + Soft Warm Halation Bloom + 35mm Grain on the GPU.
    /// Preserves the input pixel dimensions and sRGB colour space.
    static func apply(to cgImage: CGImage, settings: FilmSettings, adobeRGB: Bool = false) -> CGImage? {
        guard settings.isActive else { return cgImage }
        let inputCS = adobeRGB ? (CGColorSpace(name: CGColorSpace.adobeRGB1998) ?? CGColorSpace(name: CGColorSpace.sRGB)!)
                               : CGColorSpace(name: CGColorSpace.sRGB)!
        let extent = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
        var img = CIImage(cgImage: cgImage, options: [.colorSpace: inputCS])
        let maxSide = max(cgImage.width, cgImage.height)
        let scale = max(0.5, Double(maxSide) / 1600.0)

        // 1. Warm film highlight bloom & subtle red-amber halation (before LUT so highlights roll into the film curve)
        if settings.bloom > 0.005 {
            if let bloomFilter = CIFilter(name: "CIBloom") {
                bloomFilter.setValue(img, forKey: kCIInputImageKey)
                bloomFilter.setValue(12.0 * scale, forKey: kCIInputRadiusKey)
                bloomFilter.setValue(0.60 * settings.bloom, forKey: kCIInputIntensityKey)
                if var bloomed = bloomFilter.outputImage?.cropped(to: extent) {
                    // Add subtle warm crimson-amber halation glow on CineStill/Cinema/Kowloon stocks
                    if settings.preset != .sumiBW, let halation = CIFilter(name: "CIColorMatrix") {
                        let warmMix = (settings.preset == .cinestill800T ? 0.14 : 0.06) * settings.bloom
                        halation.setValue(bloomed, forKey: kCIInputImageKey)
                        halation.setValue(CIVector(x: 1.0 + warmMix, y: 0, z: 0, w: 0), forKey: "inputRVector")
                        halation.setValue(CIVector(x: 0, y: 1.0 - warmMix * 0.20, z: 0, w: 0), forKey: "inputGVector")
                        halation.setValue(CIVector(x: 0, y: 0, z: 1.0 - warmMix * 0.65, w: 0), forKey: "inputBVector")
                        halation.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
                        if let tinted = halation.outputImage?.cropped(to: extent) { bloomed = tinted }
                    }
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
