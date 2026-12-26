// Slate Media Ingest for Koma: auto-detects Sony photo & cinema cards (A1 II, FX5, FX3, FX6, etc.),
// separates media by camera, photos under RAWS/, video under RAW/<fps> or SLOG3/<fps>, skips already
// imported files in ~/Documents/Media, copies in parallel with SHA-256 verification, and auto-ejects.
import AppKit
import CryptoKit
import Foundation
import SwiftUI

// MARK: - Models

enum SlateMediaKind: String {
    case photo
    case video
}

struct SlateVideoMeta {
    let modelRaw: String
    let camera: String
    let codec: String
    let gamma: String
    let captureFps: String
    let formatFps: String
    let lutFile: String
}

struct SlateItem: Identifiable {
    let id = UUID()
    let volume: URL
    let camera: String
    let cameraRaw: String
    let kind: SlateMediaKind
    let category: String          // "RAWS", "RAW", "SLOG3", "REC709", etc.
    let fpsLabel: String?         // "24fps", "60fps", "120fps", or nil for photos
    let srcURL: URL
    let sidecarURL: URL?
    let clipFolderName: String?   // e.g. "A004C001_2612193E" for FX5 CINE clips
    let sizeBytes: Int64
    let sidecarBytes: Int64
    let modDate: Date?
    var alreadyImportedAt: String?

    var totalBytes: Int64 { sizeBytes + sidecarBytes }
    var fileCount: Int { sidecarURL != nil ? 2 : 1 }

    func destPaths(in shootDir: URL) -> (media: URL, sidecar: URL?) {
        if kind == .photo {
            let dir = shootDir.appendingPathComponent(camera).appendingPathComponent(category)
            return (dir.appendingPathComponent(srcURL.lastPathComponent), nil)
        }
        var dir = shootDir.appendingPathComponent(camera).appendingPathComponent(category)
        if let fps = fpsLabel, !fps.isEmpty {
            dir = dir.appendingPathComponent(fps)
        }
        if let clipFolder = clipFolderName, !clipFolder.isEmpty {
            dir = dir.appendingPathComponent(clipFolder)
        }
        let media = dir.appendingPathComponent(srcURL.lastPathComponent)
        let sidecar = sidecarURL.map { dir.appendingPathComponent($0.lastPathComponent) }
        return (media, sidecar)
    }
}

struct SlateCardScan: Identifiable {
    let volume: URL
    var cameras: [String] = []
    var items: [SlateItem] = []
    var errors: [String] = []

    var id: String { volume.path }
    var totalBytes: Int64 { items.reduce(0) { $0 + $1.totalBytes } }
}

struct SlateBucketSummary: Identifiable {
    let id: String
    let camera: String
    let bucket: String
    let kind: SlateMediaKind
    let count: Int
    let sidecars: Int
    let clipFolders: Bool
    let totalBytes: Int64
    let sampleNames: [String]
}

struct SlatePlan {
    let mediaRoot: URL
    let cards: [SlateCardScan]
    let itemsToCopy: [SlateItem]
    let itemsSkipped: [SlateItem]
    let diskFreeBytes: Int64
    let inferredDate: String

    var totalCopyBytes: Int64 { itemsToCopy.reduce(0) { $0 + $1.totalBytes } }
    var totalCopyFiles: Int { itemsToCopy.reduce(0) { $0 + $1.fileCount } }
    var totalSkippedBytes: Int64 { itemsSkipped.reduce(0) { $0 + $1.totalBytes } }
    var hasEnoughSpace: Bool { diskFreeBytes > totalCopyBytes }
    var unreadableCards: [SlateCardScan] { cards.filter { !$0.errors.isEmpty } }

    var groupedBuckets: [SlateBucketSummary] {
        struct Acc {
            var kind: SlateMediaKind
            var count = 0
            var sidecars = 0
            var clipFolders = false
            var bytes: Int64 = 0
            var names: [String] = []
        }
        var map: [String: (cam: String, bucket: String, acc: Acc)] = [:]
        for item in itemsToCopy {
            let bucket = item.kind == .photo ? item.category : "\(item.category)/\(item.fpsLabel ?? "unknown_fps")"
            let key = "\(item.camera)|\(bucket)"
            var entry = map[key] ?? (item.camera, bucket, Acc(kind: item.kind))
            entry.acc.count += 1
            if item.sidecarURL != nil { entry.acc.sidecars += 1 }
            if item.clipFolderName != nil { entry.acc.clipFolders = true }
            entry.acc.bytes += item.totalBytes
            if entry.acc.names.count < 6 {
                entry.acc.names.append(item.srcURL.lastPathComponent)
            }
            map[key] = entry
        }
        return map.values.map {
            SlateBucketSummary(
                id: "\($0.cam)/\($0.bucket)",
                camera: $0.cam,
                bucket: $0.bucket,
                kind: $0.acc.kind,
                count: $0.acc.count,
                sidecars: $0.acc.sidecars,
                clipFolders: $0.acc.clipFolders,
                totalBytes: $0.acc.bytes,
                sampleNames: $0.acc.names
            )
        }.sorted { a, b in
            if a.camera != b.camera { return a.camera < b.camera }
            return SlateMetadata.bucketSortKey(a.bucket) < SlateMetadata.bucketSortKey(b.bucket)
        }
    }

    var skippedFolders: [String] {
        Array(Set(itemsSkipped.compactMap { $0.alreadyImportedAt })).sorted()
    }
}

struct SlateCopyProgress {
    var copiedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var copiedFiles: Int = 0
    var totalFiles: Int = 0
    var verifiedFiles: Int = 0
    var speedMBs: Double = 0
    var etaSeconds: Double = 0
    var currentFile: String = ""
}

struct SlateCopyResult {
    let shootDir: URL
    let filesCopied: Int
    let filesVerified: Int
    let bytesCopied: Int64
    let elapsedSeconds: Double
    let errors: [String]
    let cancelled: Bool
    let ejectedVolumes: [String]
    let ejectFailures: [String]
    let photoFolders: [URL]
}

// MARK: - Sony XML & ARW EXIF Metadata Parsing

enum SlateMetadata {
    static let cameraMap: [String: String] = [
        "ILCE-1M2": "A1ii",
        "ILCE-1": "A1",
        "ILME-FX5": "FX5",
        "ILME-FX3": "FX3",
        "ILME-FX30": "FX30",
        "ILME-FX6": "FX6",
        "ILME-FX6V": "FX6",
        "ILME-FX9": "FX9",
        "ILME-FX2": "FX2",
        "ILCE-7SM3": "A7Siii",
        "ILCE-7M4": "A7iv",
        "ILCE-7M5": "A7v",
        "ILCE-7RM5": "A7Rv",
        "ILCE-9M3": "A9iii",
        "MPC-2610": "BURANO",
    ]

    static let standardFps: [Int] = [24, 25, 30, 48, 50, 60, 100, 120, 240]

    static func normalizeCamera(_ raw: String?, fallback: String = "Sony") -> String {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return fallback
        }
        if let mapped = cameraMap[raw] ?? cameraMap[raw.uppercased()] {
            return mapped
        }
        var s = raw
        for prefix in ["ILCE-", "ILME-", "DSC-"] {
            if s.uppercased().hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        let cleaned = s.replacingOccurrences(of: #"[^A-Za-z0-9_-]+"#, with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return cleaned.isEmpty ? fallback : cleaned
    }

    static func formatFps(_ fpsString: String, exact: Bool) -> String {
        guard let range = fpsString.range(of: #"\d+(?:\.\d+)?"#, options: .regularExpression),
              let val = Double(fpsString[range]) else {
            return "unknown_fps"
        }
        if exact {
            let text = val.truncatingRemainder(dividingBy: 1) == 0
                ? String(Int(val))
                : String(format: "%.2f", val).replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
            return "\(text)fps"
        }
        for target in standardFps where abs(val - Double(target)) < 0.5 {
            return "\(target)fps"
        }
        return "\(Int(val.rounded()))fps"
    }

    static func classifyVideo(_ meta: SlateVideoMeta?, isCine: Bool) -> String {
        guard let meta = meta else { return isCine ? "RAW" : "SLOG3" }
        let codecU = meta.codec.uppercased()
        let gammaL = meta.gamma.lowercased()
        if codecU.contains("X-OCN") || codecU.contains("RAW") || gammaL == "scene-linear" {
            return "RAW"
        }
        if gammaL.contains("s-log3") || gammaL.contains("slog3") || meta.lutFile.lowercased().contains("sl3") {
            return "SLOG3"
        }
        if isCine { return "RAW" }
        if !meta.gamma.isEmpty {
            let sanitized = meta.gamma
                .replacingOccurrences(of: #"[^A-Za-z0-9]+"#, with: "_", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
                .uppercased()
            if !sanitized.isEmpty { return sanitized }
        }
        return "OTHER"
    }

    static func bucketSortKey(_ bucket: String) -> (Int, String, Double) {
        if bucket == "RAWS" { return (0, "", 0) }
        let parts = bucket.split(separator: "/", maxSplits: 1)
        let cat = String(parts.first ?? "")
        var fpsNum = 9999.0
        if parts.count > 1,
           let r = String(parts[1]).range(of: #"\d+(?:\.\d+)?"#, options: .regularExpression),
           let v = Double(String(parts[1])[r]) {
            fpsNum = v
        }
        return (1, cat, fpsNum)
    }

    static func slugifyShootName(_ raw: String, datePrefix: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(of: #"^\d{4}_\d{1,2}_\d{1,2}_.+"#, options: .regularExpression) != nil {
            return trimmed
                .replacingOccurrences(of: #"[^A-Za-z0-9_-]+"#, with: "_", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        }
        let slug = trimmed.lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return slug.isEmpty ? datePrefix : "\(datePrefix)_\(slug)"
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let d = Double(bytes)
        if bytes >= 1_000_000_000_000 { return String(format: "%.2f TB", d / 1e12) }
        if bytes >= 1_000_000_000 { return String(format: "%.2f GB", d / 1e9) }
        if bytes >= 1_000_000 { return String(format: "%.1f MB", d / 1e6) }
        if bytes >= 1_000 { return String(format: "%.1f KB", d / 1e3) }
        return "\(bytes) B"
    }

    /// Parse Sony NonRealTimeMeta XML sidecar (*M01.XML / *M01.xml).
    static func parseSonyXML(_ url: URL) throws -> SlateVideoMeta {
        let data = try Data(contentsOf: url)
        let delegate = SonyXMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            throw parser.parserError ?? NSError(domain: "Slate", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid XML"])
        }
        let cap = delegate.captureFps.isEmpty ? delegate.formatFps : delegate.captureFps
        let fmt = delegate.formatFps.isEmpty ? delegate.captureFps : delegate.formatFps
        return SlateVideoMeta(
            modelRaw: delegate.modelName,
            camera: normalizeCamera(delegate.modelName),
            codec: delegate.videoCodec,
            gamma: delegate.gamma,
            captureFps: cap,
            formatFps: fmt,
            lutFile: delegate.lutFile
        )
    }

    /// Read EXIF/TIFF tag 0x0110 (Camera Model) straight from a Sony .ARW file header.
    static func readARWCameraModel(_ url: URL) throws -> String? {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        guard let hdr = try fh.read(upToCount: 8), hdr.count == 8 else { return nil }
        let little: Bool
        if hdr[0] == 0x49 && hdr[1] == 0x49 { little = true }
        else if hdr[0] == 0x4D && hdr[1] == 0x4D { little = false }
        else { return nil }

        func u16(_ d: Data, _ o: Int) -> UInt16 {
            let b0 = UInt16(d[o]), b1 = UInt16(d[o + 1])
            return little ? (b0 | (b1 << 8)) : ((b0 << 8) | b1)
        }
        func u32(_ d: Data, _ o: Int) -> UInt32 {
            let b0 = UInt32(d[o]), b1 = UInt32(d[o + 1]), b2 = UInt32(d[o + 2]), b3 = UInt32(d[o + 3])
            return little ? (b0 | (b1 << 8) | (b2 << 16) | (b3 << 24))
                          : ((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
        }

        guard u16(hdr, 2) == 42 else { return nil }
        let ifdOff = UInt64(u32(hdr, 4))
        try fh.seek(toOffset: ifdOff)
        guard let cntData = try fh.read(upToCount: 2), cntData.count == 2 else { return nil }
        let nEntries = Int(u16(cntData, 0))
        guard let table = try fh.read(upToCount: nEntries * 12), table.count >= nEntries * 12 else { return nil }

        for i in 0..<nEntries {
            let base = i * 12
            let tag = u16(table, base)
            if tag == 0x0110 {
                let count = Int(u32(table, base + 4))
                let raw: Data
                if count <= 4 {
                    raw = table.subdata(in: (base + 8)..<(base + 8 + count))
                } else {
                    let off = UInt64(u32(table, base + 8))
                    try fh.seek(toOffset: off)
                    raw = (try fh.read(upToCount: count)) ?? Data()
                }
                let trimmed = raw.prefix { $0 != 0 }
                let str = String(data: trimmed, encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (str?.isEmpty == false) ? str : nil
            }
        }
        return nil
    }

    private final class SonyXMLDelegate: NSObject, XMLParserDelegate {
        var modelName = ""
        var videoCodec = ""
        var captureFps = ""
        var formatFps = ""
        var gamma = ""
        var lutFile = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
            switch local {
            case "Device":
                if let m = attributeDict["modelName"] { modelName = m }
            case "VideoFrame":
                if let c = attributeDict["videoCodec"] { videoCodec = c }
                if let f = attributeDict["captureFps"] { captureFps = f }
                if let f = attributeDict["formatFps"] { formatFps = f }
            case "Item":
                if attributeDict["name"] == "CaptureGammaEquation", let v = attributeDict["value"] {
                    gamma = v
                }
            case "RelatedTo":
                if attributeDict["rel"] == "LUT", let f = attributeDict["file"] {
                    lutFile = f
                }
            default:
                break
            }
        }
    }
}

// MARK: - Scanner & Deduplication

enum SlateScanner {
    static let videoExts: Set<String> = ["MP4", "MXF", "MOV"]
    static let photoRawExts: Set<String> = ["ARW"]
    static let mediaExts: Set<String> = ["ARW", "MP4", "MXF", "MOV", "HIF", "JPG", "JPEG"]

    static var defaultMediaRoot: URL {
        if let saved = UserDefaults.standard.string(forKey: "Slate.mediaRoot"), !saved.isEmpty {
            return URL(fileURLWithPath: saved)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Media")
    }

    static func saveMediaRoot(_ url: URL) {
        UserDefaults.standard.set(url.path, forKey: "Slate.mediaRoot")
    }

    static func discoverSonyVolumes() -> [URL] {
        let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(CardWatcher.keys),
            options: [.skipHiddenVolumes]
        ) ?? []
        return volumes
            .filter { vol in
                guard vol.path.hasPrefix("/Volumes/") else { return false }
                guard let v = try? vol.resourceValues(forKeys: CardWatcher.keys),
                      v.volumeIsLocal != false else { return false }
                let fs = (v.volumeTypeName ?? "").lowercased()
                let fat = fs.contains("exfat") || fs.contains("msdos") || fs.contains("fat")
                guard v.volumeIsRemovable == true || (v.volumeIsInternal != true && fat) else { return false }
                return CardWatcher.hasSonyMarkers(vol)
            }
            .sorted { $0.path < $1.path }
    }

    private struct FileKey: Hashable {
        let upperName: String
        let size: Int64
    }

    private static func buildExistingIndex(mediaRoot: URL) -> [FileKey: String] {
        var index: [FileKey: String] = [:]
        let fm = FileManager.default
        guard fm.fileExists(atPath: mediaRoot.path) else { return index }
        let rootPath = mediaRoot.standardizedFileURL.path
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let en = fm.enumerator(
            at: mediaRoot,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return index }

        for case let url as URL in en {
            let ext = url.pathExtension.uppercased()
            guard mediaExts.contains(ext) else { continue }
            guard let rv = try? url.resourceValues(forKeys: Set(keys)),
                  rv.isRegularFile == true,
                  let sz = rv.fileSize else { continue }
            let fk = FileKey(upperName: url.lastPathComponent.uppercased(), size: Int64(sz))
            if index[fk] == nil {
                let parent = url.deletingLastPathComponent().standardizedFileURL.path
                let rel = parent.hasPrefix(rootPath + "/")
                    ? String(parent.dropFirst(rootPath.count + 1))
                    : url.deletingLastPathComponent().lastPathComponent
                index[fk] = rel
            }
        }
        return index
    }

    private static func findMatchingXML(for mediaURL: URL) -> URL? {
        let stem = mediaURL.deletingPathExtension().lastPathComponent
        let dir = mediaURL.deletingLastPathComponent()
        let fm = FileManager.default
        for suffix in ["M01.XML", "M01.xml", "m01.xml", ".XML", ".xml"] {
            let cand = dir.appendingPathComponent(stem + suffix)
            if fm.fileExists(atPath: cand.path) { return cand }
        }
        return nil
    }

    private static func fileSizeAndDate(_ url: URL) throws -> (Int64, Date?) {
        let rv = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return (Int64(rv.fileSize ?? 0), rv.contentModificationDate)
    }

    static func scanCard(_ volume: URL, exactFps: Bool = false) -> SlateCardScan {
        var scan = SlateCardScan(volume: volume)
        let fm = FileManager.default
        var detectedCameras: [String] = []
        func remember(_ cam: String) {
            if !cam.isEmpty && !detectedCameras.contains(cam) { detectedCameras.append(cam) }
        }

        let topEntries: [URL]
        do {
            topEntries = try fm.contentsOfDirectory(at: volume, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch {
            scan.errors.append("Cannot read card directory: \(error.localizedDescription)")
            return scan
        }

        // 1. Sony CINE X-OCN RAW clips: <vol>/*_CINE/Clip/<clip_dir>/*.mxf
        for dir in topEntries where dir.lastPathComponent.hasSuffix("_CINE") {
            let clipRoot = dir.appendingPathComponent("Clip")
            guard fm.fileExists(atPath: clipRoot.path) else { continue }
            let clipDirs: [URL]
            do {
                clipDirs = try fm.contentsOfDirectory(at: clipRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
            } catch {
                scan.errors.append("I/O error listing \(clipRoot.lastPathComponent): \(error.localizedDescription)")
                continue
            }

            for cdir in clipDirs {
                let files: [URL]
                do {
                    files = try fm.contentsOfDirectory(at: cdir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
                        .sorted { $0.lastPathComponent < $1.lastPathComponent }
                } catch {
                    scan.errors.append("I/O error listing \(cdir.lastPathComponent): \(error.localizedDescription)")
                    continue
                }
                for mp in files where videoExts.contains(mp.pathExtension.uppercased()) {
                    let xp = findMatchingXML(for: mp)
                    var meta: SlateVideoMeta?
                    if let xp = xp {
                        do {
                            meta = try SlateMetadata.parseSonyXML(xp)
                        } catch {
                            scan.errors.append("I/O error reading \(xp.lastPathComponent): \(error.localizedDescription)")
                            scan.cameras = detectedCameras
                            return scan
                        }
                    }
                    guard let (sz, mdate) = try? fileSizeAndDate(mp) else { continue }
                    let sidecarSz = xp.flatMap { try? fileSizeAndDate($0).0 } ?? 0
                    let camera = meta?.camera ?? "FX5"
                    remember(camera)
                    scan.items.append(SlateItem(
                        volume: volume,
                        camera: camera,
                        cameraRaw: meta?.modelRaw ?? "Unknown",
                        kind: .video,
                        category: SlateMetadata.classifyVideo(meta, isCine: true),
                        fpsLabel: meta.map { SlateMetadata.formatFps($0.captureFps, exact: exactFps) } ?? "unknown_fps",
                        srcURL: mp,
                        sidecarURL: xp,
                        clipFolderName: cdir.lastPathComponent,
                        sizeBytes: sz,
                        sidecarBytes: sidecarSz,
                        modDate: mdate
                    ))
                }
            }
        }

        // 2. Sony M4ROOT video clips: M4ROOT/CLIP & PRIVATE/M4ROOT/CLIP
        for rel in ["M4ROOT/CLIP", "PRIVATE/M4ROOT/CLIP"] {
            let clipDir = volume.appendingPathComponent(rel)
            guard fm.fileExists(atPath: clipDir.path) else { continue }
            let files: [URL]
            do {
                files = try fm.contentsOfDirectory(at: clipDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
            } catch {
                scan.errors.append("I/O error listing \(rel): \(error.localizedDescription)")
                continue
            }
            for mp in files where videoExts.contains(mp.pathExtension.uppercased()) {
                let xp = findMatchingXML(for: mp)
                var meta: SlateVideoMeta?
                if let xp = xp {
                    do {
                        meta = try SlateMetadata.parseSonyXML(xp)
                    } catch {
                        scan.errors.append("I/O error reading \(xp.lastPathComponent): \(error.localizedDescription)")
                        scan.cameras = detectedCameras
                        return scan
                    }
                }
                guard let (sz, mdate) = try? fileSizeAndDate(mp) else { continue }
                let sidecarSz = xp.flatMap { try? fileSizeAndDate($0).0 } ?? 0
                let camera = meta?.camera ?? detectedCameras.first ?? "Sony"
                remember(camera)
                scan.items.append(SlateItem(
                    volume: volume,
                    camera: camera,
                    cameraRaw: meta?.modelRaw ?? "Unknown",
                    kind: .video,
                    category: SlateMetadata.classifyVideo(meta, isCine: false),
                    fpsLabel: meta.map { SlateMetadata.formatFps($0.captureFps, exact: exactFps) } ?? "unknown_fps",
                    srcURL: mp,
                    sidecarURL: xp,
                    clipFolderName: nil,
                    sizeBytes: sz,
                    sidecarBytes: sidecarSz,
                    modDate: mdate
                ))
            }
        }

        // 3. DCIM photos (.ARW -> RAWS)
        let dcimDir = volume.appendingPathComponent("DCIM")
        if fm.fileExists(atPath: dcimDir.path) {
            var arws: [URL] = []
            if let subdirs = try? fm.contentsOfDirectory(at: dcimDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
                .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                for sub in subdirs {
                    if let fs = try? fm.contentsOfDirectory(at: sub, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
                        .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                        arws.append(contentsOf: fs.filter { photoRawExts.contains($0.pathExtension.uppercased()) })
                    }
                }
            }
            if let first = arws.first {
                let rawModel: String?
                do {
                    rawModel = try SlateMetadata.readARWCameraModel(first)
                } catch {
                    scan.errors.append("I/O error reading \(first.lastPathComponent): \(error.localizedDescription)")
                    scan.cameras = detectedCameras
                    return scan
                }
                let camera = SlateMetadata.normalizeCamera(rawModel, fallback: detectedCameras.first ?? "Sony")
                remember(camera)
                for arw in arws {
                    guard let (sz, mdate) = try? fileSizeAndDate(arw) else { continue }
                    scan.items.append(SlateItem(
                        volume: volume,
                        camera: camera,
                        cameraRaw: rawModel ?? "Unknown",
                        kind: .photo,
                        category: "RAWS",
                        fpsLabel: nil,
                        srcURL: arw,
                        sidecarURL: nil,
                        clipFolderName: nil,
                        sizeBytes: sz,
                        sidecarBytes: 0,
                        modDate: mdate
                    ))
                }
            }
        }

        scan.cameras = detectedCameras
        return scan
    }

    static func inferDatePrefix(from items: [SlateItem]) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy_MM_dd"
        var counts: [String: Int] = [:]
        for item in items {
            if let d = item.modDate {
                counts[df.string(from: d), default: 0] += 1
            }
        }
        if let best = counts.max(by: { $0.value < $1.value })?.key {
            return best
        }
        return df.string(from: Date())
    }

    static func freeDiskBytes(for dir: URL) -> Int64 {
        var probe = dir
        let fm = FileManager.default
        while !fm.fileExists(atPath: probe.path) && probe.path != "/" {
            probe = probe.deletingLastPathComponent()
        }
        if let rv = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            if let imp = rv.volumeAvailableCapacityForImportantUsage, imp > 0 { return imp }
            if let avail = rv.volumeAvailableCapacity { return Int64(avail) }
        }
        return 0
    }

    static func buildPlan(
        volumes: [URL],
        mediaRoot: URL,
        skipExisting: Bool = true,
        exactFps: Bool = false
    ) -> SlatePlan {
        let scans = volumes.map { scanCard($0, exactFps: exactFps) }
        let existing = skipExisting ? buildExistingIndex(mediaRoot: mediaRoot) : [:]
        var toCopy: [SlateItem] = []
        var skipped: [SlateItem] = []

        for scan in scans {
            for var item in scan.items {
                let key = FileKey(upperName: item.srcURL.lastPathComponent.uppercased(), size: item.sizeBytes)
                if skipExisting, let whereFound = existing[key] {
                    item.alreadyImportedAt = whereFound
                    skipped.append(item)
                } else {
                    toCopy.append(item)
                }
            }
        }

        return SlatePlan(
            mediaRoot: mediaRoot,
            cards: scans,
            itemsToCopy: toCopy,
            itemsSkipped: skipped,
            diskFreeBytes: freeDiskBytes(for: mediaRoot),
            inferredDate: inferDatePrefix(from: toCopy.isEmpty ? scans.flatMap(\.items) : toCopy)
        )
    }
}

// MARK: - Parallel Streaming Copier + SHA-256 Verifier + Auto-Eject

final class SlateCopier {
    private static let chunkSize = 8 * 1024 * 1024  // 8 MB sequential chunks
    private let cancelLock = NSLock()
    private var _cancelled = false

    func cancel() {
        cancelLock.lock()
        _cancelled = true
        cancelLock.unlock()
    }

    private var isCancelled: Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return _cancelled
    }

    private static func sha256OfFile(_ url: URL) throws -> SHA256Digest {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data = try autoreleasepool {
                try fh.read(upToCount: chunkSize) ?? Data()
            }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize()
    }

    private func copyOneFile(
        src: URL,
        dst: URL,
        verify: Bool,
        onBytes: (Int64) -> Void
    ) throws -> (copied: Int64, verified: Bool) {
        let fm = FileManager.default
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        let rv = try src.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let expectedSize = Int64(rv.fileSize ?? 0)

        // Resume support if exact file already exists at destination
        if fm.fileExists(atPath: dst.path),
           let dstSz = (try? dst.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init),
           dstSz == expectedSize {
            if !verify {
                onBytes(expectedSize)
                return (expectedSize, false)
            }
            if try Self.sha256OfFile(src) == Self.sha256OfFile(dst) {
                onBytes(expectedSize)
                return (expectedSize, true)
            }
        }

        let tmp = dst.deletingLastPathComponent().appendingPathComponent(dst.lastPathComponent + ".part")
        try? fm.removeItem(at: tmp)
        fm.createFile(atPath: tmp.path, contents: nil)

        var srcHasher = SHA256()
        var written: Int64 = 0

        do {
            let reader = try FileHandle(forReadingFrom: src)
            let writer = try FileHandle(forWritingTo: tmp)
            defer {
                try? reader.close()
                try? writer.close()
            }
            while true {
                if isCancelled {
                    throw NSError(domain: "Slate", code: NSUserCancelledError, userInfo: [NSLocalizedDescriptionKey: "Cancelled"])
                }
                let chunk: Data = try autoreleasepool {
                    try reader.read(upToCount: Self.chunkSize) ?? Data()
                }
                if chunk.isEmpty { break }
                try writer.write(contentsOf: chunk)
                if verify { srcHasher.update(data: chunk) }
                let n = Int64(chunk.count)
                written += n
                onBytes(n)
            }

            if written != expectedSize {
                throw NSError(domain: "Slate", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Short copy for \(src.lastPathComponent): \(written) of \(expectedSize) bytes"
                ])
            }

            if let mdate = rv.contentModificationDate {
                try? fm.setAttributes([.modificationDate: mdate], ofItemAtPath: tmp.path)
            }

            if verify {
                let srcDigest = srcHasher.finalize()
                let dstDigest = try Self.sha256OfFile(tmp)
                if srcDigest != dstDigest {
                    throw NSError(domain: "Slate", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: "SHA-256 checksum mismatch after copying \(src.lastPathComponent)"
                    ])
                }
            }

            if fm.fileExists(atPath: dst.path) {
                try fm.removeItem(at: dst)
            }
            try fm.moveItem(at: tmp, to: dst)
            return (written, verify)
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
    }

    static func ejectVolume(_ volume: URL) -> (Bool, String) {
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: volume)
            return (true, "Ejected \(volume.lastPathComponent)")
        } catch {
            // Fallback to diskutil eject
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
            p.arguments = ["eject", volume.path]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            try? p.run()
            p.waitUntilExit()
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? error.localizedDescription
            return (p.terminationStatus == 0, out)
        }
    }

    func execute(
        plan: SlatePlan,
        shootDir: URL,
        verify: Bool,
        autoEject: Bool,
        onProgress: @escaping (SlateCopyProgress) -> Void
    ) -> SlateCopyResult {
        let startTime = Date()
        let totalBytes = plan.totalCopyBytes
        let totalFiles = plan.totalCopyFiles

        let grouped = Dictionary(grouping: plan.itemsToCopy, by: { $0.volume })
        let lock = NSLock()
        var copiedBytes: Int64 = 0
        var copiedFiles = 0
        var verifiedFiles = 0
        var errors: [String] = []
        var lastEmit = Date.distantPast
        var currentFile = ""
        var photoFolderSet = Set<URL>()

        func emit(force: Bool = false) {
            let now = Date()
            if !force && now.timeIntervalSince(lastEmit) < 0.12 { return }
            lastEmit = now
            let elapsed = max(now.timeIntervalSince(startTime), 0.01)
            let speed = Double(copiedBytes) / 1e6 / elapsed
            let rem = max(totalBytes - copiedBytes, 0)
            let bps = Double(copiedBytes) / elapsed
            let eta = bps > 1 ? Double(rem) / bps : 0
            let snapshot = SlateCopyProgress(
                copiedBytes: copiedBytes,
                totalBytes: totalBytes,
                copiedFiles: copiedFiles,
                totalFiles: totalFiles,
                verifiedFiles: verifiedFiles,
                speedMBs: speed,
                etaSeconds: eta,
                currentFile: currentFile
            )
            DispatchQueue.main.async { onProgress(snapshot) }
        }

        let group = DispatchGroup()
        for (_, items) in grouped {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                for item in items {
                    if self.isCancelled { break }
                    let (dstMedia, dstSidecar) = item.destPaths(in: shootDir)
                    if item.kind == .photo {
                        lock.lock()
                        photoFolderSet.insert(dstMedia.deletingLastPathComponent())
                        lock.unlock()
                    }
                    var pairs: [(URL, URL)] = [(item.srcURL, dstMedia)]
                    if let sc = item.sidecarURL, let dsc = dstSidecar {
                        pairs.append((sc, dsc))
                    }
                    for (src, dst) in pairs {
                        if self.isCancelled { break }
                        lock.lock()
                        currentFile = src.lastPathComponent
                        emit(force: false)
                        lock.unlock()
                        do {
                            let (_, wasVerified) = try self.copyOneFile(src: src, dst: dst, verify: verify) { delta in
                                lock.lock()
                                copiedBytes += delta
                                emit(force: false)
                                lock.unlock()
                            }
                            lock.lock()
                            copiedFiles += 1
                            if wasVerified { verifiedFiles += 1 }
                            emit(force: false)
                            lock.unlock()
                        } catch let err as NSError where err.code == NSUserCancelledError {
                            break
                        } catch {
                            lock.lock()
                            errors.append("\(src.lastPathComponent): \(error.localizedDescription)")
                            lock.unlock()
                        }
                    }
                }
            }
        }
        group.wait()

        lock.lock()
        emit(force: true)
        let finalCopiedBytes = copiedBytes
        let finalCopiedFiles = copiedFiles
        let finalVerifiedFiles = verifiedFiles
        let finalErrors = errors
        let finalPhotoFolders = Array(photoFolderSet).sorted { $0.path < $1.path }
        lock.unlock()

        let cancelled = isCancelled
        var ejected: [String] = []
        var ejectFailures: [String] = []

        if autoEject && !cancelled && finalErrors.isEmpty {
            let vols = Array(Set(plan.itemsToCopy.map(\.volume))).filter { $0.path.hasPrefix("/Volumes/") }.sorted { $0.path < $1.path }
            for vol in vols {
                let (ok, msg) = Self.ejectVolume(vol)
                if ok { ejected.append(vol.lastPathComponent) }
                else { ejectFailures.append("\(vol.lastPathComponent): \(msg)") }
            }
        }

        return SlateCopyResult(
            shootDir: shootDir,
            filesCopied: finalCopiedFiles,
            filesVerified: finalVerifiedFiles,
            bytesCopied: finalCopiedBytes,
            elapsedSeconds: Date().timeIntervalSince(startTime),
            errors: finalErrors,
            cancelled: cancelled,
            ejectedVolumes: ejected,
            ejectFailures: ejectFailures,
            photoFolders: finalPhotoFolders
        )
    }
}

// MARK: - LaunchAgent Autorun Manager

enum SlateAutorun {
    static let label = "com.zbw182.koma.slate-autorun"
    static let legacyCliLabel = "com.danielzheng.slate.autorun"
    static let plistURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    static let legacyCliPlistURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(legacyCliLabel).plist")
    static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/koma-slate-autorun.log")
    static let seenStateURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/Koma/slate_seen_mounts.json")
    static let lockPath = "/tmp/koma-slate-autorun.lock"

    static var enabledInPrefs: Bool {
        get {
            if UserDefaults.standard.object(forKey: "Slate.autoOpenOnInsert") == nil { return true }
            return UserDefaults.standard.bool(forKey: "Slate.autoOpenOnInsert")
        }
        set { UserDefaults.standard.set(newValue, forKey: "Slate.autoOpenOnInsert") }
    }

    static var isLaunchAgentInstalled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    private static func log(_ msg: String) {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "[\(df.string(from: Date()))] \(msg)\n"
        let fm = FileManager.default
        try? fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: nil)
        }
        if let fh = try? FileHandle(forWritingTo: logURL) {
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: Data(line.utf8))
            try? fh.close()
        }
    }

    private static func appBinaryPath() -> String {
        let installed = "/Applications/Koma.app/Contents/MacOS/Koma"
        if FileManager.default.isExecutableFile(atPath: installed) { return installed }
        return Bundle.main.executablePath ?? CommandLine.arguments[0]
    }

    static func installLaunchAgent() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Unload legacy CLI slate LaunchAgent if present so they never compete on card mount
        let uid = getuid()
        let domain = "gui/\(uid)"
        runLaunchctl(["bootout", "\(domain)/\(legacyCliLabel)"])
        try? fm.removeItem(at: legacyCliPlistURL)

        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [appBinaryPath(), "--card-mounted"],
            "StartOnMount": true,
            "RunAtLoad": false,
            "StandardOutPath": logURL.path,
            "StandardErrorPath": logURL.path,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)

        runLaunchctl(["bootout", "\(domain)/\(label)"])
        let (ok, err) = runLaunchctl(["bootstrap", domain, plistURL.path])
        if !ok {
            throw NSError(domain: "SlateAutorun", code: 1, userInfo: [NSLocalizedDescriptionKey: err])
        }
        enabledInPrefs = true
    }

    static func uninstallLaunchAgent() {
        let uid = getuid()
        runLaunchctl(["bootout", "gui/\(uid)/\(label)"])
        try? FileManager.default.removeItem(at: plistURL)
        try? FileManager.default.removeItem(at: seenStateURL)
        enabledInPrefs = false
    }

    @discardableResult
    private static func runLaunchctl(_ args: [String]) -> (Bool, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try? p.run()
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (p.terminationStatus == 0, out)
    }

    private static func volumeFingerprint(_ vol: URL) -> String {
        var st = stat()
        if stat(vol.path, &st) == 0 {
            return "\(vol.path):\(st.st_dev):\(st.st_mtimespec.tv_sec)"
        }
        return vol.path
    }

    private static func loadSeen() -> [String: String] {
        guard let data = try? Data(contentsOf: seenStateURL),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return dict
    }

    private static func saveSeen(_ dict: [String: String]) {
        try? FileManager.default.createDirectory(at: seenStateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: .prettyPrinted) {
            try? data.write(to: seenStateURL, options: .atomic)
        }
    }

    /// Headless handler run by macOS LaunchAgent (`Koma --card-mounted`) whenever a volume mounts.
    /// If Koma is already running, exits immediately (CardWatcher handles it live inside Koma).
    /// If Koma is closed and a newly mounted Sony card has unimported media, opens Koma straight into Slate Ingest.
    static func handleCardMountedCLI() -> Int32 {
        // Non-blocking lockfile to coalesce simultaneous dual-card mounts
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return 0 }
        defer { flock(fd, LOCK_UN) }

        Thread.sleep(forTimeInterval: 2.0)

        let mounted = SlateScanner.discoverSonyVolumes()
        var seen = loadSeen()
        let mountedSet = Set(mounted.map(\.path))
        seen = seen.filter { mountedSet.contains($0.key) }

        let newVols = mounted.filter { seen[$0.path] != volumeFingerprint($0) }
        saveSeen(seen)
        guard !newVols.isEmpty else { return 0 }

        for v in newVols { seen[v.path] = volumeFingerprint(v) }
        saveSeen(seen)

        // If Koma GUI is already running, CardWatcher inside the running app handles it directly
        let myPid = ProcessInfo.processInfo.processIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.zbw182.koma")
            .filter { $0.processIdentifier != myPid }
        if !running.isEmpty {
            log("Koma already running; deferring newly mounted card(s) \(newVols.map(\.lastPathComponent)) to active window.")
            return 0
        }

        let plan = SlateScanner.buildPlan(volumes: newVols, mediaRoot: SlateScanner.defaultMediaRoot, skipExisting: true)
        if plan.itemsToCopy.isEmpty && plan.unreadableCards.isEmpty {
            log("All media on \(newVols.map(\.lastPathComponent)) already imported (\(plan.itemsSkipped.count) skipped).")
            return 0
        }

        log("Launching Koma Slate Ingest for \(newVols.map(\.lastPathComponent)) (\(plan.itemsToCopy.count) new items).")
        let appPath = FileManager.default.fileExists(atPath: "/Applications/Koma.app")
            ? "/Applications/Koma.app"
            : Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-a", appPath, "--args", "--slate-ingest"]
        try? p.run()
        p.waitUntilExit()
        return 0
    }
}

// MARK: - ViewModel & SwiftUI Washi/Sumi Sheet

final class SlateIngestVM: ObservableObject {
    @Published var scanning = false
    @Published var plan: SlatePlan?
    @Published var shootName = ""
    @Published var datePrefix = ""
    @Published var mediaRoot: URL = SlateScanner.defaultMediaRoot
    @Published var skipExisting = true
    @Published var verifyChecksum = true
    @Published var autoEject = true
    @Published var exactFps = false
    @Published var autoOpenOnInsert: Bool = SlateAutorun.isLaunchAgentInstalled
    @Published var autorunError: String?

    @Published var copying = false
    @Published var progress = SlateCopyProgress()
    @Published var result: SlateCopyResult?

    private var activeCopier: SlateCopier?

    var resolvedFolderName: String {
        let baseDate = datePrefix.isEmpty ? (plan?.inferredDate ?? Self.todayPrefix) : datePrefix
        return SlateMetadata.slugifyShootName(shootName, datePrefix: baseDate)
    }

    var resolvedShootDir: URL {
        mediaRoot.appendingPathComponent(resolvedFolderName)
    }

    private static var todayPrefix: String {
        let df = DateFormatter()
        df.dateFormat = "yyyy_MM_dd"
        return df.string(from: Date())
    }

    var canStartImport: Bool {
        guard let p = plan, !scanning, !copying else { return false }
        return !p.itemsToCopy.isEmpty
            && p.hasEnoughSpace
            && !shootName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func rescan(volumes: [URL]? = nil) {
        scanning = true
        result = nil
        let root = mediaRoot
        let skip = skipExisting
        let exact = exactFps
        DispatchQueue.global(qos: .userInitiated).async {
            let vols = volumes ?? SlateScanner.discoverSonyVolumes()
            let built = SlateScanner.buildPlan(volumes: vols, mediaRoot: root, skipExisting: skip, exactFps: exact)
            DispatchQueue.main.async {
                self.plan = built
                self.datePrefix = built.inferredDate
                self.scanning = false
            }
        }
    }

    func chooseCardFolder(parentWindow: NSWindow?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Volumes")
        panel.prompt = "Scan Card"
        panel.message = "Select one or more camera cards under /Volumes to scan."
        let finish: (NSApplication.ModalResponse) -> Void = { r in
            guard r == .OK, !panel.urls.isEmpty else { return }
            self.rescan(volumes: panel.urls)
        }
        if let w = parentWindow {
            panel.beginSheetModal(for: w, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    func chooseMediaRoot(parentWindow: NSWindow?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = mediaRoot
        panel.prompt = "Choose"
        panel.message = "Choose your Media root folder (shoots are created inside as YYYY_MM_DD_<name>)."
        let finish: (NSApplication.ModalResponse) -> Void = { r in
            guard r == .OK, let u = panel.url else { return }
            self.mediaRoot = u
            SlateScanner.saveMediaRoot(u)
            self.rescan()
        }
        if let w = parentWindow {
            panel.beginSheetModal(for: w, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    func setAutoOpen(_ on: Bool) {
        autorunError = nil
        if on {
            do {
                try SlateAutorun.installLaunchAgent()
                autoOpenOnInsert = true
            } catch {
                autorunError = error.localizedDescription
                autoOpenOnInsert = SlateAutorun.isLaunchAgentInstalled
            }
        } else {
            SlateAutorun.uninstallLaunchAgent()
            autoOpenOnInsert = false
        }
    }

    func startImport() {
        guard let p = plan, canStartImport else { return }
        let dest = resolvedShootDir
        let verify = verifyChecksum
        let eject = autoEject
        let copier = SlateCopier()
        activeCopier = copier
        copying = true
        result = nil
        progress = SlateCopyProgress(totalBytes: p.totalCopyBytes, totalFiles: p.totalCopyFiles)

        DispatchQueue.global(qos: .userInitiated).async {
            let res = copier.execute(plan: p, shootDir: dest, verify: verify, autoEject: eject) { prog in
                self.progress = prog
            }
            DispatchQueue.main.async {
                self.activeCopier = nil
                self.copying = false
                self.result = res
            }
        }
    }

    func stopImport() {
        activeCopier?.cancel()
    }
}

struct SlateIngestSheet: View {
    @ObservedObject var vm: SlateIngestVM
    let onClose: () -> Void
    let onOpenPhotos: ([URL]) -> Void
    let parentWindow: () -> NSWindow?
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("「スレート」").font(.system(size: 16, weight: .heavy))
                        Text("SLATE MEDIA INGEST")
                            .font(.system(size: 11, weight: .bold))
                            .tracking(1.6)
                            .foregroundStyle(Theme.sumiSoftC)
                    }
                    Text("Camera-separated RAW, S-Log3 & photo ingest with SHA-256 verification")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.sumiSoftC)
                }
                Spacer()
                Button("Choose Card…") { vm.chooseCardFolder(parentWindow: parentWindow()) }
                    .disabled(vm.scanning || vm.copying)
                Button("Rescan") { vm.rescan() }
                    .disabled(vm.scanning || vm.copying)
            }

            Divider().overlay(Theme.hairlineC)

            if let res = vm.result {
                completionView(res)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        cardsBlock
                        shootBlock
                        breakdownBlock
                        optionsBlock
                    }
                    .padding(.trailing, 4)
                }
                .frame(minHeight: 340, maxHeight: .infinity)

                progressBlock

                Divider().overlay(Theme.hairlineC)

                footerBar
            }
        }
        .padding(20)
        .frame(width: 620, height: 620)
        .background(Theme.washiDeepC)
        .environment(\.colorScheme, .light)
        .tint(Theme.sumiC)
        .foregroundStyle(Theme.sumiC)
        .buttonStyle(InkButtonStyle(prominent: false))
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { nameFocused = true }
        }
    }

    // MARK: Subviews

    private var cardsBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "Detected Sony Cards")
            if vm.scanning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Scanning cards and checking existing media…")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.sumiSoftC)
                }
                .padding(.vertical, 6)
            } else if let p = vm.plan, !p.cards.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(p.cards) { card in
                        HStack(spacing: 8) {
                            Image(systemName: card.errors.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(card.errors.isEmpty ? Color(nsColor: .systemGreen) : Color(nsColor: .systemRed))
                            Text(card.volume.lastPathComponent)
                                .font(.system(size: 12, weight: .semibold))
                            if !card.cameras.isEmpty {
                                Text(card.cameras.joined(separator: ", "))
                                    .font(.system(size: 11, weight: .semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(RoundedRectangle(cornerRadius: 3).fill(Theme.sumiC))
                                    .foregroundStyle(Theme.washiC)
                            }
                            Spacer()
                            if card.errors.isEmpty {
                                Text("\(card.items.count) items · \(SlateMetadata.formatBytes(card.totalBytes))")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Theme.sumiSoftC)
                            } else {
                                Text("Read error")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Color(nsColor: .systemRed))
                            }
                        }
                        if !card.errors.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(card.errors.joined(separator: " • "))
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color(nsColor: .systemRed))
                                HStack(spacing: 8) {
                                    Text("If macOS blocked access, click Choose Card… or grant Removable Volumes access in Privacy & Security.")
                                        .font(.system(size: 10))
                                        .foregroundStyle(Theme.sumiSoftC)
                                    Button("Privacy Settings…") {
                                        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
                                            NSWorkspace.shared.open(u)
                                        }
                                    }
                                    .font(.system(size: 10))
                                }
                            }
                            .padding(.leading, 24)
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.cardC))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.hairlineC, lineWidth: 1))
            } else {
                Text("No Sony camera cards detected. Insert an A1 II or FX5 card and click Rescan.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.sumiSoftC)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.cardC))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.hairlineC, lineWidth: 1))
            }
        }
    }

    private var shootBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(text: "Shoot Destination")
            HStack(spacing: 8) {
                Text("Shoot name")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.sumiSoftC)
                    .frame(width: 78, alignment: .leading)
                TextField("e.g. hk_street_shoot", text: $vm.shootName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .focused($nameFocused)
                    .disabled(vm.copying)
                    .onSubmit {
                        if vm.canStartImport { vm.startImport() }
                    }
                Text("Date")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.sumiSoftC)
                TextField("YYYY_MM_DD", text: $vm.datePrefix)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 96)
                    .disabled(vm.copying)
            }
            HStack(spacing: 8) {
                Text("→ \((vm.resolvedShootDir.path as NSString).abbreviatingWithTildeInPath)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.sumiSoftC)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Folder…") { vm.chooseMediaRoot(parentWindow: parentWindow()) }
                    .disabled(vm.copying)
            }
        }
    }

    private var breakdownBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "Import Plan")
            if let p = vm.plan {
                VStack(alignment: .leading, spacing: 6) {
                    if p.itemsToCopy.isEmpty {
                        Text("Nothing new to import — all detected media is already in your Media folder.")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(nsColor: .systemGreen))
                    } else {
                        ForEach(p.groupedBuckets) { b in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 8) {
                                    Text("\(b.camera)/\(b.bucket)/")
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    Spacer()
                                    let unit = b.kind == .photo ? "ARW" : (b.count == 1 ? "clip" : "clips")
                                    Text("\(b.count) \(unit)" + (b.sidecars > 0 ? " + XML" : ""))
                                        .font(.system(size: 11))
                                        .foregroundStyle(Theme.sumiSoftC)
                                    Text(SlateMetadata.formatBytes(b.totalBytes))
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .frame(width: 74, alignment: .trailing)
                                }
                                if !b.sampleNames.isEmpty {
                                    let extra = b.count > b.sampleNames.count ? " (+\(b.count - b.sampleNames.count) more)" : ""
                                    Text(b.sampleNames.joined(separator: ", ") + extra)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Theme.sumiSoftC)
                                        .lineLimit(2)
                                        .padding(.leading, 10)
                                }
                            }
                        }
                    }

                    if !p.itemsSkipped.isEmpty {
                        Divider().overlay(Theme.hairlineC)
                        let sample = p.skippedFolders.prefix(2).joined(separator: ", ")
                            + (p.skippedFolders.count > 2 ? " (+\(p.skippedFolders.count - 2) more)" : "")
                        Text("Skipping \(p.itemsSkipped.count) already-imported items (\(SlateMetadata.formatBytes(p.totalSkippedBytes))) — \(sample)")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(nsColor: .systemOrange))
                    }

                    Divider().overlay(Theme.hairlineC)
                    let afterFree = p.diskFreeBytes - p.totalCopyBytes
                    HStack {
                        Text("To copy: \(SlateMetadata.formatBytes(p.totalCopyBytes)) (\(p.totalCopyFiles) files)")
                            .font(.system(size: 11, weight: .semibold))
                        Spacer()
                        if p.hasEnoughSpace {
                            Text("Free after: \(SlateMetadata.formatBytes(afterFree))")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(afterFree >= 20_000_000_000 ? Color(nsColor: .systemGreen) : Color(nsColor: .systemOrange))
                        } else {
                            Text("Short by \(SlateMetadata.formatBytes(p.totalCopyBytes - p.diskFreeBytes))!")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(Color(nsColor: .systemRed))
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.cardC))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.hairlineC, lineWidth: 1))
            }
        }
    }

    private var optionsBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "Options")
            HStack(spacing: 16) {
                Toggle("Skip already-imported", isOn: $vm.skipExisting)
                    .toggleStyle(.checkbox)
                    .onChange(of: vm.skipExisting) { _, _ in vm.rescan() }
                Toggle("SHA-256 verify", isOn: $vm.verifyChecksum)
                    .toggleStyle(.checkbox)
                Toggle("Auto-eject cards", isOn: $vm.autoEject)
                    .toggleStyle(.checkbox)
            }
            .font(.system(size: 12))
            .disabled(vm.copying)

            HStack(spacing: 16) {
                Toggle("Exact FPS labels (23.98fps)", isOn: $vm.exactFps)
                    .toggleStyle(.checkbox)
                    .onChange(of: vm.exactFps) { _, _ in vm.rescan() }
                Toggle(
                    "Auto-open on card insert",
                    isOn: Binding(get: { vm.autoOpenOnInsert }, set: { vm.setAutoOpen($0) })
                )
                .toggleStyle(.checkbox)
                .help("Installs a lightweight macOS LaunchAgent so inserting a Sony card with new media automatically opens Koma Slate Ingest.")
            }
            .font(.system(size: 12))
            .disabled(vm.copying)

            if let err = vm.autorunError {
                Text("Autorun error: \(err)")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(nsColor: .systemRed))
            }
        }
    }

    private var progressBlock: some View {
        let total = vm.copying ? vm.progress.totalBytes : (vm.plan?.totalCopyBytes ?? 0)
        let copied = vm.copying ? vm.progress.copiedBytes : 0
        let frac = total > 0 ? min(1.0, Double(copied) / Double(total)) : 0
        let pct = Int((frac * 100).rounded())
        let eta = Int(vm.progress.etaSeconds)
        let etaStr = eta >= 60 ? "\(eta / 60)m \(String(format: "%02d", eta % 60))s" : "\(eta)s"
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(vm.copying ? "Copying & SHA-256 verifying…" : "Transfer Progress")
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                Text(vm.copying ? "\(pct)%" : (total > 0 ? "Ready (\(SlateMetadata.formatBytes(total)))" : "Idle"))
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(vm.copying ? Theme.sumiC : Theme.sumiSoftC)
            }
            ProgressView(value: frac)
                .progressViewStyle(.linear)
            if vm.copying {
                HStack {
                    Text("\(SlateMetadata.formatBytes(copied)) / \(SlateMetadata.formatBytes(total)) · \(vm.progress.copiedFiles)/\(vm.progress.totalFiles) files")
                        .font(.system(size: 11, design: .monospaced))
                    Spacer()
                    Text(String(format: "%.0f MB/s · ETA %@", vm.progress.speedMBs, etaStr))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.sumiSoftC)
                }
                if !vm.progress.currentFile.isEmpty {
                    Text("Current file: \(vm.progress.currentFile)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Theme.sumiSoftC)
                        .lineLimit(1)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.cardC))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.hairlineC, lineWidth: 1))
    }

    private var footerBar: some View {
        HStack {
            if vm.copying {
                Button("Stop") { vm.stopImport() }
            } else {
                Button("Close") { onClose() }
                    .keyboardShortcut(.cancelAction)
            }
            Spacer()
            Button(vm.autoEject ? "Import & Eject" : "Import") {
                vm.startImport()
            }
            .buttonStyle(InkButtonStyle(prominent: true))
            .disabled(!vm.canStartImport)
            .keyboardShortcut(.defaultAction)
        }
    }

    private func completionView(_ res: SlateCopyResult) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: res.errors.isEmpty && !res.cancelled ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(res.errors.isEmpty && !res.cancelled ? Color(nsColor: .systemGreen) : Color(nsColor: .systemOrange))
                VStack(alignment: .leading, spacing: 2) {
                    Text(res.cancelled ? "Import Cancelled" : (res.errors.isEmpty ? "Import Complete" : "Completed with Errors"))
                        .font(.system(size: 15, weight: .bold))
                    let speed = Double(res.bytesCopied) / 1e6 / max(res.elapsedSeconds, 0.01)
                    Text("\(res.filesCopied) files (\(res.filesVerified) SHA-256 verified) · \(SlateMetadata.formatBytes(res.bytesCopied)) in \(String(format: "%.1fs", res.elapsedSeconds)) (\(String(format: "%.0f", speed)) MB/s)")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.sumiSoftC)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Destination: \((res.shootDir.path as NSString).abbreviatingWithTildeInPath)")
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                if !res.ejectedVolumes.isEmpty {
                    Text("✓ Safely ejected: \(res.ejectedVolumes.joined(separator: ", "))")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(nsColor: .systemGreen))
                }
                if !res.ejectFailures.isEmpty {
                    Text("Could not auto-eject: \(res.ejectFailures.joined(separator: "; "))")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: .systemOrange))
                }
                if !res.errors.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(res.errors, id: \.self) { e in
                                Text("• \(e)").font(.system(size: 11)).foregroundStyle(Color(nsColor: .systemRed))
                            }
                        }
                    }
                    .frame(maxHeight: 110)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.cardC))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.hairlineC, lineWidth: 1))

            Divider().overlay(Theme.hairlineC)

            HStack {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([res.shootDir])
                }
                if !res.photoFolders.isEmpty {
                    Button("Open Photos in Koma") {
                        onOpenPhotos(res.photoFolders)
                    }
                    .buttonStyle(InkButtonStyle(prominent: true))
                }
                Spacer()
                Button("Done") { onClose() }
                    .buttonStyle(InkButtonStyle(prominent: res.photoFolders.isEmpty))
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}
