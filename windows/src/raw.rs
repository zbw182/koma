//! Fast RAW embedded JPEG extraction (CR3, ARW, NEF, PEF, RAF, ORF, RW2, DNG) + EXIF + zune-jpeg decoding.
//! Ported from Koma's CR3.swift and TIFFRaw.swift so Windows gets the same instant RAW browsing & 100% zoom.

use std::collections::HashSet;
use std::fs::File;
use std::io::{Cursor, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use zune_jpeg::JpegDecoder;

#[derive(Clone, Debug, Default)]
pub struct EmbeddedJpeg {
    pub full_offset: u64,
    pub full_len: usize,
    pub prvw_offset: u64,
    pub prvw_len: usize,
    pub orientation: u16,
    pub camera_rating: Option<i32>,
}

#[derive(Clone, Debug, Default)]
pub struct CameraExif {
    pub model: Option<String>,
    pub lens: Option<String>,
    pub shutter: Option<String>,
    pub aperture: Option<String>,
    pub iso: Option<String>,
    pub ev: Option<String>,
    pub focal_length: Option<String>,
    pub date_time: Option<String>,
    pub orientation: u16,
}

impl CameraExif {
    pub fn hud_line(&self) -> String {
        let mut parts = Vec::new();
        if let Some(s) = &self.shutter {
            parts.push(s.clone());
        }
        if let Some(a) = &self.aperture {
            parts.push(a.clone());
        }
        if let Some(i) = &self.iso {
            parts.push(i.clone());
        }
        if let Some(e) = &self.ev {
            parts.push(e.clone());
        }
        if let Some(f) = &self.focal_length {
            parts.push(f.clone());
        }
        if let Some(l) = &self.lens {
            parts.push(l.clone());
        } else if let Some(m) = &self.model {
            parts.push(m.clone());
        }
        parts.join("  ·  ")
    }
}

pub fn is_raw_ext(ext: &str) -> bool {
    matches!(
        ext,
        "cr3" | "cr2" | "arw" | "srf" | "sr2" | "nef" | "nrw" | "pef" | "raf" | "orf" | "rw2" | "dng"
    )
}

pub fn is_image_ext(ext: &str) -> bool {
    is_raw_ext(ext) || matches!(ext, "jpg" | "jpeg" | "png" | "tif" | "tiff" | "webp")
}

/// Extract embedded full-size & preview JPEG offsets from a RAW file without developing the sensor data.
pub fn probe_raw(path: &Path) -> Option<EmbeddedJpeg> {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();

    let mut f = File::open(path).ok()?;
    let file_size = f.metadata().ok()?.len();

    match ext.as_str() {
        "cr3" => probe_cr3(&mut f, file_size),
        "raf" => probe_raf(&mut f, file_size),
        "arw" | "srf" | "sr2" | "nef" | "nrw" | "pef" | "cr2" | "orf" | "rw2" | "dng" => {
            probe_tiff_raw(&mut f, file_size)
        }
        _ => None,
    }
}

/// Read the JPEG bytes (either preview or full-res) for a photo, or the raw file bytes for a standard JPEG.
pub fn read_jpeg_bytes(path: &Path, embedded: Option<&EmbeddedJpeg>, prefer_preview: bool) -> Option<Vec<u8>> {
    if let Some(emb) = embedded {
        let (off, len) = if prefer_preview && emb.prvw_len > 0 {
            (emb.prvw_offset, emb.prvw_len)
        } else {
            (emb.full_offset, emb.full_len)
        };
        if len == 0 || len > 128_000_000 {
            return None;
        }
        let mut f = File::open(path).ok()?;
        f.seek(SeekFrom::Start(off)).ok()?;
        let mut buf = vec![0u8; len];
        f.read_exact(&mut buf).ok()?;
        Some(buf)
    } else {
        std::fs::read(path).ok()
    }
}

/// Decode a photo into upright RGB8 pixels `(width, height, rgb_bytes)`.
/// Uses `zune-jpeg` for fast SIMD JPEG decoding and falls back to `image` for PNG/TIFF/WebP.
pub fn decode_rgb(
    path: &Path,
    embedded: Option<&EmbeddedJpeg>,
    prefer_preview: bool,
    orientation: u16,
    max_side: Option<u32>,
) -> Option<(u32, u32, Vec<u8>)> {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();

    let is_jpeg_stream = embedded.is_some() || matches!(ext.as_str(), "jpg" | "jpeg");

    let (w, h, rgb) = if is_jpeg_stream {
        let bytes = read_jpeg_bytes(path, embedded, prefer_preview)?;
        let mut decoder = JpegDecoder::new(&bytes);
        let pixels = decoder.decode().ok()?;
        let info = decoder.info()?;
        let (w, h) = (info.width as u32, info.height as u32);
        let rgb = match info.components {
            3 => pixels,
            1 => {
                let mut out = Vec::with_capacity(pixels.len() * 3);
                for g in pixels {
                    out.push(g);
                    out.push(g);
                    out.push(g);
                }
                out
            }
            4 => {
                // CMYK/RGBA fallback
                let mut out = Vec::with_capacity((w * h * 3) as usize);
                for px in pixels.chunks_exact(4) {
                    out.push(px[0]);
                    out.push(px[1]);
                    out.push(px[2]);
                }
                out
            }
            _ => return None,
        };
        (w, h, rgb)
    } else {
        let img = image::open(path).ok()?.to_rgb8();
        let (w, h) = img.dimensions();
        (w, h, img.into_raw())
    };

    let (w, h, rgb) = if let Some(max_s) = max_side {
        if w > max_s || h > max_s {
            downsample_box(&rgb, w, h, max_s)
        } else {
            (w, h, rgb)
        }
    } else {
        (w, h, rgb)
    };

    Some(apply_orientation(w, h, rgb, orientation))
}

/// Fast area-averaging downsampler for crisp thumbnails without allocating heavy intermediates.
fn downsample_box(rgb: &[u8], w: u32, h: u32, max_side: u32) -> (u32, u32, Vec<u8>) {
    let scale = (max_side as f32 / w.max(h) as f32).min(1.0);
    let nw = ((w as f32 * scale).round() as u32).max(1);
    let nh = ((h as f32 * scale).round() as u32).max(1);
    let mut out = vec![0u8; (nw * nh * 3) as usize];
    let x_ratio = w as f32 / nw as f32;
    let y_ratio = h as f32 / nh as f32;

    for ny in 0..nh {
        let sy0 = (ny as f32 * y_ratio) as u32;
        let sy1 = (((ny + 1) as f32 * y_ratio).ceil() as u32).min(h).max(sy0 + 1);
        for nx in 0..nw {
            let sx0 = (nx as f32 * x_ratio) as u32;
            let sx1 = (((nx + 1) as f32 * x_ratio).ceil() as u32).min(w).max(sx0 + 1);
            let mut r = 0u32;
            let mut g = 0u32;
            let mut b = 0u32;
            let mut cnt = 0u32;
            for sy in sy0..sy1 {
                let row = (sy * w) as usize;
                for sx in sx0..sx1 {
                    let idx = (row + sx as usize) * 3;
                    r += rgb[idx] as u32;
                    g += rgb[idx + 1] as u32;
                    b += rgb[idx + 2] as u32;
                    cnt += 1;
                }
            }
            let di = ((ny * nw + nx) * 3) as usize;
            out[di] = (r / cnt) as u8;
            out[di + 1] = (g / cnt) as u8;
            out[di + 2] = (b / cnt) as u8;
        }
    }
    (nw, nh, out)
}

fn apply_orientation(w: u32, h: u32, rgb: Vec<u8>, orientation: u16) -> (u32, u32, Vec<u8>) {
    match orientation {
        1 | 0 => (w, h, rgb),
        3 => {
            // 180 deg
            let mut out = vec![0u8; rgb.len()];
            let total = (w * h) as usize;
            for i in 0..total {
                let j = total - 1 - i;
                out[j * 3] = rgb[i * 3];
                out[j * 3 + 1] = rgb[i * 3 + 1];
                out[j * 3 + 2] = rgb[i * 3 + 2];
            }
            (w, h, out)
        }
        6 => {
            // 90 deg CW -> (h, w)
            let nw = h;
            let nh = w;
            let mut out = vec![0u8; rgb.len()];
            for y in 0..h {
                for x in 0..w {
                    let si = ((y * w + x) * 3) as usize;
                    let nx = h - 1 - y;
                    let ny = x;
                    let di = ((ny * nw + nx) * 3) as usize;
                    out[di] = rgb[si];
                    out[di + 1] = rgb[si + 1];
                    out[di + 2] = rgb[si + 2];
                }
            }
            (nw, nh, out)
        }
        8 => {
            // 90 deg CCW -> (h, w)
            let nw = h;
            let nh = w;
            let mut out = vec![0u8; rgb.len()];
            for y in 0..h {
                for x in 0..w {
                    let si = ((y * w + x) * 3) as usize;
                    let nx = y;
                    let ny = w - 1 - x;
                    let di = ((ny * nw + nx) * 3) as usize;
                    out[di] = rgb[si];
                    out[di + 1] = rgb[si + 1];
                    out[di + 2] = rgb[si + 2];
                }
            }
            (nw, nh, out)
        }
        _ => (w, h, rgb),
    }
}

/// Extract camera EXIF info (shutter, aperture, ISO, EV, focal length, lens, orientation) quickly.
pub fn read_exif(path: &Path, embedded: Option<&EmbeddedJpeg>) -> CameraExif {
    let mut out = CameraExif {
        orientation: embedded.map(|e| e.orientation).unwrap_or(1),
        ..Default::default()
    };

    // Try reading EXIF directly from the file first, then from the embedded JPEG header if needed.
    let parsed = File::open(path)
        .ok()
        .and_then(|f| {
            let mut br = std::io::BufReader::new(f);
            exif::Reader::new().read_from_container(&mut br).ok()
        })
        .or_else(|| {
            let bytes = read_jpeg_bytes(path, embedded, false)?;
            let slice = &bytes[..bytes.len().min(262_144)];
            let mut cur = Cursor::new(slice);
            exif::Reader::new().read_from_container(&mut cur).ok()
        });

    let Some(ex) = parsed else {
        return out;
    };

    if let Some(f) = ex.get_field(exif::Tag::Orientation, exif::In::PRIMARY) {
        if let Some(v) = f.value.get_uint(0) {
            if (1..=8).contains(&v) {
                out.orientation = v as u16;
            }
        }
    }
    if let Some(f) = ex.get_field(exif::Tag::Model, exif::In::PRIMARY) {
        let s = f.display_value().to_string().trim_matches('"').trim().to_string();
        if !s.is_empty() {
            out.model = Some(s);
        }
    }
    if let Some(f) = ex.get_field(exif::Tag::LensModel, exif::In::PRIMARY) {
        let s = f.display_value().to_string().trim_matches('"').trim().to_string();
        if !s.is_empty() {
            out.lens = Some(s);
        }
    }
    if let Some(f) = ex.get_field(exif::Tag::ExposureTime, exif::In::PRIMARY) {
        out.shutter = Some(format!("{}s", f.display_value()));
    }
    if let Some(f) = ex.get_field(exif::Tag::FNumber, exif::In::PRIMARY) {
        out.aperture = Some(format!("f/{}", f.display_value()));
    }
    if let Some(f) = ex.get_field(exif::Tag::PhotographicSensitivity, exif::In::PRIMARY) {
        out.iso = Some(format!("ISO {}", f.display_value()));
    }
    if let Some(f) = ex.get_field(exif::Tag::ExposureBiasValue, exif::In::PRIMARY) {
        let s = f.display_value().to_string();
        if s != "0" && s != "+0" && s != "0.0" {
            out.ev = Some(format!("{s} EV"));
        }
    }
    if let Some(f) = ex.get_field(exif::Tag::FocalLength, exif::In::PRIMARY) {
        out.focal_length = Some(format!("{}mm", f.display_value()));
    }
    if let Some(f) = ex.get_field(exif::Tag::DateTimeOriginal, exif::In::PRIMARY) {
        out.date_time = Some(f.display_value().to_string());
    }

    out
}

// MARK: - Helper binary readers

fn read_at(f: &mut File, off: u64, len: usize) -> Option<Vec<u8>> {
    f.seek(SeekFrom::Start(off)).ok()?;
    let mut buf = vec![0u8; len];
    let n = f.read(&mut buf).ok()?;
    buf.truncate(n);
    Some(buf)
}

fn be16(d: &[u8], o: usize) -> u16 {
    u16::from_be_bytes([d[o], d[o + 1]])
}
fn le16(d: &[u8], o: usize) -> u16 {
    u16::from_le_bytes([d[o], d[o + 1]])
}
fn be32(d: &[u8], o: usize) -> u32 {
    u32::from_be_bytes([d[o], d[o + 1], d[o + 2], d[o + 3]])
}
fn le32(d: &[u8], o: usize) -> u32 {
    u32::from_le_bytes([d[o], d[o + 1], d[o + 2], d[o + 3]])
}
fn be64(d: &[u8], o: usize) -> u64 {
    u64::from_be_bytes([
        d[o], d[o + 1], d[o + 2], d[o + 3], d[o + 4], d[o + 5], d[o + 6], d[o + 7],
    ])
}

fn jpeg_dimensions(f: &mut File, off: u64, len: usize) -> Option<(u32, u32)> {
    if len < 12 {
        return None;
    }
    let d = read_at(f, off, len.min(262_144))?;
    if d.len() < 4 || d[0] != 0xFF || d[1] != 0xD8 {
        return None;
    }
    let mut i = 2usize;
    while i + 9 < d.len() {
        if d[i] != 0xFF {
            i += 1;
            continue;
        }
        let m = d[i + 1];
        if m == 0xFF {
            i += 1;
            continue;
        }
        if (0xC0..=0xCF).contains(&m) && m != 0xC4 && m != 0xC8 && m != 0xCC {
            let h = be16(&d, i + 5) as u32;
            let w = be16(&d, i + 7) as u32;
            return Some((w, h));
        }
        if m == 0xD8 || m == 0x01 || (0xD0..=0xD7).contains(&m) {
            i += 2;
            continue;
        }
        let seg = be16(&d, i + 2) as usize;
        if seg < 2 {
            break;
        }
        i += 2 + seg;
    }
    None
}

// MARK: - Fujifilm RAF fast path

fn probe_raf(f: &mut File, file_size: u64) -> Option<EmbeddedJpeg> {
    let hdr = read_at(f, 0, 96)?;
    if hdr.len() < 92 || &hdr[0..15] != b"FUJIFILMCCD-RAW" {
        return None;
    }
    let off = be32(&hdr, 84) as u64;
    let len = be32(&hdr, 88) as usize;
    if off > 0 && len > 1000 && off + (len as u64) <= file_size {
        Some(EmbeddedJpeg {
            full_offset: off,
            full_len: len,
            orientation: 1,
            ..Default::default()
        })
    } else {
        None
    }
}

// MARK: - TIFF-based RAWs (ARW, NEF, PEF, CR2, ORF, RW2, DNG)

fn probe_tiff_raw(f: &mut File, file_size: u64) -> Option<EmbeddedJpeg> {
    let h = read_at(f, 0, 8)?;
    if h.len() < 8 {
        return None;
    }
    let little = match (h[0], h[1]) {
        (0x49, 0x49) => true,
        (0x4D, 0x4D) => false,
        _ => return None,
    };
    let u16_r = |d: &[u8], o: usize| -> usize { (if little { le16(d, o) } else { be16(d, o) }) as usize };
    let u32_r = |d: &[u8], o: usize| -> usize { (if little { le32(d, o) } else { be32(d, o) }) as usize };

    if u16_r(&h, 2) != 42 {
        return None;
    }

    let mut info = EmbeddedJpeg {
        orientation: 1,
        ..Default::default()
    };
    let mut jpegs: Vec<(u64, usize)> = Vec::new();
    let mut queue: Vec<(usize, bool)> = vec![(u32_r(&h, 4), true)];
    let mut seen: HashSet<usize> = HashSet::new();
    let mut first = true;

    while let Some((off, top)) = queue.pop() {
        if seen.len() >= 24 || seen.contains(&off) || off < 8 || (off as u64) + 2 > file_size {
            continue;
        }
        seen.insert(off);
        let Some(cnt_b) = read_at(f, off as u64, 2) else { continue };
        if cnt_b.len() < 2 {
            continue;
        }
        let n = u16_r(&cnt_b, 0);
        if n == 0 || n >= 1000 {
            continue;
        }
        let Some(d) = read_at(f, (off + 2) as u64, n * 12 + 4) else { continue };
        if d.len() < n * 12 {
            continue;
        }

        let mut j_start = 0usize;
        let mut j_len = 0usize;
        let mut strip_off = 0usize;
        let mut strip_len = 0usize;

        for i in 0..n {
            let e = i * 12;
            let tag = u16_r(&d, e);
            let ty = u16_r(&d, e + 2);
            let count = u32_r(&d, e + 4);
            let val = if ty == 3 { u16_r(&d, e + 8) } else { u32_r(&d, e + 8) };
            match tag {
                0x0112 if first => {
                    if (1..=8).contains(&val) {
                        info.orientation = val as u16;
                    }
                }
                0x0201 => j_start = val,
                0x0202 => j_len = val,
                0x0111 if count == 1 => strip_off = val,
                0x0117 if count == 1 => strip_len = val,
                0x014A => {
                    if count == 1 {
                        queue.push((val, false));
                    } else if count > 1 && count < 64 {
                        let sz = if ty == 3 { 2 } else { 4 };
                        if let Some(sd) = read_at(f, val as u64, count * sz) {
                            if sd.len() >= count * sz {
                                for k in 0..count {
                                    let sub = if sz == 2 { u16_r(&sd, k * 2) } else { u32_r(&sd, k * 4) };
                                    queue.push((sub, false));
                                }
                            }
                        }
                    }
                }
                _ => {}
            }
        }
        if j_start > 0 && j_len > 0 && (j_start as u64) + (j_len as u64) <= file_size {
            jpegs.push((j_start as u64, j_len));
        }
        // Canon CR2 IFD0 stores the full-size preview JPEG in StripOffsets/StripByteCounts
        if strip_off > 0 && strip_len > 10_000 && (strip_off as u64) + (strip_len as u64) <= file_size {
            jpegs.push((strip_off as u64, strip_len));
        }
        first = false;
        if top && d.len() >= n * 12 + 4 {
            let next = u32_r(&d, n * 12);
            if next > 0 {
                queue.push((next, true));
            }
        }
    }

    let mut sized: Vec<(u64, usize, u32, u32)> = Vec::new();
    for (off, len) in jpegs {
        if let Some((w, h)) = jpeg_dimensions(f, off, len) {
            sized.push((off, len, w, h));
        }
    }
    let full = sized.iter().copied().max_by_key(|x| x.2 as u64 * x.3 as u64)?;
    if full.2.max(full.3) < 600 {
        return None;
    }
    info.full_offset = full.0;
    info.full_len = full.1;

    if let Some(prvw) = sized
        .iter()
        .copied()
        .filter(|x| x.0 != full.0 && x.2.max(x.3) >= 800)
        .min_by_key(|x| (x.2.max(x.3) as i32 - 1620).abs())
    {
        info.prvw_offset = prvw.0;
        info.prvw_len = prvw.1;
    }

    Some(info)
}

// MARK: - Canon CR3 fast path (ISO BMFF)

const CANON_UUID: [u8; 16] = [
    0x85, 0xc0, 0xb6, 0x87, 0x82, 0x0f, 0x11, 0xe0, 0x81, 0x11, 0xf4, 0xce, 0x46, 0x2b, 0x6a, 0x48,
];
const PREVIEW_UUID: [u8; 16] = [
    0xea, 0xf4, 0x2b, 0x5e, 0x1c, 0x98, 0x4b, 0x88, 0xb9, 0xfb, 0xb7, 0xdc, 0x40, 0x6e, 0x4d, 0x16,
];

struct IsoBox {
    kind: [u8; 4],
    body: usize,
    end: usize,
}

fn parse_boxes(d: &[u8], from: usize, to: usize) -> Vec<IsoBox> {
    let mut out = Vec::new();
    let mut p = from;
    let limit = to.min(d.len());
    while p + 8 <= limit {
        let mut size = be32(d, p) as usize;
        let kind = [d[p + 4], d[p + 5], d[p + 6], d[p + 7]];
        let mut header = 8usize;
        if size == 1 && p + 16 <= limit {
            size = be64(d, p + 8) as usize;
            header = 16;
        } else if size == 0 {
            size = limit - p;
        }
        if size < header || p + size > limit {
            break;
        }
        out.push(IsoBox {
            kind,
            body: p + header,
            end: p + size,
        });
        p += size;
    }
    out
}

fn probe_cr3(f: &mut File, file_size: u64) -> Option<EmbeddedJpeg> {
    let mut info = EmbeddedJpeg {
        orientation: 1,
        ..Default::default()
    };
    let mut p = 0u64;
    let mut saw_moov = false;
    for step in 0..32 {
        if p + 8 > file_size {
            break;
        }
        let h = read_at(f, p, 40)?;
        if h.len() < 8 {
            break;
        }
        let mut size = be32(&h, 0) as u64;
        let kind = &h[4..8];
        let mut header = 8u64;
        if size == 1 && h.len() >= 16 {
            size = be64(&h, 8);
            header = 16;
        } else if size == 0 {
            size = file_size - p;
        }
        if size < header || p + size > file_size {
            break;
        }
        if step == 0 && (kind != b"ftyp" || h.len() < 12 || &h[8..12] != b"crx ") {
            return None;
        }
        if kind == b"moov" && size < 32_000_000 {
            let m = read_at(f, p, size as usize)?;
            parse_cr3_moov(&m, &mut info);
            saw_moov = true;
        } else if kind == b"uuid"
            && h.len() >= (header as usize + 16)
            && &h[header as usize..header as usize + 16] == PREVIEW_UUID
        {
            if let Some(b) = read_at(f, p + header + 16, 64) {
                if let Some(pos) = b.windows(4).position(|w| w == b"PRVW") {
                    let payload = pos + 4;
                    if payload + 18 <= b.len() {
                        let sz = be32(&b, payload + 12) as usize;
                        let off = p + header + 16 + (payload as u64) + 16;
                        let max_len = (p + size).saturating_sub(off) as usize;
                        if b[payload + 16] == 0xFF && b[payload + 17] == 0xD8 && max_len > 0 {
                            info.prvw_offset = off;
                            info.prvw_len = if sz > 0 && sz <= max_len { sz } else { max_len };
                        }
                    }
                }
            }
        } else if kind == b"mdat" {
            break;
        }
        p += size;
    }

    if saw_moov
        && info.full_len > 0
        && info.full_offset > 0
        && info.full_offset + (info.full_len as u64) <= file_size
    {
        Some(info)
    } else {
        None
    }
}

fn parse_cr3_moov(m: &[u8], info: &mut EmbeddedJpeg) {
    let kids = parse_boxes(m, 8, m.len());
    // Orientation from CMT1
    for b in &kids {
        if &b.kind == b"uuid" && b.body + 16 <= b.end && &m[b.body..b.body + 16] == CANON_UUID {
            for c in parse_boxes(m, b.body + 16, b.end) {
                if &c.kind == b"CMT1" && c.end - c.body >= 10 {
                    let t = &m[c.body..c.end];
                    let little = t[0] == 0x49 && t[1] == 0x49;
                    let u16_r = |o: usize| if little { le16(t, o) } else { be16(t, o) } as usize;
                    let u32_r = |o: usize| if little { le32(t, o) } else { be32(t, o) } as usize;
                    let ifd = u32_r(4);
                    if ifd >= 8 && ifd + 2 <= t.len() {
                        let n = u16_r(ifd);
                        for i in 0..n.min(200) {
                            let e = ifd + 2 + i * 12;
                            if e + 12 > t.len() {
                                break;
                            }
                            if u16_r(e) == 0x0112 {
                                let v = u16_r(e + 8);
                                if (1..=8).contains(&v) {
                                    info.orientation = v as u16;
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // Track 1 holds the full-size camera JPEG
    let Some(trak) = kids.iter().find(|b| &b.kind == b"trak") else { return };
    let mut cur_body = trak.body;
    let mut cur_end = trak.end;
    for name in [b"mdia", b"minf", b"stbl"] {
        let sub = parse_boxes(m, cur_body, cur_end);
        let Some(next) = sub.into_iter().find(|b| &b.kind == name) else { return };
        cur_body = next.body;
        cur_end = next.end;
    }
    let st = parse_boxes(m, cur_body, cur_end);
    if let Some(b) = st.iter().find(|b| &b.kind == b"co64") {
        if b.body + 16 <= b.end {
            info.full_offset = be64(m, b.body + 8);
        }
    } else if let Some(b) = st.iter().find(|b| &b.kind == b"stco") {
        if b.body + 12 <= b.end {
            info.full_offset = be32(m, b.body + 8) as u64;
        }
    }
    if let Some(b) = st.iter().find(|b| &b.kind == b"stsz") {
        if b.body + 8 <= b.end {
            let fixed = be32(m, b.body + 4) as usize;
            if fixed != 0 {
                info.full_len = fixed;
            } else if b.body + 16 <= b.end {
                info.full_len = be32(m, b.body + 12) as usize;
            }
        }
    }
}

/// Collect photos in a directory (non-recursive or recursive? Matches Koma's folder scan + RAW+JPG grouping).
#[derive(Clone, Debug)]
pub struct PhotoEntry {
    pub path: PathBuf,
    pub jpg_twin: Option<PathBuf>,
    pub name: String,
    pub is_raw: bool,
    pub embedded: Option<EmbeddedJpeg>,
    pub exif: CameraExif,
    pub tagged: bool,
    pub rating: u8,     // 0..=5
    pub label: u8,      // 0=none, 1=Red, 2=Yellow, 3=Green, 4=Blue
}

pub fn scan_folder(dir: &Path) -> Vec<PhotoEntry> {
    use std::collections::BTreeMap;

    let Ok(rd) = std::fs::read_dir(dir) else {
        return Vec::new();
    };

    // Group by lowercase stem so RAW+JPG pairs appear as a single frame (just like macOS Koma).
    let mut groups: BTreeMap<String, (Option<PathBuf>, Option<PathBuf>)> = BTreeMap::new();
    for entry in rd.flatten() {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
            continue;
        };
        let ext_l = ext.to_ascii_lowercase();
        if !is_image_ext(&ext_l) {
            continue;
        }
        let stem = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let slot = groups.entry(stem).or_default();
        if is_raw_ext(&ext_l) {
            slot.0 = Some(path);
        } else {
            slot.1 = Some(path);
        }
    }

    let mut out = Vec::with_capacity(groups.len());
    for (_stem, (raw_opt, jpg_opt)) in groups {
        let (primary, twin, is_raw) = match (raw_opt, jpg_opt) {
            (Some(r), j) => (r, j, true),
            (None, Some(j)) => (j, None, false),
            (None, None) => continue,
        };
        let name = primary
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("photo")
            .to_string();
        let embedded = if is_raw { probe_raw(&primary) } else { None };
        let exif = read_exif(&primary, embedded.as_ref());
        let sidecar = crate::xmp::read_xmp(&primary);
        let rating = sidecar
            .rating
            .or_else(|| embedded.as_ref().and_then(|e| e.camera_rating).map(|r| r.clamp(0, 5) as u8))
            .unwrap_or(0);

        out.push(PhotoEntry {
            path: primary,
            jpg_twin: twin,
            name,
            is_raw,
            embedded,
            exif,
            tagged: sidecar.tagged,
            rating,
            label: sidecar.label,
        });
    }
    out
}
