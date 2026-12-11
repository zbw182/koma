// Reads TIFF-based raws (Sony ARW, Nikon NEF, Pentax PEF) without developing them: where the camera's embedded
// JPEGs are, plus capture time, orientation and camera body. Fills the same CR3Info the Canon fast path uses, so
// these files get the same multi-core libjpeg-turbo pipeline, instant 100% and Camera JPEG export.
//
// A Sony A1 II ARW, for example: IFD0 holds a 1616x1080 preview JPEG, IFD1 a 160x120 thumbnail and IFD2 the
// full-size 8640x5760 camera JPEG (JpgFromRaw). Every IFD in the chain and every SubIFD is searched for JPEGs
// (tags 0x0201/0x0202); the largest becomes the full image and the one closest to screen size the stand-in.
import Foundation

enum TIFFRaw {
    static let exts: Set<String> = ["arw", "srf", "sr2", "nef", "nrw", "pef"]

    static func read(_ url: URL) -> CR3Info? {
        guard let f = RAFile(url) else { return nil }
        return read(f)
    }

    private struct Entry { let tag: Int; let type: Int; let count: Int; let value: Int }

    private struct Reader {
        let f: RAFile
        let little: Bool

        func u16(_ d: Data, _ o: Int) -> Int { Int(little ? d.le16(o) : d.be16(o)) }
        func u32(_ d: Data, _ o: Int) -> Int { Int(little ? d.le32(o) : d.be32(o)) }

        /// One IFD: its entries and the offset of the next IFD (0 at the end of the chain).
        func ifd(at off: Int) -> (entries: [Entry], next: Int)? {
            guard off >= 8, UInt64(off) + 2 <= f.size, let c = f.read(UInt64(off), 2) else { return nil }
            let n = u16(c, 0)
            guard n > 0, n < 1000, let d = f.read(UInt64(off + 2), n * 12 + 4), d.count >= n * 12 else { return nil }
            var out: [Entry] = []
            out.reserveCapacity(n)
            for i in 0..<n {
                let e = i * 12
                let type = u16(d, e + 2)
                // SHORT values sit in the first two bytes of the value field
                let value = type == 3 ? u16(d, e + 8) : u32(d, e + 8)
                out.append(Entry(tag: u16(d, e), type: type, count: u32(d, e + 4), value: value))
            }
            let next = d.count >= n * 12 + 4 ? u32(d, n * 12) : 0
            return (out, next)
        }

        func string(_ e: Entry) -> String? {
            guard e.type == 2, e.count > 0, e.count < 4096 else { return nil }
            let bytes: [UInt8]
            if e.count <= 4 {
                var v = UInt32(truncatingIfNeeded: e.value)
                bytes = withUnsafeBytes(of: &v) { Array($0.prefix(e.count)) }
                if !little { return nil } // tiny strings in big-endian files are not used for anything we need
            } else {
                guard let d = f.read(UInt64(e.value), e.count) else { return nil }
                bytes = [UInt8](d)
            }
            let trimmed = bytes.prefix { $0 != 0 }
            return String(bytes: trimmed, encoding: .utf8)?.trimmingCharacters(in: .whitespaces)
        }

        func offsets(_ e: Entry) -> [Int] {
            guard e.count >= 1 else { return [] }
            if e.count == 1 { return [e.value] }
            let size = e.type == 3 ? 2 : 4
            guard e.count < 64, let d = f.read(UInt64(e.value), e.count * size) else { return [] }
            return (0..<e.count).map { size == 2 ? u16(d, $0 * 2) : u32(d, $0 * 4) }
        }
    }

    /// Width and height of a JPEG from its SOF marker (reads only the header).
    static func jpegSize(_ f: RAFile, _ off: UInt64, _ len: Int) -> (w: Int, h: Int)? {
        guard len > 4, let d = f.read(off, min(len, 262_144)), d.u8(0) == 0xFF, d.u8(1) == 0xD8 else { return nil }
        var i = 2
        while i + 9 < d.count {
            guard d.u8(i) == 0xFF else { i += 1; continue }
            let m = d.u8(i + 1)
            if m == 0xFF { i += 1; continue }
            if (0xC0...0xCF).contains(m) && m != 0xC4 && m != 0xC8 && m != 0xCC {
                return (Int(d.be16(i + 7)), Int(d.be16(i + 5)))
            }
            if m == 0xD8 || m == 0x01 || (0xD0...0xD7).contains(m) { i += 2; continue }
            i += 2 + Int(d.be16(i + 2))
        }
        return nil
    }

    static func read(_ f: RAFile) -> CR3Info? {
        guard let h = f.read(0, 8) else { return nil }
        let little: Bool
        if h.u8(0) == 0x49 && h.u8(1) == 0x49 { little = true }
        else if h.u8(0) == 0x4D && h.u8(1) == 0x4D { little = false }
        else { return nil }
        let r = Reader(f: f, little: little)
        guard r.u16(h, 2) == 42 else { return nil }

        var info = CR3Info()
        info.locked = f.flags & UInt32(UF_IMMUTABLE) != 0
        var jpegs: [(off: UInt64, len: Int)] = []
        var exifIFD = 0
        var xmp: (off: Int, len: Int)?

        // Walk IFD0 -> IFD1 -> IFD2 ..., queueing SubIFDs as they turn up.
        var queue: [(off: Int, top: Bool)] = [(r.u32(h, 4), true)]
        var seen = Set<Int>()
        var first = true
        while !queue.isEmpty, seen.count < 24 {
            let (off, top) = queue.removeFirst()
            guard !seen.contains(off), let dir = r.ifd(at: off) else { continue }
            let (entries, next) = dir
            seen.insert(off)
            var jStart = 0, jLen = 0
            for e in entries {
                switch e.tag {
                case 0x0110 where first: info.model = r.string(e)
                case 0x0112 where first: info.orientation = (1...8).contains(e.value) ? e.value : 1
                case 0x0201: jStart = e.value
                case 0x0202: jLen = e.value
                case 0x014A: for s in r.offsets(e) { queue.append((s, false)) }
                case 0x8769 where exifIFD == 0: exifIFD = e.value
                case 0x02BC where xmp == nil && e.count > 0: xmp = (e.value, e.count)
                default: break
                }
            }
            if jStart > 0, jLen > 0, UInt64(jStart) + UInt64(jLen) <= f.size { jpegs.append((UInt64(jStart), jLen)) }
            first = false
            if top, next > 0 { queue.append((next, true)) }
        }

        if exifIFD > 0, let dir = r.ifd(at: exifIFD) {
            for e in dir.entries {
                switch e.tag {
                case 0x9003: info.dateTimeOriginal = r.string(e)
                case 0x9291: info.subSec = r.string(e)
                case 0x9011: info.offsetTime = r.string(e)
                case 0xA431: info.serial = r.string(e)
                case 0xA001: info.colorSpace = e.value
                default: break
                }
            }
        }

        // Stars given in the camera (the XMP packet in IFD0)
        if let x = xmp, x.len < 1_000_000, let d = f.read(UInt64(x.off), x.len), let s = String(data: d, encoding: .utf8),
           let m = s.range(of: #"xmp:Rating(?:\s*=\s*["']|>)\s*(-?\d+)"#, options: .regularExpression) {
            let digits = s[m].filter { $0.isNumber || $0 == "-" }
            info.rating = Int(digits)
        }

        // The largest JPEG is the full image; the one closest to ~1600 px (but at least 800) the stand-in.
        let sized = jpegs.compactMap { j -> (off: UInt64, len: Int, w: Int, h: Int)? in
            guard let s = jpegSize(f, j.off, j.len) else { return nil }
            return (j.off, j.len, s.w, s.h)
        }
        guard let full = sized.max(by: { $0.w * $0.h < $1.w * $1.h }), full.w >= 1000 else { return nil }
        info.jpegOffset = full.off
        info.jpegLength = full.len
        let previews = sized.filter { $0.off != full.off && max($0.w, $0.h) >= 800 }
        if let p = previews.min(by: { abs(max($0.w, $0.h) - 1620) < abs(max($1.w, $1.h) - 1620) }) {
            info.prvwOffset = p.off
            info.prvwLength = p.len
        }
        return info
    }
}
