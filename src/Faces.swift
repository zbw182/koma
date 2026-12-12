// Face detection (Apple Vision), 5-point ArcFace alignment, CoreML ArcFace ResNet-50 embeddings,
// lean binary per-folder caching, persistent named people, and 3-stage clustering for filtering.
// Designed to stay lightweight: lazy + auto-unloading CoreML model, bounded 2-worker pool with
// autoreleasepool per photo, yields to active browsing, and stores avatar JPEGs only for cluster winners.
import Foundation
import AppKit
import CoreGraphics
import CoreML
import Vision
import CryptoKit
import ImageIO

// MARK: - Public UI models

struct PersonCluster: Identifiable {
    let id: String
    let savedID: UUID?
    let name: String?
    let photoPaths: Set<String>
    let avatar: NSImage
    let avatarJPEG: Data
    let representativeEmbeddings: [[Float]]

    var count: Int { photoPaths.count }
    var displayName: String { name ?? "" }
}

// MARK: - Persistence types (lean binary cache)

struct FaceBox: Codable {
    var x: Float
    var y: Float
    var w: Float
    var h: Float

    var cgRect: CGRect { CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h)) }
    init(_ r: CGRect) {
        self.x = Float(r.origin.x)
        self.y = Float(r.origin.y)
        self.w = Float(r.size.width)
        self.h = Float(r.size.height)
    }
}

struct CachedFace: Codable {
    var embeddingF16: Data       // 512 Float16 values (1024 bytes), L2-normalized
    var quality: Float           // capture quality * size score
    var box: FaceBox             // normalized Vision bounding box (for on-demand avatar crop)
}

struct CachedPhotoFaces: Codable {
    var size: Int64
    var mtime: Double
    var faces: [CachedFace]
}

struct FolderFaceCache: Codable {
    var photos: [String: CachedPhotoFaces]
    /// Keyed by "<photoPath>#<faceIndex>", storing ONLY the winning avatar JPEG per cluster (~3 KB each).
    var avatars: [String: Data]
}

struct SavedPerson: Codable, Identifiable {
    var id: UUID
    var name: String
    var embeddingsF16: [Data]    // up to 8 diverse L2-normalized embeddings
    var avatarJPEG: Data
}

// MARK: - Float16 packing & vector math

private enum Vec {
    static let dim = 512

    static func normalize(_ v: [Float]) -> [Float] {
        var sum: Float = 0
        for x in v { sum += x * x }
        let norm = sqrt(sum)
        guard norm > 1e-8 else { return v }
        let inv = 1.0 / norm
        return v.map { $0 * inv }
    }

    @inline(__always)
    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        let n = min(a.count, b.count)
        var s: Float = 0
        for i in 0..<n { s += a[i] * b[i] }
        return s
    }

    static func floatToHalf(_ f: Float) -> UInt16 {
        #if arch(arm64)
        return Float16(f).bitPattern
        #else
        let bits = f.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int((bits >> 23) & 0xFF) - 127 + 15
        let mant = bits & 0x007FFFFF
        if exp <= 0 {
            if exp < -10 { return sign }
            let m = (mant | 0x00800000) >> (1 - exp)
            return sign | UInt16((m + 0x00001000) >> 13)
        } else if exp >= 31 {
            return sign | 0x7C00
        }
        return sign | UInt16(exp << 10) | UInt16((mant + 0x00001000) >> 13)
        #endif
    }

    static func halfToFloat(_ h: UInt16) -> Float {
        #if arch(arm64)
        return Float(Float16(bitPattern: h))
        #else
        let sign = UInt32(h & 0x8000) << 16
        let exp = Int((h >> 10) & 0x1F)
        let mant = UInt32(h & 0x03FF)
        if exp == 0 {
            if mant == 0 { return Float(bitPattern: sign) }
            var m = mant
            var e = -14
            while (m & 0x0400) == 0 { m <<= 1; e -= 1 }
            return Float(bitPattern: sign | UInt32(e + 127) << 23 | ((m & 0x03FF) << 13))
        } else if exp == 31 {
            return Float(bitPattern: sign | 0x7F800000 | (mant << 13))
        }
        return Float(bitPattern: sign | UInt32(exp - 15 + 127) << 23 | (mant << 13))
        #endif
    }

    static func packF16(_ v: [Float]) -> Data {
        var out = Data(count: v.count * 2)
        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt16.self)
            for i in 0..<v.count { dst[i] = floatToHalf(v[i]) }
        }
        return out
    }

    static func unpackF16(_ d: Data) -> [Float] {
        let n = d.count / 2
        var out = [Float](repeating: 0, count: n)
        d.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: UInt16.self)
            for i in 0..<n { out[i] = halfToFloat(src[i]) }
        }
        return normalize(out)
    }

    static func average(_ vecs: [[Float]]) -> [Float] {
        guard let first = vecs.first else { return [] }
        var sum = [Float](repeating: 0, count: first.count)
        for v in vecs {
            for i in 0..<min(sum.count, v.count) { sum[i] += v[i] }
        }
        return normalize(sum)
    }
}

// MARK: - CoreML ArcFace ResNet-50 embedder + Vision detector (lazy load + idle unload)

final class FaceEngine {
    static let shared = FaceEngine()

    private let modelLock = NSLock()
    /// Serializes CoreML prediction so macOS allocates only a single ANE/MPS activation plan (~250 MB) instead of one per thread.
    private let inferLock = NSLock()
    private let modelURL: URL?
    private var model: MLModel?
    private var faceConstraint: MLImageConstraint?
    private var unloadWork: DispatchWorkItem?
    private let idleUnloadSeconds: TimeInterval = 20

    private let inputName = "face"
    private let outputName = "embedding"

    // Standard InsightFace / ArcFace 112x112 canonical 5-point landmarks (top-left origin):
    // viewer's left eye, viewer's right eye, nose tip, viewer's left mouth corner, viewer's right mouth corner.
    private static let arcFaceRef: [(Double, Double)] = [
        (38.2946, 51.6963),
        (73.5318, 51.5014),
        (56.0252, 71.7366),
        (41.5493, 92.3655),
        (70.7299, 92.2041),
    ]

    var isAvailable: Bool { modelURL != nil }

    private init() {
        self.modelURL = Self.findModelURL()
    }

    /// Lazily loads the CoreML model on first inference so cache-hit folders & idle browsing use 0 MB of CoreML RAM.
    private func acquireModel() -> (MLModel, MLImageConstraint?)? {
        modelLock.lock()
        defer { modelLock.unlock() }
        unloadWork?.cancel()
        unloadWork = nil
        if let m = model { return (m, faceConstraint) }
        guard let u = modelURL else { return nil }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        guard let m = try? MLModel(contentsOf: u, configuration: cfg) else { return nil }
        let c = m.modelDescription.inputDescriptionsByName[inputName]?.imageConstraint
        model = m
        faceConstraint = c
        return (m, c)
    }

    /// Schedules releasing the CoreML model after idleUnloadSeconds to reclaim ~150-250 MB of ANE/model buffers.
    func scheduleIdleUnload() {
        modelLock.lock()
        unloadWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.modelLock.lock()
            self.model = nil
            self.faceConstraint = nil
            self.unloadWork = nil
            self.modelLock.unlock()
        }
        unloadWork = work
        modelLock.unlock()
        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + idleUnloadSeconds, execute: work)
    }

    private static func findModelURL() -> URL? {
        for name in ["ArcFaceR50", "MobileFaceNet"] {
            if let u = Bundle.main.url(forResource: name, withExtension: "mlmodelc") {
                return u
            }
        }
        let exe = Bundle.main.executableURL?.deletingLastPathComponent()
        var candidates: [URL] = []
        for name in ["ArcFaceR50.mlmodelc", "MobileFaceNet.mlmodelc"] {
            if let e = exe { candidates.append(e.appendingPathComponent("../Resources/\(name)").standardizedFileURL) }
            candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("vendor/face-model/\(name)").standardizedFileURL)
            candidates.append(URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("koma/vendor/face-model/\(name)").standardizedFileURL)
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Detects faces in a photo, aligns each to 112x112, and computes ArcFace 512-d embeddings.
    /// Returns both the lean CachedFace records and transient avatar JPEGs for the caller to retain only for cluster winners.
    func analyze(ref: SourceRef, orientation: Int) -> [(face: CachedFace, thumbJPEG: Data)] {
        return autoreleasepool {
            guard let (model, constraint) = acquireModel() else { return [] }
            guard let decoded = ImageDecoder.thumbnail(ref, maxPixels: 1280) else { return [] }
            let needsRotate = ref.cr3 != nil && orientation != 1
            let upright = needsRotate ? Self.rotateUpright(decoded.image, orientation: orientation) : decoded.image
            return analyzeUpright(upright, model: model, constraint: constraint)
        }
    }

    /// Crops a 96x96 avatar JPEG on demand from a photo using a previously cached normalized box.
    func cropAvatarOnDemand(ref: SourceRef, orientation: Int, box: CGRect) -> Data? {
        return autoreleasepool {
            guard let decoded = ImageDecoder.thumbnail(ref, maxPixels: 1024) else { return nil }
            let needsRotate = ref.cr3 != nil && orientation != 1
            let upright = needsRotate ? Self.rotateUpright(decoded.image, orientation: orientation) : decoded.image
            return Self.cropAvatarJPEG(image: upright, box: box, size: 96)
        }
    }

    private func analyzeUpright(_ image: CGImage, model: MLModel, constraint: MLImageConstraint?) -> [(face: CachedFace, thumbJPEG: Data)] {
        let w = image.width, h = image.height
        guard w >= 64, h >= 64 else { return [] }

        let landmarksReq = VNDetectFaceLandmarksRequest()
        let qualityReq = VNDetectFaceCaptureQualityRequest()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        do {
            try handler.perform([landmarksReq, qualityReq])
        } catch {
            return []
        }

        guard let observations = landmarksReq.results, !observations.isEmpty else { return [] }
        let qualityObs = qualityReq.results ?? []

        var results: [(CachedFace, Data)] = []
        let minDim = Double(min(w, h))

        for obs in observations {
            guard obs.confidence >= 0.65 else { continue }
            let box = obs.boundingBox
            let facePxW = Double(box.width) * Double(w)
            let facePxH = Double(box.height) * Double(h)
            guard max(facePxW, facePxH) >= 28 else { continue }

            let aligned: CGImage?
            if let pts5 = Self.extractFivePoints(obs: obs, imgW: w, imgH: h) {
                aligned = Self.warpFace112(image: image, points5: pts5)
            } else {
                aligned = Self.cropFallback112(image: image, box: box)
            }
            guard let face112 = aligned,
                  let emb = embedWithFlipTTA(face112, with: model, constraint: constraint) else { continue }
            guard let thumb = Self.cropAvatarJPEG(image: image, box: box, size: 96) else { continue }

            var capQ: Float = 0.5
            var bestIoU: CGFloat = 0.25
            for q in qualityObs {
                let iou = Self.rectIoU(box, q.boundingBox)
                if iou > bestIoU, let v = q.faceCaptureQuality {
                    bestIoU = iou
                    capQ = v
                }
            }
            let sizeScore = Float(min(1.0, max(facePxW, facePxH) / (minDim * 0.25)))
            let quality = capQ * 0.7 + sizeScore * 0.3

            let cached = CachedFace(
                embeddingF16: Vec.packF16(emb),
                quality: quality,
                box: FaceBox(box)
            )
            results.append((cached, thumb))
        }
        return results
    }

    /// Horizontal flip test-time augmentation: averages original + mirrored embeddings for stronger pose invariance.
    private func embedWithFlipTTA(_ face112: CGImage, with model: MLModel, constraint: MLImageConstraint?) -> [Float]? {
        guard let e1 = embed(face112, with: model, constraint: constraint) else { return nil }
        guard let flipped = Self.flipHorizontal(face112),
              let e2 = embed(flipped, with: model, constraint: constraint) else { return e1 }
        return Vec.average([e1, e2])
    }

    private static func flipHorizontal(_ img: CGImage) -> CGImage? {
        let w = img.width, h = img.height
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.translateBy(x: CGFloat(w), y: 0)
        ctx.scaleBy(x: -1, y: 1)
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private func embed(_ face112: CGImage, with model: MLModel, constraint: MLImageConstraint?) -> [Float]? {
        let fv: MLFeatureValue
        if let constraint = constraint {
            guard let v = try? MLFeatureValue(cgImage: face112, constraint: constraint, options: nil) else { return nil }
            fv = v
        } else {
            guard let v = try? MLFeatureValue(cgImage: face112, pixelsWide: 112, pixelsHigh: 112,
                                              pixelFormatType: kCVPixelFormatType_32BGRA, options: nil) else { return nil }
            fv = v
        }
        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: fv]) else { return nil }
        inferLock.lock()
        let out = try? model.prediction(from: provider)
        inferLock.unlock()
        guard let arr = out?.featureValue(for: outputName)?.multiArrayValue else { return nil }

        let count = arr.count
        guard count == Vec.dim else { return nil }
        var vec = [Float](repeating: 0, count: count)
        switch arr.dataType {
        case .float16:
            let ptr = arr.dataPointer.bindMemory(to: UInt16.self, capacity: count)
            for i in 0..<count { vec[i] = Vec.halfToFloat(ptr[i]) }
        case .float32:
            let ptr = arr.dataPointer.bindMemory(to: Float.self, capacity: count)
            for i in 0..<count { vec[i] = ptr[i] }
        case .double:
            let ptr = arr.dataPointer.bindMemory(to: Double.self, capacity: count)
            for i in 0..<count { vec[i] = Float(ptr[i]) }
        default:
            for i in 0..<count { vec[i] = arr[i].floatValue }
        }
        return Vec.normalize(vec)
    }

    // MARK: - Orientation, 5-point extraction, similarity warp, and avatar crop

    private static func rotateUpright(_ img: CGImage, orientation: Int) -> CGImage {
        let w = img.width, h = img.height
        let swap = Orientation.swapsAxes(orientation)
        let outW = swap ? h : w
        let outH = swap ? w : h
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return img }
        ctx.interpolationQuality = .high
        ctx.translateBy(x: CGFloat(outW) / 2, y: CGFloat(outH) / 2)
        ctx.rotate(by: Orientation.angle(orientation))
        if orientation == 2 || orientation == 4 || orientation == 5 || orientation == 7 {
            ctx.scaleBy(x: -1, y: 1)
        }
        ctx.draw(img, in: CGRect(x: -CGFloat(w) / 2, y: -CGFloat(h) / 2, width: CGFloat(w), height: CGFloat(h)))
        return ctx.makeImage() ?? img
    }

    private static func extractFivePoints(obs: VNFaceObservation, imgW: Int, imgH: Int) -> [(Double, Double)]? {
        guard let lm = obs.landmarks else { return nil }
        let box = obs.boundingBox

        func toPx(_ p: CGPoint) -> (Double, Double) {
            let nx = Double(box.origin.x + p.x * box.size.width)
            let ny = Double(box.origin.y + p.y * box.size.height)
            return (nx * Double(imgW), (1.0 - ny) * Double(imgH))
        }

        func centroid(_ region: VNFaceLandmarkRegion2D?) -> (Double, Double)? {
            guard let pts = region?.normalizedPoints, !pts.isEmpty else { return nil }
            var sx = 0.0, sy = 0.0
            for p in pts {
                let (x, y) = toPx(p)
                sx += x; sy += y
            }
            return (sx / Double(pts.count), sy / Double(pts.count))
        }

        guard var leftEye = centroid(lm.leftPupil) ?? centroid(lm.leftEye),
              var rightEye = centroid(lm.rightPupil) ?? centroid(lm.rightEye) else { return nil }
        if leftEye.0 > rightEye.0 { swap(&leftEye, &rightEye) }

        let noseTip: (Double, Double)
        if let crest = lm.noseCrest?.normalizedPoints, let last = crest.last {
            noseTip = toPx(last)
        } else if let c = centroid(lm.nose) {
            noseTip = c
        } else {
            return nil
        }

        guard let lips = lm.outerLips?.normalizedPoints, lips.count >= 2 else { return nil }
        let lipPx = lips.map(toPx)
        guard let leftMouth = lipPx.min(by: { $0.0 < $1.0 }),
              let rightMouth = lipPx.max(by: { $0.0 < $1.0 }) else { return nil }

        let eyeDist = hypot(rightEye.0 - leftEye.0, rightEye.1 - leftEye.1)
        guard eyeDist > 4 else { return nil }
        return [leftEye, rightEye, noseTip, leftMouth, rightMouth]
    }

    private static func warpFace112(image: CGImage, points5: [(Double, Double)]) -> CGImage? {
        let n = Double(points5.count)
        let ref = arcFaceRef
        var mx = 0.0, my = 0.0, ux = 0.0, uy = 0.0
        for i in 0..<points5.count {
            mx += points5[i].0; my += points5[i].1
            ux += ref[i].0;     uy += ref[i].1
        }
        mx /= n; my /= n; ux /= n; uy /= n

        var denom = 0.0, numA = 0.0, numB = 0.0
        for i in 0..<points5.count {
            let sx = points5[i].0 - mx, sy = points5[i].1 - my
            let dx = ref[i].0 - ux,     dy = ref[i].1 - uy
            denom += sx * sx + sy * sy
            numA += sx * dx + sy * dy
            numB += sx * dy - sy * dx
        }
        guard denom > 1e-6 else { return nil }
        let a = numA / denom
        let b = numB / denom
        let tx = ux - (a * mx - b * my)
        let ty = uy - (b * mx + a * my)

        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: 112, height: 112, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.translateBy(x: 0, y: 112)
        ctx.scaleBy(x: 1, y: -1)
        ctx.concatenate(CGAffineTransform(a: a, b: b, c: -b, d: a, tx: tx, ty: ty))
        ctx.translateBy(x: 0, y: CGFloat(image.height))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    private static func cropFallback112(image: CGImage, box: CGRect) -> CGImage? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let cx = (box.origin.x + box.size.width / 2) * w
        let cy = (1 - (box.origin.y + box.size.height / 2)) * h
        let side = max(box.size.width * w, box.size.height * h) * 1.25
        let rect = CGRect(x: cx - side / 2, y: cy - side / 2, width: side, height: side)
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard rect.width >= 8, rect.height >= 8, let cropped = image.cropping(to: rect) else { return nil }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: 112, height: 112, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: 112, height: 112))
        return ctx.makeImage()
    }

    private static func cropAvatarJPEG(image: CGImage, box: CGRect, size: Int) -> Data? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let cx = (box.origin.x + box.size.width / 2) * w
        let cy = (1 - (box.origin.y + box.size.height * 0.56)) * h
        let side = max(box.size.width * w, box.size.height * h) * 1.55
        let rect = CGRect(x: cx - side / 2, y: cy - side / 2, width: side, height: side)
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard rect.width >= 8, rect.height >= 8, let cropped = image.cropping(to: rect) else { return nil }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        let scale = max(CGFloat(size) / CGFloat(cropped.width), CGFloat(size) / CGFloat(cropped.height))
        let dw = CGFloat(cropped.width) * scale
        let dh = CGFloat(cropped.height) * scale
        ctx.draw(cropped, in: CGRect(x: (CGFloat(size) - dw) / 2, y: (CGFloat(size) - dh) / 2, width: dw, height: dh))
        guard let outImg = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, outImg, [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private static func rectIoU(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        if inter.isNull { return 0 }
        let ia = inter.width * inter.height
        let ua = a.width * a.height + b.width * b.height - ia
        return ua > 0 ? ia / ua : 0
    }
}

// MARK: - Lean binary per-folder face scan cache & persistent named people

final class FaceStore {
    static let cacheVersion = 3

    private static var cacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Koma/faces", isDirectory: true)
    }

    private static var peopleFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Koma/people_v2.plist")
    }

    static func cacheFile(for roots: [URL]) -> URL {
        let key = "v\(cacheVersion)|" + roots.map { $0.standardizedFileURL.path }.sorted().joined(separator: "|")
        let name = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return cacheDirectory.appendingPathComponent(name + ".bplist")
    }

    static func loadFolderCache(roots: [URL]) -> FolderFaceCache {
        let f = cacheFile(for: roots)
        guard let d = try? Data(contentsOf: f),
              let cache = try? PropertyListDecoder().decode(FolderFaceCache.self, from: d) else {
            return FolderFaceCache(photos: [:], avatars: [:])
        }
        return cache
    }

    static func saveFolderCache(_ cache: FolderFaceCache, roots: [URL]) {
        let f = cacheFile(for: roots)
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        guard let d = try? enc.encode(cache) else { return }
        try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: f, options: .atomic)
    }

    static func loadSavedPeople() -> [SavedPerson] {
        guard let d = try? Data(contentsOf: peopleFile),
              let list = try? PropertyListDecoder().decode([SavedPerson].self, from: d) else { return [] }
        return list
    }

    static func savePeople(_ list: [SavedPerson]) {
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        guard let d = try? enc.encode(list) else { return }
        try? FileManager.default.createDirectory(at: peopleFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: peopleFile, options: .atomic)
    }
}

// MARK: - Clustering & Background Coordinator

final class FaceCoordinator {
    /// Cosine similarity thresholds for ArcFace ResNet-50 (WebFace600K) + flip-TTA.
    static let savedRepThreshold: Float = 0.38
    static let savedCentroidThreshold: Float = 0.36
    static let clusterCentroidThreshold: Float = 0.36
    static let clusterAvgLinkThreshold: Float = 0.30
    static let clusterMaxLinkThreshold: Float = 0.38
    static let singletonAssignThreshold: Float = 0.34

    /// Keep background workers modest (2) so culling stays snappy and peak RAM stays low.
    private let workerCount = 2
    /// Delay uncached background scanning slightly so initial grid thumbnails load uncontested.
    private let startDelaySeconds: TimeInterval = 1.2
    /// Throttle incremental UI clustering during a scan while updating progress text smoothly.
    private let clusterUpdateIntervalMs: Double = 3500
    private let statusUpdateIntervalMs: Double = 400

    private let lock = NSLock()
    private var scanToken = 0
    private var currentRoots: [URL] = []
    private var faceMap: [String: CachedPhotoFaces] = [:]
    /// Cached avatar JPEGs keyed by "<photoPath>#<faceIndex>" (only retained for cluster winners when persisted).
    private var avatarJPEGs: [String: Data] = [:]
    /// Cached decoded NSImages keyed by "<photoPath>#<faceIndex>" so SwiftUI does not re-decode on every update.
    private var avatarImages: [String: NSImage] = [:]
    /// Minimal lookup to crop an avatar on demand if a cluster winner didn't have its JPEG persisted.
    private var photoRefs: [String: (ref: SourceRef, orientation: Int)] = [:]
    private var savedPeople: [SavedPerson] = []
    private var hiddenIDs: Set<String> = []
    private var manualMerges: [String: String] = [:]

    var isBrowsingBusy: (() -> Bool)?
    var onUpdate: (([PersonCluster], String?) -> Void)?
    var onStatus: ((String?) -> Void)?

    init() {
        savedPeople = FaceStore.loadSavedPeople()
    }

    func reset() {
        lock.lock()
        scanToken += 1
        currentRoots = []
        faceMap = [:]
        avatarJPEGs = [:]
        avatarImages = [:]
        photoRefs = [:]
        hiddenIDs = []
        manualMerges = [:]
        lock.unlock()
        FaceEngine.shared.scheduleIdleUnload()
    }

    func startScan(photos: [Photo], roots: [URL], forceRescan: Bool = false, delayStart: Bool = true) {
        guard FaceEngine.shared.isAvailable, !photos.isEmpty else {
            DispatchQueue.main.async { self.onUpdate?([], nil) }
            return
        }

        struct Item {
            let path: String
            let ref: SourceRef
            let orientation: Int
        }
        let items = photos.map { Item(path: $0.url.standardizedFileURL.path, ref: $0.ref, orientation: $0.orientation) }
        var refMap: [String: (SourceRef, Int)] = [:]
        for it in items { refMap[it.path] = (it.ref, it.orientation) }

        let token: Int
        lock.lock()
        scanToken += 1
        token = scanToken
        currentRoots = roots
        faceMap = [:]
        avatarJPEGs = [:]
        avatarImages = [:]
        photoRefs = refMap
        hiddenIDs = []
        manualMerges = [:]
        lock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let cached = forceRescan ? FolderFaceCache(photos: [:], avatars: [:]) : FaceStore.loadFolderCache(roots: roots)
            var currentMap: [String: CachedPhotoFaces] = [:]
            var pending: [(Item, Int64, Double)] = []

            for it in items {
                guard self.isCurrent(token) else { return }
                let vals = try? it.ref.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let size = Int64(vals?.fileSize ?? 0)
                let mtime = vals?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
                if let hit = cached.photos[it.path], hit.size == size, abs(hit.mtime - mtime) < 1.0 {
                    currentMap[it.path] = hit
                } else {
                    pending.append((it, size, mtime))
                }
            }

            self.lock.lock()
            guard self.scanToken == token else { self.lock.unlock(); return }
            self.faceMap = currentMap
            self.avatarJPEGs = cached.avatars
            self.lock.unlock()

            let (initialClusters, _) = self.computeClustersSnapshot(token: token)
            let total = items.count
            let alreadyDone = total - pending.count
            let status: String? = pending.isEmpty ? nil : "Scanning faces \(alreadyDone) / \(total)…"
            DispatchQueue.main.async {
                guard self.isCurrent(token) else { return }
                self.onUpdate?(initialClusters, status)
            }

            // 100% cache hit: never even load the CoreML model!
            guard !pending.isEmpty else { return }

            // Give the initial grid thumbnail burst a head start before launching Vision + CoreML
            if delayStart {
                let waitUntil = Date(timeIntervalSinceNow: self.startDelaySeconds)
                while Date() < waitUntil {
                    if !self.isCurrent(token) { return }
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }

            // Bounded pull-based worker pool (avoids queueing N closures into OperationQueue)
            let idxLock = NSLock()
            var nextIdx = 0
            var completed = alreadyDone
            var lastUIUpdate = nowMs()
            var lastClusterUpdate = nowMs()
            let workers = min(self.workerCount, pending.count)
            let group = DispatchGroup()

            for _ in 0..<workers {
                group.enter()
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    defer { group.leave() }
                    guard let self = self else { return }
                    while self.isCurrent(token) {
                        // Yield briefly while the user is actively browsing / zooming
                        if let busy = self.isBrowsingBusy {
                            var waited = 0
                            while busy() && waited < 18 && self.isCurrent(token) {
                                Thread.sleep(forTimeInterval: 0.08)
                                waited += 1
                            }
                        }
                        if !self.isCurrent(token) { return }

                        idxLock.lock()
                        let i = nextIdx
                        nextIdx += 1
                        idxLock.unlock()
                        if i >= pending.count { return }

                        let (item, size, mtime) = pending[i]
                        let detected = FaceEngine.shared.analyze(ref: item.ref, orientation: item.orientation)
                        let entry = CachedPhotoFaces(size: size, mtime: mtime, faces: detected.map(\.face))

                        self.lock.lock()
                        if self.scanToken != token { self.lock.unlock(); return }
                        self.faceMap[item.path] = entry
                        for (fi, d) in detected.enumerated() {
                            self.avatarJPEGs["\(item.path)#\(fi)"] = d.thumbJPEG
                        }
                        self.lock.unlock()

                        var shouldRecluster = false
                        var shouldUpdateStatus = false
                        var doneCount = 0
                        idxLock.lock()
                        completed += 1
                        doneCount = completed
                        let now = nowMs()
                        if doneCount < total {
                            if now - lastClusterUpdate >= self.clusterUpdateIntervalMs {
                                lastClusterUpdate = now
                                lastUIUpdate = now
                                shouldRecluster = true
                            } else if now - lastUIUpdate >= self.statusUpdateIntervalMs {
                                lastUIUpdate = now
                                shouldUpdateStatus = true
                            }
                        }
                        idxLock.unlock()

                        if shouldRecluster {
                            let (clusters, _) = self.computeClustersSnapshot(token: token)
                            guard self.isCurrent(token) else { return }
                            let st = "Scanning faces \(doneCount) / \(total)…"
                            DispatchQueue.main.async {
                                guard self.isCurrent(token) else { return }
                                self.onUpdate?(clusters, st)
                            }
                        } else if shouldUpdateStatus {
                            let st = "Scanning faces \(doneCount) / \(total)…"
                            DispatchQueue.main.async {
                                guard self.isCurrent(token) else { return }
                                self.onStatus?(st)
                            }
                        }
                    }
                }
            }

            group.wait()
            guard self.isCurrent(token) else { return }

            let (finalClusters, winningAvatars) = self.computeClustersSnapshot(token: token)
            self.lock.lock()
            guard self.scanToken == token else { self.lock.unlock(); return }
            // Prune transient non-winning avatar JPEGs from RAM and persist ONLY winning cluster avatars
            self.avatarJPEGs = winningAvatars
            self.avatarImages = self.avatarImages.filter { winningAvatars[$0.key] != nil }
            let cacheToSave = FolderFaceCache(photos: self.faceMap, avatars: winningAvatars)
            self.lock.unlock()

            FaceStore.saveFolderCache(cacheToSave, roots: roots)
            FaceEngine.shared.scheduleIdleUnload()

            DispatchQueue.main.async {
                guard self.isCurrent(token) else { return }
                self.onUpdate?(finalClusters, nil)
            }
        }
    }

    private func isCurrent(_ token: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return scanToken == token
    }

    // MARK: - People management (name, rename, forget, merge, hide)

    func nameCluster(_ cluster: PersonCluster, as rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        lock.lock()
        let token = scanToken
        let newPacked = cluster.representativeEmbeddings.map { Vec.packF16($0) }
        if let idx = savedPeople.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            savedPeople[idx].embeddingsF16 = Self.mergeEmbeddings(savedPeople[idx].embeddingsF16, adding: newPacked)
        } else if let sid = cluster.savedID, let idx = savedPeople.firstIndex(where: { $0.id == sid }) {
            savedPeople[idx].name = name
        } else {
            savedPeople.append(SavedPerson(
                id: UUID(),
                name: name,
                embeddingsF16: Array(newPacked.prefix(8)),
                avatarJPEG: cluster.avatarJPEG
            ))
        }
        let peopleToSave = savedPeople
        lock.unlock()
        FaceStore.savePeople(peopleToSave)
        let (clusters, _) = computeClustersSnapshot(token: token)
        DispatchQueue.main.async { self.onUpdate?(clusters, nil) }
    }

    func forgetSavedPerson(id: UUID) {
        lock.lock()
        let token = scanToken
        savedPeople.removeAll { $0.id == id }
        let peopleToSave = savedPeople
        lock.unlock()
        FaceStore.savePeople(peopleToSave)
        let (clusters, _) = computeClustersSnapshot(token: token)
        DispatchQueue.main.async { self.onUpdate?(clusters, nil) }
    }

    func mergeCluster(_ source: PersonCluster, into target: PersonCluster) {
        guard source.id != target.id else { return }
        lock.lock()
        let token = scanToken
        if let tid = target.savedID, let tIdx = savedPeople.firstIndex(where: { $0.id == tid }) {
            let srcPacked = source.representativeEmbeddings.map { Vec.packF16($0) }
            savedPeople[tIdx].embeddingsF16 = Self.mergeEmbeddings(savedPeople[tIdx].embeddingsF16, adding: srcPacked)
            if let sid = source.savedID, sid != tid {
                savedPeople.removeAll { $0.id == sid }
            }
            let peopleToSave = savedPeople
            lock.unlock()
            FaceStore.savePeople(peopleToSave)
            let (clusters, _) = computeClustersSnapshot(token: token)
            DispatchQueue.main.async { self.onUpdate?(clusters, nil) }
            return
        }
        manualMerges[source.id] = target.id
        lock.unlock()
        let (clusters, _) = computeClustersSnapshot(token: token)
        DispatchQueue.main.async { self.onUpdate?(clusters, nil) }
    }

    func hideCluster(_ cluster: PersonCluster) {
        lock.lock()
        let token = scanToken
        hiddenIDs.insert(cluster.id)
        lock.unlock()
        let (clusters, _) = computeClustersSnapshot(token: token)
        DispatchQueue.main.async { self.onUpdate?(clusters, nil) }
    }

    private static func mergeEmbeddings(_ existing: [Data], adding: [Data], maxCount: Int = 8) -> [Data] {
        var kept = existing.map { Vec.unpackF16($0) }
        for d in adding {
            let v = Vec.unpackF16(d)
            let tooClose = kept.contains { Vec.dot($0, v) > 0.85 }
            if !tooClose { kept.append(v) }
            if kept.count >= maxCount { break }
        }
        return kept.prefix(maxCount).map { Vec.packF16($0) }
    }

    // MARK: - Off-lock clustering engine

    private struct FaceSample {
        let key: String              // "<photoPath>#<faceIndex>"
        let photoPath: String
        let embedding: [Float]
        let quality: Float
        let box: FaceBox
    }

    /// Takes a fast snapshot under lock, then runs clustering & avatar lookup off-lock so workers never stall.
    private func computeClustersSnapshot(token: Int) -> ([PersonCluster], [String: Data]) {
        lock.lock()
        guard scanToken == token else { lock.unlock(); return ([], [:]) }
        let mapSnap = faceMap
        let savedSnap = savedPeople
        let hiddenSnap = hiddenIDs
        let mergeSnap = manualMerges
        let jpegSnap = avatarJPEGs
        let imgSnap = avatarImages
        let refSnap = photoRefs
        lock.unlock()

        var allSamples: [FaceSample] = []
        allSamples.reserveCapacity(mapSnap.count)
        for (path, entry) in mapSnap {
            for (fi, f) in entry.faces.enumerated() {
                allSamples.append(FaceSample(
                    key: "\(path)#\(fi)",
                    photoPath: path,
                    embedding: Vec.unpackF16(f.embeddingF16),
                    quality: f.quality,
                    box: f.box
                ))
            }
        }
        guard !allSamples.isEmpty else { return ([], [:]) }

        // 1. Match against saved named people
        let savedUnpacked: [(person: SavedPerson, vecs: [[Float]], centroid: [Float])] = savedSnap.map { p in
            let vecs = p.embeddingsF16.map { Vec.unpackF16($0) }
            return (p, vecs, Vec.average(vecs))
        }

        var matchedBySaved: [UUID: [FaceSample]] = [:]
        var unmatched: [FaceSample] = []

        for s in allSamples {
            var bestID: UUID?
            var bestScore: Float = 0
            for sp in savedUnpacked {
                var maxSim: Float = -1
                for v in sp.vecs {
                    let sim = Vec.dot(s.embedding, v)
                    if sim > maxSim { maxSim = sim }
                }
                let centSim = sp.centroid.isEmpty ? -1 : Vec.dot(s.embedding, sp.centroid)
                let matched = maxSim >= Self.savedRepThreshold || centSim >= Self.savedCentroidThreshold
                let score = max(maxSim, centSim)
                if matched && score > bestScore {
                    bestScore = score
                    bestID = sp.person.id
                }
            }
            if let bid = bestID {
                matchedBySaved[bid, default: []].append(s)
            } else {
                unmatched.append(s)
            }
        }

        // 2. Cluster unmatched faces
        let unnamedGroups = Self.clusterFaces(unmatched)

        var clusters: [PersonCluster] = []
        var winningJPEGs: [String: Data] = [:]
        var newDecodedImages: [String: NSImage] = [:]

        func resolveAvatar(for best: FaceSample, fallbackJPEG: Data? = nil) -> (NSImage, Data) {
            var jpeg = jpegSnap[best.key]
            if jpeg == nil, let info = refSnap[best.photoPath] {
                jpeg = FaceEngine.shared.cropAvatarOnDemand(ref: info.ref, orientation: info.orientation, box: best.box.cgRect)
            }
            let data = jpeg ?? fallbackJPEG ?? Data()
            if !data.isEmpty { winningJPEGs[best.key] = data }
            if let cachedImg = imgSnap[best.key] {
                return (cachedImg, data)
            }
            let img = NSImage(data: data) ?? fallbackJPEG.flatMap(NSImage.init(data:)) ?? NSImage()
            newDecodedImages[best.key] = img
            return (img, data)
        }

        for sp in savedUnpacked {
            guard let samples = matchedBySaved[sp.person.id], !samples.isEmpty else { continue }
            let cid = "saved:\(sp.person.id.uuidString)"
            if hiddenSnap.contains(cid) { continue }
            let best = samples.max(by: { $0.quality < $1.quality })!
            let (img, avatarData) = resolveAvatar(for: best, fallbackJPEG: sp.person.avatarJPEG)
            clusters.append(PersonCluster(
                id: cid,
                savedID: sp.person.id,
                name: sp.person.name,
                photoPaths: Set(samples.map(\.photoPath)),
                avatar: img,
                avatarJPEG: avatarData,
                representativeEmbeddings: Self.pickRepresentatives(samples)
            ))
        }

        var rawUnnamed: [(id: String, samples: [FaceSample])] = unnamedGroups.compactMap { group in
            guard !group.isEmpty else { return nil }
            let anchor = group.map(\.key).min() ?? ""
            let cid = "cluster:" + SHA256.hash(data: Data(anchor.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
            return (cid, group)
        }

        if !mergeSnap.isEmpty {
            var byID: [String: [FaceSample]] = [:]
            for (cid, samples) in rawUnnamed {
                var target = cid
                var seen: Set<String> = []
                while let next = mergeSnap[target], !seen.contains(next) {
                    seen.insert(target)
                    target = next
                }
                byID[target, default: []].append(contentsOf: samples)
            }
            rawUnnamed = byID.map { ($0.key, $0.value) }
        }

        for (cid, samples) in rawUnnamed {
            if hiddenSnap.contains(cid) { continue }
            let best = samples.max(by: { $0.quality < $1.quality })!
            let (img, avatarData) = resolveAvatar(for: best)
            clusters.append(PersonCluster(
                id: cid,
                savedID: nil,
                name: nil,
                photoPaths: Set(samples.map(\.photoPath)),
                avatar: img,
                avatarJPEG: avatarData,
                representativeEmbeddings: Self.pickRepresentatives(samples)
            ))
        }

        if !newDecodedImages.isEmpty {
            lock.lock()
            if scanToken == token {
                for (k, v) in newDecodedImages { avatarImages[k] = v }
                for (k, v) in winningJPEGs { avatarJPEGs[k] = v }
            }
            lock.unlock()
        }

        clusters.sort { a, b in
            if (a.name != nil) != (b.name != nil) { return a.name != nil }
            if a.count != b.count { return a.count > b.count }
            return (a.name ?? a.id) < (b.name ?? b.id)
        }
        return (clusters, winningJPEGs)
    }

    /// Three-stage clustering:
    /// 1) High-precision quality-weighted seeding (0.48)
    /// 2) Agglomerative centroid merge (>= 0.36) guarded by average linkage (>= 0.30) & max link (>= 0.38)
    /// 3) Singleton absorption into clearly-matching multi-photo clusters (>= 0.34 with >= 0.06 margin)
    private static func clusterFaces(_ samples: [FaceSample]) -> [[FaceSample]] {
        guard !samples.isEmpty else { return [] }
        let sorted = samples.sorted { $0.quality > $1.quality }

        struct Group {
            var members: [FaceSample]
            var centroid: [Float]

            mutating func recomputeCentroid() {
                guard let first = members.first else { return }
                var sum = [Float](repeating: 0, count: first.embedding.count)
                for m in members {
                    let w = max(0.25, m.quality)
                    for i in 0..<sum.count { sum[i] += m.embedding[i] * w }
                }
                centroid = Vec.normalize(sum)
            }
        }

        // Stage 1: tight initial seeding
        var groups: [Group] = []
        let seedThresh: Float = 0.48
        for s in sorted {
            var bestIdx = -1
            var bestSim: Float = seedThresh
            for i in 0..<groups.count {
                let sim = Vec.dot(s.embedding, groups[i].centroid)
                if sim > bestSim {
                    bestSim = sim
                    bestIdx = i
                }
            }
            if bestIdx >= 0 {
                groups[bestIdx].members.append(s)
                groups[bestIdx].recomputeCentroid()
            } else {
                groups.append(Group(members: [s], centroid: s.embedding))
            }
        }

        // Stage 2: agglomerative centroid merge with anti-chaining linkage guards
        while groups.count > 1 {
            var bestI = -1, bestJ = -1
            var bestCentSim: Float = Self.clusterCentroidThreshold
            for i in 0..<groups.count {
                for j in (i + 1)..<groups.count {
                    let cSim = Vec.dot(groups[i].centroid, groups[j].centroid)
                    if cSim < bestCentSim { continue }
                    let a = groups[i].members.prefix(16)
                    let b = groups[j].members.prefix(16)
                    var sum: Float = 0
                    var maxSim: Float = -1
                    for x in a {
                        for y in b {
                            let sim = Vec.dot(x.embedding, y.embedding)
                            sum += sim
                            if sim > maxSim { maxSim = sim }
                        }
                    }
                    let avg = sum / Float(a.count * b.count)
                    if avg >= Self.clusterAvgLinkThreshold && maxSim >= Self.clusterMaxLinkThreshold {
                        bestCentSim = cSim
                        bestI = i
                        bestJ = j
                    }
                }
            }
            if bestI < 0 { break }
            groups[bestI].members.append(contentsOf: groups[bestJ].members)
            groups[bestI].recomputeCentroid()
            groups.remove(at: bestJ)
        }

        // Stage 3: absorb single-photo outliers into clearly-matching multi-photo clusters
        let multiIndices = groups.indices.filter { groups[$0].members.count >= 2 }
        if !multiIndices.isEmpty {
            var absorbed = Set<Int>()
            for i in groups.indices where groups[i].members.count == 1 {
                let emb = groups[i].members[0].embedding
                var bestIdx = -1
                var bestSim: Float = -1
                var secondSim: Float = -1
                for m in multiIndices {
                    let sim = Vec.dot(emb, groups[m].centroid)
                    if sim > bestSim {
                        secondSim = bestSim
                        bestSim = sim
                        bestIdx = m
                    } else if sim > secondSim {
                        secondSim = sim
                    }
                }
                if bestIdx >= 0 && bestSim >= Self.singletonAssignThreshold &&
                    (bestSim >= 0.38 || (bestSim - max(0, secondSim)) >= 0.06) {
                    groups[bestIdx].members.append(groups[i].members[0])
                    groups[bestIdx].recomputeCentroid()
                    absorbed.insert(i)
                }
            }
            if !absorbed.isEmpty {
                groups = groups.enumerated().compactMap { absorbed.contains($0.offset) ? nil : $0.element }
            }
        }

        return groups.map(\.members)
    }

    private static func pickRepresentatives(_ samples: [FaceSample], maxCount: Int = 6) -> [[Float]] {
        let sorted = samples.sorted { $0.quality > $1.quality }
        var reps: [[Float]] = []
        for s in sorted {
            if reps.isEmpty || !reps.contains(where: { Vec.dot($0, s.embedding) > 0.85 }) {
                reps.append(s.embedding)
            }
            if reps.count >= maxCount { break }
        }
        return reps
    }

    /// CLI test helper: `--test-faces <folder> [maxPhotos]` scans a folder and prints detected clusters, timing, and peak RSS.
    static func cliTest(_ args: [String]) -> Int32 {
        guard let path = args.first else {
            print("usage: --test-faces <folder> [maxPhotos]")
            return 2
        }
        let maxPhotos = args.count > 1 ? (Int(args[1]) ?? 50) : 50
        let root = URL(fileURLWithPath: path)
        print("Model available:", FaceEngine.shared.isAvailable)
        let t0 = nowMs()
        let files = Scanner.collectFiles([root])
        let groups = Array(Scanner.group(files).prefix(maxPhotos))
        let photos = Scanner.load(groups, onCard: false, progress: { _ in })
        print("Loaded \(photos.count) photos in \(Int(nowMs() - t0)) ms")

        let t1 = nowMs()
        let coord = FaceCoordinator()
        var done = false
        var finalClusters: [PersonCluster] = []
        coord.onUpdate = { clusters, status in
            if status == nil {
                finalClusters = clusters
                done = true
            }
        }
        coord.startScan(photos: photos, roots: [root], forceRescan: true, delayStart: false)
        let deadline = Date(timeIntervalSinceNow: 120)
        while !done && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        let dt = nowMs() - t1
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        let peakMB = Double(ru.ru_maxrss) / (1024 * 1024)
        print(String(format: "Scanned %d photos in %.2f s (%.0f ms/photo, peak RSS %.0f MB) -> %d people clusters",
                     photos.count, dt / 1000.0, dt / Double(max(1, photos.count)), peakMB, finalClusters.count))
        for (i, c) in finalClusters.prefix(15).enumerated() {
            let sampleFiles = c.photoPaths.sorted().prefix(3).map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", ")
            print("  #\(i + 1) [\(c.id)] name=\(c.name ?? "-") photos=\(c.count) e.g. \(sampleFiles)")
        }
        let cachePath = FaceStore.cacheFile(for: [root]).path
        if let attrs = try? FileManager.default.attributesOfItem(atPath: cachePath), let sz = attrs[.size] as? Int64 {
            print(String(format: "Binary cache size: %.1f KB", Double(sz) / 1024.0))
        }
        return 0
    }
}
